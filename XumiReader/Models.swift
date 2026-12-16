import Foundation
import SwiftUI

struct Book: Codable, Identifiable, Equatable {
    var id: UUID
    var title: String
    var folder: String
    var fileName: String
    var addedAt: Date
    var lastReadAt: Date?
    var charOffset: Int
    var totalChars: Int
    var sourceFormat: String
    var bookmarks: [Int]
    // 閱讀記憶（v1.2.3，舊 library.json 無此欄位時 decodeIfPresent 預設 nil）
    var lastChapterIndex: Int?
    var lastChapterTitle: String?
    var totalChapters: Int?
    var scrollParagraphIndex: Int?
    var chapterRatio: Double?

    var progress: Double {
        guard totalChars > 0 else { return 0 }
        let value = Double(charOffset) / Double(totalChars)
        return min(max(value, 0), 1)
    }

    init(
        id: UUID = UUID(),
        title: String,
        folder: String = "未分類",
        fileName: String,
        addedAt: Date = Date(),
        lastReadAt: Date? = nil,
        charOffset: Int = 0,
        totalChars: Int = 0,
        sourceFormat: String = "txt",
        bookmarks: [Int] = [],
        lastChapterIndex: Int? = nil,
        lastChapterTitle: String? = nil,
        totalChapters: Int? = nil,
        scrollParagraphIndex: Int? = nil,
        chapterRatio: Double? = nil
    ) {
        self.id = id
        self.title = title
        self.folder = folder
        self.fileName = fileName
        self.addedAt = addedAt
        self.lastReadAt = lastReadAt
        self.charOffset = charOffset
        self.totalChars = totalChars
        self.sourceFormat = sourceFormat
        self.bookmarks = bookmarks
        self.lastChapterIndex = lastChapterIndex
        self.lastChapterTitle = lastChapterTitle
        self.totalChapters = totalChapters
        self.scrollParagraphIndex = scrollParagraphIndex
        self.chapterRatio = chapterRatio
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case folder
        case fileName
        case addedAt
        case lastReadAt
        case charOffset
        case totalChars
        case sourceFormat
        case bookmarks
        case lastChapterIndex
        case lastChapterTitle
        case totalChapters
        case scrollParagraphIndex
        case chapterRatio
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? "未命名"
        folder = try container.decodeIfPresent(String.self, forKey: .folder) ?? "未分類"
        fileName = try container.decodeIfPresent(String.self, forKey: .fileName) ?? ""
        addedAt = try container.decodeIfPresent(Date.self, forKey: .addedAt) ?? Date()
        lastReadAt = try container.decodeIfPresent(Date.self, forKey: .lastReadAt)
        charOffset = try container.decodeIfPresent(Int.self, forKey: .charOffset) ?? 0
        totalChars = try container.decodeIfPresent(Int.self, forKey: .totalChars) ?? 0
        sourceFormat = try container.decodeIfPresent(String.self, forKey: .sourceFormat) ?? "txt"
        bookmarks = try container.decodeIfPresent([Int].self, forKey: .bookmarks) ?? []
        lastChapterIndex = try container.decodeIfPresent(Int.self, forKey: .lastChapterIndex)
        lastChapterTitle = try container.decodeIfPresent(String.self, forKey: .lastChapterTitle)
        totalChapters = try container.decodeIfPresent(Int.self, forKey: .totalChapters)
        scrollParagraphIndex = try container.decodeIfPresent(Int.self, forKey: .scrollParagraphIndex)
        chapterRatio = try container.decodeIfPresent(Double.self, forKey: .chapterRatio)
    }
}

enum LibraryError: Error, LocalizedError {
    case unsupportedType(String)
    case decodeFailed(String)
    case emptyFile
    case ioFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedType(let type):
            return "不支援的檔案格式：\(type)"
        case .decodeFailed(let reason):
            return "檔案解碼失敗：\(reason)"
        case .emptyFile:
            return "檔案內容為空，無法匯入"
        case .ioFailed(let reason):
            return "檔案操作失敗：\(reason)"
        }
    }
}

final class LibraryStore: ObservableObject {
    @Published private(set) var books: [Book]
    @Published private(set) var extraFolders: [String]

    private var textCache: [UUID: String] = [:]
    private let textCacheLock = NSLock()
    private var lastSaveDate: Date = .distantPast
    private var lastSavedData: Data?
    private var pendingSaveWorkItem: DispatchWorkItem?
    private let saveThrottle: TimeInterval = 2

    private struct LibraryData: Codable {
        var books: [Book]
        var folders: [String]

        init(books: [Book], folders: [String]) {
            self.books = books
            self.folders = folders
        }

        private enum CodingKeys: String, CodingKey {
            case books
            case folders
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            books = try container.decodeIfPresent([Book].self, forKey: .books) ?? []
            folders = try container.decodeIfPresent([String].self, forKey: .folders) ?? []
        }
    }

    init() {
        let loaded = LibraryStore.loadFromDisk()
        self.books = loaded.books
        self.extraFolders = loaded.folders

        do {
            try createBooksDirectoryIfNeeded()
        } catch {
            DiagLog.log("初始化書庫時無法建立 Books 目錄：\(error.localizedDescription)")
        }

        DiagLog.log("書庫初始化完成，書籍數：\(books.count)，額外資料夾數：\(extraFolders.count)")
    }

    var folders: [String] {
        var result = Set(extraFolders)
        result.formUnion(books.map { $0.folder })
        result.insert("未分類")
        result.remove("")
        return result.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    // MARK: 匯入（prepare 背景安全 / commit 主執行緒）

    struct PreparedImport {
        let book: Book
        let text: String
    }

    /// 背景安全：只讀檔與解碼寫檔，不碰 @Published / textCache。
    /// asCopy picker 給的是沙盒複本，直接讀取即可，不用 NSFileCoordinator。
    func prepareImportFile(url: URL) throws -> PreparedImport {
        DiagLog.log("[Import] prepareImportFile 開始：\(url.lastPathComponent)")
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            let nsError = error as NSError
            DiagLog.log("[Import] 讀取失敗 \(url.lastPathComponent) domain=\(nsError.domain) code=\(nsError.code) 原因：\(nsError.localizedDescription)")
            throw LibraryError.ioFailed("無法讀取檔案（\(nsError.domain) \(nsError.code)）：\(nsError.localizedDescription)")
        }
        DiagLog.log("[Import] 讀取成功 \(url.lastPathComponent)，\(data.count) bytes")
        return try prepareImportData(data, fileName: url.lastPathComponent)
    }

    /// 背景安全：解碼 + 寫 Books/<uuid>.txt，不 append、不存 library.json。
    func prepareImportData(_ data: Data, fileName: String) throws -> PreparedImport {
        var ext = (fileName as NSString).pathExtension.lowercased()
        let originalExt = ext

        if ext.isEmpty {
            DiagLog.log("匯入資料無副檔名，嘗試以 txt 解碼：\(fileName)")
            ext = "txt"
        }

        if ext == "markdown" {
            ext = "md"
        }

        DiagLog.log("準備匯入資料：\(fileName)，原始格式：\(originalExt.isEmpty ? "未知" : originalExt)，處理格式：\(ext)，大小：\(data.count) bytes")

        guard ["txt", "md", "epub"].contains(ext) else {
            DiagLog.log("匯入失敗：不支援的副檔名 \(originalExt.isEmpty ? "未知" : originalExt)")
            throw LibraryError.unsupportedType(originalExt.isEmpty ? "未知" : originalExt)
        }

        let rawText: String
        do {
            switch ext {
            case "epub":
                rawText = try EPUBParser.extractText(data)
                DiagLog.log("EPUB 解析完成，字元數：\(rawText.count)")
            case "txt", "md":
                guard let decoded = TextDecode.decode(data) else {
                    throw LibraryError.decodeFailed("無法判斷文字檔編碼")
                }
                rawText = decoded.text
                DiagLog.log("文字解碼完成，格式：\(ext)，編碼：\(decoded.encodingName)，字元數：\(rawText.count)")
            default:
                throw LibraryError.unsupportedType(ext)
            }
        } catch let error as LibraryError {
            DiagLog.log("匯入解碼失敗：\(error.localizedDescription)")
            throw error
        } catch {
            DiagLog.log("匯入解析失敗：\(error.localizedDescription)")
            throw LibraryError.decodeFailed(error.localizedDescription)
        }

        var text = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }

        // 保留原文儲存，簡轉繁在閱讀顯示時依設定套用，開關才可逆。
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            DiagLog.log("匯入失敗：檔案內容為空，檔名：\(fileName)")
            throw LibraryError.emptyFile
        }
        let id = UUID()
        let storedFileName = "\(id.uuidString).txt"
        let rawTitle = (fileName as NSString).deletingPathExtension
        let trimmedTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmedTitle.isEmpty ? fileName : rawTitle

        try createBooksDirectoryIfNeeded()

        let targetURL = booksDirectory.appendingPathComponent(storedFileName)
        guard let textData = text.data(using: .utf8) else {
            DiagLog.log("[Import] 失敗：無法將內容轉為 UTF-8，檔名：\(fileName)")
            throw LibraryError.ioFailed("無法將內容轉為 UTF-8")
        }

        do {
            try textData.write(to: targetURL, options: .atomic)
            DiagLog.log("[Import] 已寫入書本檔案：\(storedFileName)，字元數：\(text.count)")
        } catch {
            let nsError = error as NSError
            DiagLog.log("[Import] 寫入書本檔案失敗 \(storedFileName) domain=\(nsError.domain) code=\(nsError.code) 原因：\(nsError.localizedDescription)")
            throw LibraryError.ioFailed("無法寫入書本檔案（\(nsError.domain) \(nsError.code)）：\(nsError.localizedDescription)")
        }

        let book = Book(
            id: id,
            title: title,
            folder: "未分類",
            fileName: storedFileName,
            addedAt: Date(),
            lastReadAt: nil,
            charOffset: 0,
            totalChars: text.count,
            sourceFormat: ext,
            bookmarks: []
        )

        DiagLog.log("[Import] prepare 完成：\(book.title)，ID \(book.id.uuidString)")
        return PreparedImport(book: book, text: text)
    }

    /// 主執行緒：把 prepared 書加入書架（不存檔，呼叫端統一 saveNow）。
    func commitPreparedImport(_ prepared: PreparedImport) {
        guard Thread.isMainThread else {
            DiagLog.log("[Import] commit 不在主執行緒，轉回主執行緒：\(prepared.book.title)")
            DispatchQueue.main.async { [weak self] in
                self?.commitPreparedImport(prepared)
            }
            return
        }
        textCacheLock.lock(); textCache[prepared.book.id] = prepared.text; textCacheLock.unlock()
        books.append(prepared.book)
        DiagLog.log("[Import] commit 完成：\(prepared.book.title)，書架共 \(books.count) 本")
    }

    /// 相容入口（Wi-Fi 傳書，主執行緒呼叫）。
    func importData(_ data: Data, fileName: String) throws -> Book {
        let prepared = try prepareImportData(data, fileName: fileName)
        commitPreparedImport(prepared)
        saveNow()
        return prepared.book
    }

    /// 相容入口（onOpenURL 分享開啟，主執行緒呼叫）。
    func importFile(url: URL) throws -> Book {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing {
                url.stopAccessingSecurityScopedResource()
            }
        }
        DiagLog.log("[Import] importFile（分享開啟）：\(url.lastPathComponent)")
        let prepared = try prepareImportFile(url: url)
        commitPreparedImport(prepared)
        saveNow()
        return prepared.book
    }


    func delete(_ book: Book) {
        if !book.fileName.isEmpty {
            let url = booksDirectory.appendingPathComponent(book.fileName)
            do {
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
                DiagLog.log("已刪除書本檔案：\(book.fileName)")
            } catch {
                DiagLog.log("刪除書本檔案失敗：\(book.fileName)，原因：\(error.localizedDescription)")
            }
        }

        textCacheLock.lock(); textCache.removeValue(forKey: book.id); textCacheLock.unlock()

        if let index = books.firstIndex(where: { $0.id == book.id }) {
            books.remove(at: index)
            DiagLog.log("已刪除書本紀錄：\(book.title)")
        } else {
            DiagLog.log("刪除書本紀錄失敗：找不到書籍 \(book.id.uuidString)")
        }

        saveNow()
    }

    func rename(_ book: Book, title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            DiagLog.log("重新命名失敗：標題不可為空，書籍 ID：\(book.id.uuidString)")
            return
        }

        guard let index = books.firstIndex(where: { $0.id == book.id }) else {
            DiagLog.log("重新命名失敗：找不到書籍 \(book.id.uuidString)")
            return
        }

        let oldTitle = books[index].title
        books[index].title = trimmed
        DiagLog.log("已重新命名書籍：\(oldTitle) -> \(trimmed)")
        saveNow()
    }

    func move(_ book: Book, toFolder: String) {
        let trimmed = toFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetFolder = trimmed.isEmpty ? "未分類" : trimmed

        guard let index = books.firstIndex(where: { $0.id == book.id }) else {
            DiagLog.log("移動書籍失敗：找不到書籍 \(book.id.uuidString)")
            return
        }

        books[index].folder = targetFolder
        DiagLog.log("已移動書籍：\(books[index].title) -> \(targetFolder)")
        saveNow()
    }

    func addFolder(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            DiagLog.log("新增資料夾失敗：名稱為空")
            return
        }

        guard trimmed != "未分類" else {
            return
        }

        guard !extraFolders.contains(trimmed) else {
            return
        }

        extraFolders.append(trimmed)
        DiagLog.log("已新增資料夾：\(trimmed)")
        saveNow()
    }

    func removeFolder(_ name: String) {
        guard name != "未分類" else {
            DiagLog.log("移除資料夾失敗：不可移除預設資料夾「未分類」")
            return
        }

        if let index = extraFolders.firstIndex(of: name) {
            extraFolders.remove(at: index)
        }

        for index in books.indices where books[index].folder == name {
            books[index].folder = "未分類"
        }

        DiagLog.log("已移除資料夾：\(name)，相關書籍已移至「未分類」")
        saveNow()
    }

    /// 背景執行緒安全（textCache 有鎖保護）
    func text(for book: Book) -> String? {
        textCacheLock.lock()
        let cached = textCache[book.id]
        textCacheLock.unlock()
        if let cached = cached {
            return cached
        }

        guard !book.fileName.isEmpty else {
            DiagLog.log("讀取書本內容失敗：檔名為空，書籍 ID：\(book.id.uuidString)")
            return nil
        }

        let url = booksDirectory.appendingPathComponent(book.fileName)

        do {
            let content = try String(contentsOf: url, encoding: .utf8)
            textCacheLock.lock(); textCache[book.id] = content; textCacheLock.unlock()
            return content
        } catch {
            DiagLog.log("讀取書本內容失敗：\(book.fileName)，原因：\(error.localizedDescription)")
            return nil
        }
    }

    /// 閱讀記憶：charOffset + 章節 + 章內段落/比例 + 最後閱讀時間。
    /// 一般呼叫節流寫檔（scheduleSave 2 秒）；force（離開/進背景）立即寫。
    func updateProgress(bookID: UUID, charOffset: Int,
                        chapterIndex: Int? = nil, chapterTitle: String? = nil,
                        totalChapters: Int? = nil, paragraphIndex: Int? = nil,
                        chapterRatio: Double? = nil, force: Bool = false) {
        guard let index = books.firstIndex(where: { $0.id == bookID }) else {
            DiagLog.log("更新閱讀進度失敗：找不到書籍 \(bookID.uuidString)")
            return
        }

        var offset = max(0, charOffset)
        if books[index].totalChars > 0 {
            offset = min(offset, books[index].totalChars)
        }

        let chapterChanged = chapterIndex != nil && books[index].lastChapterIndex != chapterIndex
        let changed = books[index].charOffset != offset || chapterChanged
            || (paragraphIndex != nil && books[index].scrollParagraphIndex != paragraphIndex)
            || (totalChapters != nil && books[index].totalChapters != totalChapters)
        guard changed || force else { return }

        books[index].charOffset = offset
        if let chapterIndex { books[index].lastChapterIndex = chapterIndex }
        if let chapterTitle { books[index].lastChapterTitle = chapterTitle }
        if let totalChapters { books[index].totalChapters = totalChapters }
        if let paragraphIndex { books[index].scrollParagraphIndex = paragraphIndex }
        if let chapterRatio { books[index].chapterRatio = min(max(chapterRatio, 0), 1) }
        books[index].lastReadAt = Date()

        if chapterChanged || force {
            DiagLog.log("[進度] 存 \(books[index].title) 章=\(books[index].lastChapterIndex.map { $0 + 1 } ?? 0)"
                + "/\(books[index].totalChapters ?? 0) 段落=\(books[index].scrollParagraphIndex ?? 0) "
                + "offset=\(offset) force=\(force)")
        }
        if force {
            saveNow()
        } else {
            scheduleSave()
        }
    }

    func toggleBookmark(bookID: UUID, offset: Int) {
        guard offset >= 0 else {
            DiagLog.log("切換書籤失敗：位置不可小於 0，書籍 ID：\(bookID.uuidString)")
            return
        }

        guard let index = books.firstIndex(where: { $0.id == bookID }) else {
            DiagLog.log("切換書籤失敗：找不到書籍 \(bookID.uuidString)")
            return
        }

        var marks = books[index].bookmarks
        if let markIndex = marks.firstIndex(of: offset) {
            marks.remove(at: markIndex)
            DiagLog.log("已移除書籤：書籍 \(books[index].title)，位置 \(offset)")
        } else {
            marks.append(offset)
            marks.sort()
            DiagLog.log("已新增書籤：書籍 \(books[index].title)，位置 \(offset)")
        }

        books[index].bookmarks = marks
        saveNow()
    }

    func saveNow() {
        pendingSaveWorkItem?.cancel()
        pendingSaveWorkItem = nil
        save()
        lastSaveDate = Date()
    }

    private func scheduleSave() {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastSaveDate)

        if elapsed >= saveThrottle {
            saveNow()
            return
        }

        guard pendingSaveWorkItem == nil else { return }

        let delay = max(0, saveThrottle - elapsed)
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.pendingSaveWorkItem = nil
            self.saveNow()
        }

        pendingSaveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(
                at: documentsURL,
                withIntermediateDirectories: true
            )

            let payload = LibraryData(books: books, folders: extraFolders)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(payload)
            if data == lastSavedData {
                return
            }
            try data.write(to: libraryURL, options: .atomic)
            lastSavedData = data
            DiagLog.log("已儲存 library.json：\(libraryURL.path)，位元組數：\(data.count)，書籍數：\(books.count)，資料夾數：\(extraFolders.count)")
        } catch {
            let nsError = error as NSError
            DiagLog.log("儲存 library.json 失敗：\(libraryURL.path)，domain：\(nsError.domain)，code：\(nsError.code)，原因：\(nsError.localizedDescription)")
        }
    }

    private func createBooksDirectoryIfNeeded() throws {
        do {
            try FileManager.default.createDirectory(
                at: booksDirectory,
                withIntermediateDirectories: true
            )
        } catch {
            DiagLog.log("建立 Books 目錄失敗：\(error.localizedDescription)")
            throw LibraryError.ioFailed("無法建立書本目錄：\(error.localizedDescription)")
        }
    }

    private var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
    }

    private var libraryURL: URL {
        documentsURL.appendingPathComponent("library.json")
    }

    private var booksDirectory: URL {
        documentsURL.appendingPathComponent("Books", isDirectory: true)
    }

    private static func loadFromDisk() -> (books: [Book], folders: [String]) {
        let fileManager = FileManager.default

        guard let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else {
            DiagLog.log("載入書庫失敗：找不到 Documents 目錄")
            return ([], [])
        }

        let url = documents.appendingPathComponent("library.json")

        guard fileManager.fileExists(atPath: url.path) else {
            DiagLog.log("library.json 不存在，從空書庫開始：\(url.path)")
            return ([], [])
        }

        if let attributes = try? fileManager.attributesOfItem(atPath: url.path),
           let size = attributes[.size] as? NSNumber {
            DiagLog.log("library.json 存在，大小：\(size.int64Value) bytes，路徑：\(url.path)")
        } else {
            DiagLog.log("library.json 存在，但無法取得檔案大小，路徑：\(url.path)")
        }

        let data: Data
        do {
            data = try Data(contentsOf: url)
            DiagLog.log("library.json 讀取完成，大小：\(data.count) bytes")
        } catch {
            let nsError = error as NSError
            DiagLog.log("讀取 library.json 失敗：domain：\(nsError.domain)，code：\(nsError.code)，原因：\(nsError.localizedDescription)")
            return ([], [])
        }

        do {
            let decoded = try JSONDecoder().decode(LibraryData.self, from: data)
            DiagLog.log("library.json 解碼成功，書籍數：\(decoded.books.count)，資料夾數：\(decoded.folders.count)")
            return (decoded.books, decoded.folders)
        } catch {
            let nsError = error as NSError
            DiagLog.log("解碼 library.json 失敗：domain：\(nsError.domain)，code：\(nsError.code)，原因：\(nsError.localizedDescription)")

            let timestampFormatter = DateFormatter()
            timestampFormatter.locale = Locale(identifier: "en_US_POSIX")
            timestampFormatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
            let backupFileName = "library-corrupt-\(timestampFormatter.string(from: Date())).json"
            let backupURL = documents.appendingPathComponent(backupFileName)

            do {
                try fileManager.moveItem(at: url, to: backupURL)
                DiagLog.log("已將損壞的 library.json 備份為：\(backupFileName)，路徑：\(backupURL.path)")
            } catch {
                let backupError = error as NSError
                DiagLog.log("備份損壞的 library.json 失敗：domain：\(backupError.domain)，code：\(backupError.code)，原因：\(backupError.localizedDescription)")
            }

            return ([], [])
        }
    }
}

final class SettingsStore: ObservableObject {
    static let shared = SettingsStore()

    @Published var fontSize: Double {
        didSet {
            let clamped = Self.clampFontSize(fontSize)
            if clamped != fontSize {
                fontSize = clamped
            }
            defaults.set(clamped, forKey: Keys.fontSize)
        }
    }

    @Published var lineSpacing: Double {
        didSet {
            defaults.set(lineSpacing, forKey: Keys.lineSpacing)
        }
    }

    @Published var margin: Double {
        didSet {
            defaults.set(margin, forKey: Keys.margin)
        }
    }

    @Published var themeName: String {
        didSet {
            defaults.set(themeName, forKey: Keys.themeName)
        }
    }

    @Published var convertTraditional: Bool {
        didSet {
            defaults.set(convertTraditional, forKey: Keys.convertTraditional)
        }
    }

    @Published var sortName: String {
        didSet {
            defaults.set(sortName, forKey: Keys.sortName)
        }
    }

    @Published var pageMode: String {
        didSet {
            defaults.set(pageMode, forKey: Keys.pageMode)
        }
    }

    /// 翻頁特效：仿真翻頁 / 滑動 / 覆蓋 / 淡入淡出 / 無特效
    @Published var pageEffect: String {
        didSet {
            defaults.set(pageEffect, forKey: Keys.pageEffect)
        }
    }

    @Published var speechRate: Double {
        didSet {
            defaults.set(speechRate, forKey: Keys.speechRate)
        }
    }

    private let defaults: UserDefaults

    private enum Keys {
        static let fontSize = "settings.fontSize"
        static let lineSpacing = "settings.lineSpacing"
        static let margin = "settings.margin"
        static let themeName = "settings.themeName"
        static let convertTraditional = "settings.convertTraditional"
        static let sortName = "settings.sortName"
        static let pageMode = "settings.pageMode"
        static let pageEffect = "settings.pageEffect"
        static let speechRate = "settings.speechRate"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        let storedFontSize = defaults.object(forKey: Keys.fontSize) as? Double ?? 19
        self.fontSize = Self.clampFontSize(storedFontSize)
        self.lineSpacing = defaults.object(forKey: Keys.lineSpacing) as? Double ?? 9
        self.margin = defaults.object(forKey: Keys.margin) as? Double ?? 22
        self.themeName = defaults.string(forKey: Keys.themeName) ?? "紙色"
        self.convertTraditional = defaults.object(forKey: Keys.convertTraditional) as? Bool ?? true
        self.sortName = defaults.string(forKey: Keys.sortName) ?? "最近閱讀"
        self.pageMode = defaults.string(forKey: Keys.pageMode) ?? "捲動"
        self.pageEffect = defaults.string(forKey: Keys.pageEffect) ?? "仿真翻頁"
        self.speechRate = defaults.object(forKey: Keys.speechRate) as? Double ?? 0.5
    }

    private static func clampFontSize(_ value: Double) -> Double {
        min(max(value, 14), 30)
    }
}

enum DiagLog {
    private static let queue = DispatchQueue(label: "com.library.diagnostics.queue")
    private static let maxBytes = 512 * 1024

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_TW")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    static var fileURL: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return documents.appendingPathComponent("diagnostics.log")
    }

    static func log(_ message: String) {
        queue.sync {
            let url = fileURL
            let fileManager = FileManager.default
            let directory = url.deletingLastPathComponent()

            if !fileManager.fileExists(atPath: directory.path) {
                do {
                    try fileManager.createDirectory(
                        at: directory,
                        withIntermediateDirectories: true
                    )
                } catch {
                    NSLog("DiagLog 建立目錄失敗：%@", error.localizedDescription)
                    return
                }
            }

            let timestamp = timestampFormatter.string(from: Date())
            var content = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            content += "[\(timestamp)] \(message)\n"

            guard let data = content.data(using: .utf8) else {
                return
            }

            let output: Data

            if data.count > maxBytes {
                let keepCount = data.count / 2
                var suffix = [UInt8](data.suffix(keepCount))

                while let first = suffix.first, (first & 0xC0) == 0x80 {
                    suffix.removeFirst()
                }

                output = Data(suffix)
            } else {
                output = data
            }

            do {
                try output.write(to: url, options: .atomic)
            } catch {
                NSLog("DiagLog 寫入失敗：%@", error.localizedDescription)
            }
        }
    }

    static func read() -> String {
        return queue.sync {
            return (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
        }
    }

    static func clear() {
        queue.sync {
            let url = fileURL
            do {
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
            } catch {
                NSLog("DiagLog 清除失敗：%@", error.localizedDescription)
            }
        }
    }
}

struct ReaderTheme: Identifiable {
    let name: String
    let bg: Color
    let fg: Color
    let accent: Color

    var id: String { name }
}

enum Themes {
    static let all: [ReaderTheme] = [
        ReaderTheme(
            name: "紙色",
            bg: Color(hex: 0xFFF8EE),
            fg: Color(hex: 0x4A3B32),
            accent: Color(hex: 0xB565D8)
        ),
        ReaderTheme(
            name: "護眼",
            bg: Color(hex: 0xE3F0DC),
            fg: Color(hex: 0x2F4327),
            accent: Color(hex: 0xB565D8)
        ),
        ReaderTheme(
            name: "粉紫",
            bg: Color(hex: 0xFFF0F6),
            fg: Color(hex: 0x4B2456),
            accent: Color(hex: 0xB565D8)
        ),
        ReaderTheme(
            name: "夜間",
            bg: Color(hex: 0x0B0B10),
            fg: Color(hex: 0xD8D3E0),
            accent: Color(hex: 0xC084E8)
        )
    ]

    static func named(_ name: String) -> ReaderTheme {
        all.first(where: { $0.name == name }) ?? all[0]
    }
}

private extension Color {
    init(hex: UInt32) {
        let red = Double((hex >> 16) & 0xFF) / 255.0
        let green = Double((hex >> 8) & 0xFF) / 255.0
        let blue = Double(hex & 0xFF) / 255.0
        self.init(red: red, green: green, blue: blue)
    }
}
