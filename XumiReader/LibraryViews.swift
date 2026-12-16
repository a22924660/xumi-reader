import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 共用色票

private enum LibraryPalette {
    static let pink = Color(red: 247.0 / 255.0, green: 168.0 / 255.0, blue: 196.0 / 255.0)
    static let purple = Color(red: 181.0 / 255.0, green: 101.0 / 255.0, blue: 216.0 / 255.0)
    static let cream = Color(red: 1.0, green: 0.976, blue: 0.957)
    static let softPink = Color(red: 253.0 / 255.0, green: 236.0 / 255.0, blue: 243.0 / 255.0)
    static let ink = Color(red: 0.28, green: 0.20, blue: 0.30)
}

// MARK: - 排序方式

private enum LibrarySortKey: String, CaseIterable, Identifiable {
    case recent = "最近閱讀"
    case added = "加入時間"
    case title = "書名"

    var id: String { rawValue }
}

// MARK: - 閱讀模式

private enum LibraryPageMode: String, CaseIterable, Identifiable {
    case scroll = "捲動"
    case page = "翻頁"

    var id: String { rawValue }
}

private enum LibraryPageEffect: String, CaseIterable, Identifiable {
    case curl = "仿真翻頁"
    case slide = "滑動"
    case cover = "覆蓋"
    case fade = "淡入淡出"
    case none = "無特效"

    var id: String { rawValue }
}

// MARK: - Alert 狀態（單一來源，避免多個 alert 互撞）

private enum LibraryAlert: Identifiable {
    case importFailed(String)
    case importSummary(String)
    case rename(Book)
    case newFolder

    var id: String {
        switch self {
        case .importFailed: return "importFailed"
        case .importSummary: return "importSummary"
        case .rename(let book): return "rename-\(book.id)"
        case .newFolder: return "newFolder"
        }
    }

    var title: String {
        switch self {
        case .importFailed: return "匯入失敗"
        case .importSummary: return "匯入結果"
        case .rename: return "修改書名"
        case .newFolder: return "新增資料夾"
        }
    }

    var message: String? {
        switch self {
        case .importFailed(let text): return text
        case .importSummary(let text): return text
        case .rename, .newFolder: return nil
        }
    }
}

// MARK: - 書架

struct LibraryView: View {
    @EnvironmentObject private var store: LibraryStore
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.scenePhase) private var scenePhase

    @Binding var importError: String?

    @State private var searchText = ""
    @State private var selectedFolder: String?
    @State private var showImporter = false
    @State private var isImporting = false
    @State private var showWiFi = false
    @State private var activeAlert: LibraryAlert?
    @State private var renameText = ""
    @State private var newFolderName = ""
    @State private var pendingDelete: Book?
    @State private var showDeleteDialog = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                header
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 12)

                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        searchField
                        folderChips
                        statsRow
                        contentArea
                    }
                    .padding(.bottom, 28)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(LibraryPalette.cream.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $showWiFi) {
                WiFiSheet(store: store)
            }
            .sheet(isPresented: $showImporter) {
                DocumentPicker(
                    contentTypes: allowedTypes,
                    onPick: { urls in
                        DiagLog.log("[Import] picker onPick，\(urls.count) 個檔案")
                        showImporter = false
                        startImport(urls: urls)
                    },
                    onCancel: {
                        DiagLog.log("[Import] picker 已取消")
                        showImporter = false
                    }
                )
                .onAppear { DiagLog.log("[Import] picker sheet 已開啟（asCopy）") }
            }
            .overlay {
                if isImporting {
                    importingOverlay
                }
            }
            .alert(alertTitle,
                   isPresented: alertBinding,
                   presenting: activeAlert) { alert in
                alertActions(for: alert)
            } message: { alert in
                if let message = alert.message {
                    Text(message)
                }
            }
            .confirmationDialog("刪除書籍",
                                isPresented: $showDeleteDialog,
                                titleVisibility: .visible,
                                presenting: pendingDelete) { book in
                Button("刪除「\(book.title)」", role: .destructive) {
                    store.delete(book)
                    store.saveNow()
                }
                Button("取消", role: .cancel) { }
            } message: { _ in
                Text("刪除後就找不回來了，確定要刪除嗎？")
            }
            .onChange(of: importError) { newValue in
                consumeImportError(newValue)
            }
            .onChange(of: store.folders) { folders in
                if let folder = selectedFolder, !folders.contains(folder) {
                    selectedFolder = nil
                }
            }
            .onChange(of: scenePhase) { phase in
                if phase != .active { store.saveNow() }
            }
            .onAppear { consumeImportError(importError) }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .tint(LibraryPalette.purple)
    }

    // MARK: 自訂 Header（取代 large title + toolbar）

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                headerTitle
                Spacer(minLength: 8)
                headerActionButtons
            }

            VStack(alignment: .leading, spacing: 8) {
                headerTitle
                headerActionButtons
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var headerTitle: some View {
        Text("許咪閱讀")
            .font(.system(.title2, design: .rounded).weight(.bold))
            .foregroundColor(LibraryPalette.ink)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .accessibilityAddTraits(.isHeader)
    }

    private var headerActionButtons: some View {
        HStack(spacing: 8) {
            Button {
                newFolderName = ""
                activeAlert = .newFolder
            } label: {
                iconTile("folder.badge.plus")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("新增資料夾")

            Button {
                DiagLog.log("[Import] 點匯入按鈕（header）")
                showImporter = true
            } label: {
                iconTile("square.and.arrow.down")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("匯入書籍")

            Button {
                showWiFi = true
            } label: {
                iconTile("wifi")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Wi-Fi 傳書")

            NavigationLink {
                SettingsView()
            } label: {
                iconTile("gearshape")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("設定")
        }
    }

    private func iconTile(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 20, weight: .semibold))
            .foregroundColor(LibraryPalette.purple)
            .frame(width: 36, height: 36)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(LibraryPalette.pink.opacity(0.22), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: 搜尋框

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(LibraryPalette.purple.opacity(0.7))

            TextField("搜尋書名", text: $searchText)
                .font(.body)
                .foregroundColor(LibraryPalette.ink)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .submitLabel(.search)

            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(LibraryPalette.pink)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜尋")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(minHeight: 40)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(LibraryPalette.pink.opacity(0.35), lineWidth: 1)
        )
        .padding(.horizontal, 16)
    }

    // MARK: 分類 chips

    private var folderChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip(title: "全部", selected: selectedFolder == nil) {
                    selectedFolder = nil
                }

                ForEach(store.folders, id: \.self) { folder in
                    chip(title: folder, selected: selectedFolder == folder) {
                        selectedFolder = folder
                    }
                    .contextMenu {
                        if folder != "未分類" {
                            Button(role: .destructive) {
                                store.removeFolder(folder)
                                if selectedFolder == folder { selectedFolder = nil }
                            } label: {
                                Label("刪除資料夾（書移回未分類）", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
    }

    private func chip(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(.subheadline, design: .rounded).weight(.semibold))
                .lineLimit(1)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Capsule().fill(selected ? LibraryPalette.purple : Color.white))
                .foregroundColor(selected ? .white : LibraryPalette.purple)
                .overlay(
                    Capsule().stroke(LibraryPalette.pink.opacity(selected ? 0 : 0.35), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: 統計 + 排序

    private var statsRow: some View {
        HStack(alignment: .center, spacing: 8) {
            Text("共 \(filteredBooks.count) 本")
                .font(.footnote)
                .foregroundColor(.secondary)

            Spacer(minLength: 8)

            sortMenu
        }
        .padding(.horizontal, 16)
    }

    private var sortMenu: some View {
        Menu {
            ForEach(LibrarySortKey.allCases) { key in
                Button {
                    settings.sortName = key.rawValue
                } label: {
                    if settings.sortName == key.rawValue {
                        Label(key.rawValue, systemImage: "checkmark")
                    } else {
                        Text(key.rawValue)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.up.arrow.down")
                Text(currentSortName)
            }
            .font(.system(.footnote, design: .rounded).weight(.semibold))
            .foregroundColor(LibraryPalette.purple)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.white))
            .overlay(
                Capsule().stroke(LibraryPalette.pink.opacity(0.35), lineWidth: 1)
            )
        }
    }

    private var currentSortName: String {
        LibrarySortKey(rawValue: settings.sortName)?.rawValue ?? LibrarySortKey.recent.rawValue
    }

    // MARK: 書格 / 空狀態

    @ViewBuilder
    private var contentArea: some View {
        if filteredBooks.isEmpty {
            emptyState
        } else {
            bookGrid
        }
    }

    private var bookGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                            GridItem(.flexible(), spacing: 12)],
                  spacing: 16) {
            ForEach(filteredBooks, id: \.id) { book in
                NavigationLink {
                    ReaderView(book: book)
                } label: {
                    BookCard(book: book)
                }
                .buttonStyle(.plain)
                .contextMenu {
                    contextMenu(for: book)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 2)
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image("shion-empty")
                .resizable()
                .scaledToFit()
                .frame(height: 150)
                .accessibilityHidden(true)

            Text(emptyTitle)
                .font(.system(.title3, design: .rounded).weight(.semibold))
                .foregroundColor(LibraryPalette.ink)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            Text(emptyMessage)
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if isSearching {
                Button {
                    searchText = ""
                } label: {
                    capsuleLabel("清除搜尋", systemImage: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    DiagLog.log("[Import] 點匯入按鈕（空狀態）")
                    showImporter = true
                } label: {
                    capsuleLabel("匯入書籍", systemImage: "plus.circle.fill")
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.top, 24)
        .padding(.bottom, 32)
    }

    private func capsuleLabel(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(.system(.subheadline, design: .rounded).weight(.semibold))
            .foregroundColor(.white)
            .padding(.horizontal, 22)
            .frame(minHeight: 44)
            .background(Capsule().fill(LibraryPalette.pink))
            .contentShape(Capsule())
    }

    private var searchKeyword: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearching: Bool {
        !searchKeyword.isEmpty
    }

    private var emptyTitle: String {
        if isSearching {
            return "找不到符合「\(searchKeyword)」的書"
        }
        if !store.books.isEmpty {
            return "這個資料夾還沒有書"
        }
        return "書架還空空的"
    }

    private var emptyMessage: String {
        if isSearching {
            return "換個關鍵字試試，或清除搜尋瀏覽全部書籍。"
        }
        if !store.books.isEmpty {
            return "換一個資料夾，或匯入新的書到這裡。"
        }
        return "匯入一本小說，陪詩音一起讀吧。"
    }

    // MARK: 資料整理

    private var filteredBooks: [Book] {
        var list = store.books

        if let folder = selectedFolder {
            list = list.filter { $0.folder == folder }
        }

        if isSearching {
            list = list.filter { $0.title.localizedCaseInsensitiveContains(searchKeyword) }
        }

        switch settings.sortName {
        case LibrarySortKey.added.rawValue:
            list.sort { $0.addedAt > $1.addedAt }
        case LibrarySortKey.title.rawValue:
            list.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        default:
            list.sort { ($0.lastReadAt ?? .distantPast) > ($1.lastReadAt ?? .distantPast) }
        }
        return list
    }

    // MARK: Context menu

    @ViewBuilder
    private func contextMenu(for book: Book) -> some View {
        Button {
            renameText = book.title
            activeAlert = .rename(book)
        } label: {
            Label("改名", systemImage: "pencil")
        }

        Menu {
            ForEach(store.folders, id: \.self) { folder in
                Button(folder) {
                    store.move(book, toFolder: folder)
                    store.saveNow()
                }
            }
            Divider()
            Button {
                newFolderName = ""
                activeAlert = .newFolder
            } label: {
                Label("新增資料夾", systemImage: "folder.badge.plus")
            }
        } label: {
            Label("移動到資料夾", systemImage: "folder")
        }

        Divider()

        Button(role: .destructive) {
            pendingDelete = book
            showDeleteDialog = true
        } label: {
            Label("刪除", systemImage: "trash")
        }
    }

    // MARK: 匯入

    private var allowedTypes: [UTType] {
        var types: [UTType] = [.plainText, .text]
        for ext in ["txt", "md", "markdown", "epub"] {
            if let type = UTType(filenameExtension: ext) {
                types.append(type)
            }
        }
        var seen = Set<String>()
        return types.filter { seen.insert($0.identifier).inserted }
    }

    private func startImport(urls: [URL]) {
        guard !urls.isEmpty else {
            DiagLog.log("[Import] startImport 收到 0 個 URL")
            presentAlertAfterImport(.importFailed("沒有收到任何檔案。"))
            return
        }
        let names = urls.map { $0.lastPathComponent }.joined(separator: ", ")
        DiagLog.log("[Import] startImport 開始，\(urls.count) 個檔案：\(names)")
        isImporting = true
        let store = self.store

        DispatchQueue.global(qos: .userInitiated).async {
            var prepared: [LibraryStore.PreparedImport] = []
            var failures: [String] = []

            for url in urls {
                do {
                    prepared.append(try store.prepareImportFile(url: url))
                } catch {
                    DiagLog.log("[Import] prepare 失敗 \(url.lastPathComponent)：\(error.localizedDescription)")
                    failures.append("\(url.lastPathComponent)：\(error.localizedDescription)")
                }
            }

            DispatchQueue.main.async {
                for item in prepared {
                    store.commitPreparedImport(item)
                }
                if !prepared.isEmpty {
                    store.saveNow()
                    self.selectedFolder = nil
                    self.searchText = ""
                }
                self.isImporting = false
                DiagLog.log("[Import] 匯入完成，成功 \(prepared.count) 本，失敗 \(failures.count) 本，書架共 \(store.books.count) 本")

                if failures.isEmpty {
                    self.presentAlertAfterImport(.importSummary("成功匯入 \(prepared.count) 本書。"))
                } else if !prepared.isEmpty {
                    self.presentAlertAfterImport(.importSummary("成功 \(prepared.count) 本，失敗 \(failures.count) 本。\n" + failures.joined(separator: "\n")))
                } else {
                    self.presentAlertAfterImport(.importFailed(failures.joined(separator: "\n")))
                }
            }
        }
    }

    private var importingOverlay: some View {
        ZStack {
            Color.black.opacity(0.18)
                .ignoresSafeArea()
            VStack(spacing: 12) {
                ProgressView()
                    .tint(LibraryPalette.purple)
                Text("匯入中…")
                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                    .foregroundColor(LibraryPalette.ink)
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
            .background(LibraryPalette.softPink)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .shadow(color: LibraryPalette.purple.opacity(0.2), radius: 12, x: 0, y: 4)
        }
        .contentShape(Rectangle())
    }

    private func presentAlertAfterImport(_ alert: LibraryAlert) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            activeAlert = alert
        }
    }

    private func consumeImportError(_ message: String?) {
        guard let message, !message.isEmpty else { return }
        importError = nil
        presentAlertAfterImport(.importFailed(message))
    }

    // MARK: Alert

    private var alertBinding: Binding<Bool> {
        Binding(
            get: { activeAlert != nil },
            set: { newValue in
                if !newValue { activeAlert = nil }
            }
        )
    }

    private var alertTitle: String {
        activeAlert?.title ?? ""
    }

    @ViewBuilder
    private func alertActions(for alert: LibraryAlert) -> some View {
        switch alert {
        case .importFailed, .importSummary:
            Button("好", role: .cancel) { activeAlert = nil }

        case .rename(let book):
            TextField("書名", text: $renameText)
            Button("儲存") {
                let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty {
                    store.rename(book, title: name)
                    store.saveNow()
                }
                activeAlert = nil
            }
            Button("取消", role: .cancel) { activeAlert = nil }

        case .newFolder:
            TextField("資料夾名稱", text: $newFolderName)
            Button("建立") {
                let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty {
                    store.addFolder(name)
                    store.saveNow()
                }
                activeAlert = nil
            }
            Button("取消", role: .cancel) { activeAlert = nil }
        }
    }
}

// MARK: - 書籍卡片

private struct BookCard: View {
    let book: Book

    private var progressValue: Double {
        min(max(Double(book.progress), 0), 1)
    }

    private var folderLabel: String {
        book.folder.isEmpty ? "未分類" : book.folder
    }

    private var formatLabel: String {
        book.sourceFormat.uppercased()
    }

    private var coverInitial: String {
        let trimmed = book.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "書" : String(trimmed.prefix(1))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            cover

            Text(book.title)
                .font(.footnote.weight(.semibold))
                .foregroundColor(LibraryPalette.ink)
                .lineLimit(2, reservesSpace: true)
                .minimumScaleFactor(0.9)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(folderLabel)
                .font(.caption2)
                .foregroundColor(LibraryPalette.purple.opacity(0.85))
                .lineLimit(1)

            if let chapter = book.lastChapterIndex {
                Text(book.totalChapters.map { "讀到第 \(chapter + 1) 章 / 共 \($0) 章" }
                     ?? "讀到第 \(chapter + 1) 章")
                    .font(.caption2)
                    .foregroundColor(LibraryPalette.purple.opacity(0.85))
                    .lineLimit(1)
            }

            HStack(spacing: 6) {
                ProgressView(value: progressValue)
                    .progressViewStyle(.linear)
                    .tint(LibraryPalette.pink)
                Text("\(Int(progressValue * 100))%")
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.secondary)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.white)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(LibraryPalette.pink.opacity(0.22), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.06), radius: 8, x: 0, y: 2)
    }

    private var cover: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(
                LinearGradient(colors: [LibraryPalette.softPink,
                                        LibraryPalette.pink.opacity(0.6)],
                               startPoint: .topLeading,
                               endPoint: .bottomTrailing)
            )
            .aspectRatio(1.25, contentMode: .fit)
            .overlay(
                Text(coverInitial)
                    .font(.system(size: 34, weight: .bold, design: .rounded))
                    .foregroundColor(.white.opacity(0.92))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .padding(8)
            )
            .overlay(alignment: .topTrailing) {
                Text(formatLabel)
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.white.opacity(0.92)))
                    .foregroundColor(LibraryPalette.purple)
                    .padding(6)
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - Wi-Fi 傳書

private struct WiFiSheet: View {
    @ObservedObject var store: LibraryStore
    @StateObject private var server = WiFiServer()
    @State private var status = "正在啟動伺服器…"
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    Image(systemName: "wifi.router.fill")
                        .font(.system(size: 46, weight: .semibold))
                        .foregroundColor(LibraryPalette.purple)
                        .padding(.top, 8)
                        .accessibilityHidden(true)

                    Text("在同一個 Wi-Fi 網域下，用瀏覽器打開這個網址就能傳書給詩音")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(server.urlString ?? "伺服器啟動中…")
                        .font(.system(.title3, design: .rounded).weight(.bold))
                        .foregroundColor(LibraryPalette.purple)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .padding(.vertical, 14)
                        .padding(.horizontal, 16)
                        .frame(maxWidth: .infinity)
                        .background(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(LibraryPalette.softPink)
                        )

                    Label(server.isRunning ? "伺服器運作中" : "伺服器已停止",
                          systemImage: server.isRunning ? "checkmark.circle.fill" : "stop.circle")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(server.isRunning ? .green : .secondary)

                    Text(status)
                        .font(.footnote)
                        .foregroundColor(LibraryPalette.ink)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    Button {
                        #if canImport(UIKit)
                        UIPasteboard.general.string = server.urlString
                        status = "網址已複製"
                        #endif
                    } label: {
                        Label("複製網址", systemImage: "doc.on.doc")
                            .font(.system(.subheadline, design: .rounded).weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 22)
                            .frame(minHeight: 44)
                            .background(Capsule().fill(LibraryPalette.pink))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
            .background(LibraryPalette.cream.ignoresSafeArea())
            .navigationTitle("Wi-Fi 傳書")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("關閉") { dismiss() }
                }
            }
        }
        .onAppear {
            server.onUpload = { data, fileName in
                do {
                    _ = try store.importData(data, fileName: fileName)
                    status = "已收到「\(fileName)」，加入書架成功"
                } catch {
                    status = "接收「\(fileName)」失敗：\(error.localizedDescription)"
                }
            }
            DiagLog.log("[WiFi] 進入 Wi-Fi 傳書頁，啟動伺服器")
            server.start()
            status = "等待檔案上傳…"
        }
        .onDisappear {
            DiagLog.log("[WiFi] 離開 Wi-Fi 傳書頁，停止伺服器")
            server.stop()
        }
    }
}

// MARK: - 設定

struct SettingsView: View {
    @EnvironmentObject private var settings: SettingsStore

    private var appVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0"
    }

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("字級")
                        Spacer()
                        Text("\(Int(settings.fontSize)) pt")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    Slider(value: $settings.fontSize, in: 14...30, step: 1)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("行距")
                        Spacer()
                        Text("\(Int(settings.lineSpacing))")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    Slider(value: $settings.lineSpacing, in: 2...16, step: 1)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("邊距")
                        Spacer()
                        Text("\(Int(settings.margin))")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    Slider(value: $settings.margin, in: 10...40, step: 1)
                }

                Picker("主題", selection: $settings.themeName) {
                    ForEach(Themes.all, id: \.name) { theme in
                        Text(theme.name).tag(theme.name)
                    }
                }

                Picker("模式", selection: $settings.pageMode) {
                    ForEach(LibraryPageMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode.rawValue)
                    }
                }
                .pickerStyle(.segmented)

                Picker("翻頁特效", selection: $settings.pageEffect) {
                    ForEach(LibraryPageEffect.allCases) { effect in
                        Text(effect.rawValue).tag(effect.rawValue)
                    }
                }

                Toggle("簡體轉繁體", isOn: $settings.convertTraditional)
            } header: {
                Text("閱讀")
            }

            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("語速")
                        Spacer()
                        Text(String(format: "%.2f×", settings.speechRate))
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    Slider(value: $settings.speechRate, in: 0.3...0.7, step: 0.05)
                }
            } header: {
                Text("聽書")
            }

            Section {
                HStack(alignment: .top, spacing: 12) {
                    Image("shion-settings")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 48, height: 48)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("許咪閱讀")
                            .font(.subheadline.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                        Text("版本 \(appVersion)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("建置 \(BuildStamp.stamp)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
            } header: {
                Text("關於")
            }

            Section {
                NavigationLink {
                    LogView()
                } label: {
                    Label("閱讀診斷記錄", systemImage: "doc.text.magnifyingglass")
                }
            } header: {
                Text("診斷")
            }
        }
        .scrollContentBackground(.hidden)
        .background(LibraryPalette.cream.ignoresSafeArea())
        .navigationTitle("設定")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .tint(LibraryPalette.purple)
    }
}

// MARK: - 診斷記錄

struct LogView: View {
    @State private var logText = ""

    var body: some View {
        ScrollView {
            Text(logText.isEmpty ? "目前沒有診斷記錄。" : logText)
                .font(.system(.footnote, design: .monospaced))
                .foregroundColor(LibraryPalette.ink)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
        }
        .background(LibraryPalette.cream.ignoresSafeArea())
        .navigationTitle("診斷記錄")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button {
                    DiagLog.clear()
                    logText = DiagLog.read()
                } label: {
                    Image(systemName: "trash")
                }
                .accessibilityLabel("清除記錄")

                ShareLink(item: DiagLog.fileURL) {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel("匯出記錄")
            }
        }
        .onAppear {
            logText = DiagLog.read()
        }
    }
}

// MARK: - 文件選擇器（UIDocumentPicker asCopy，取代 .fileImporter）

private struct DocumentPicker: UIViewControllerRepresentable {
    let contentTypes: [UTType]
    let onPick: ([URL]) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        DiagLog.log("[Picker] 建立 UIDocumentPicker asCopy=true，types=\(contentTypes.map { $0.identifier }.joined(separator: ","))")
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onPick: ([URL]) -> Void
        private let onCancel: () -> Void

        init(onPick: @escaping ([URL]) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            let names = urls.map { $0.lastPathComponent }.joined(separator: ", ")
            DiagLog.log("[Picker] didPickDocumentsAt，\(urls.count) 個檔案：\(names)")
            onPick(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            DiagLog.log("[Picker] documentPickerWasCancelled")
            onCancel()
        }
    }
}
