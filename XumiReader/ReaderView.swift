import SwiftUI
import Foundation
import UIKit

private struct ReaderSearchHit: Identifiable {
    let id: Int
    let offset: Int
    let chapterIndex: Int
    let snippet: String
}

struct ReaderView: View {
    let book: Book
    @EnvironmentObject var store: LibraryStore
    @EnvironmentObject var settings: SettingsStore

    @StateObject private var speech = SpeechManager()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var isLoading = true
    @State private var loadError: String?

    @State private var chars: [Character] = []
    @State private var chapters: [Chapter] = []
    @State private var chapterText: String = ""

    @State private var chapterIndex = 0
    @State private var currentOffset = 0

    @State private var pageRanges: [Range<Int>] = []
    @State private var pageIndex = 0
    @State private var pageSize: CGSize = .zero

    @State private var showToolbar = true
    @State private var showSettingsPanel = false
    @State private var showTOC = false
    @State private var showBookmarks = false
    @State private var showSearch = false

    @State private var searchQuery = ""
    @State private var searchResults: [ReaderSearchHit] = []
    @State private var searchRan = false

    @State private var speechBase = 0
    @State private var loadToken = UUID()
    @State private var loadStarted = false
    @State private var convertedCache: [Int: String] = [:]
    @State private var chapterParagraphs: [String] = []
    @State private var displayPageText: String = ""
    @State private var pageTextCache: [String: String] = [:]
    @State private var splitDiagnostic: String = ""
    // 閱讀記憶：捲動段落追蹤與還原
    @State private var visibleParagraphs: Set<Int> = []
    @State private var currentParagraphIndex = 0
    @State private var restoreParagraphIndex: Int?
    @State private var restoreChapterIndex: Int?
    @State private var isRestoringScroll = false
    @State private var lastProgressSave = Date.distantPast
    // 翻頁特效狀態
    @State private var pageForward = true
    @State private var pageLayerZ: Double = 1
    @State private var isPageTurning = false
    @State private var pageNudge: CGFloat = 0

    // MARK: - 衍生資料

    private var theme: ReaderTheme { Themes.named(settings.themeName) }
    private var fontSizeValue: CGFloat { CGFloat(settings.fontSize) }
    private var lineSpacingValue: CGFloat { CGFloat(settings.lineSpacing) }
    private var marginValue: CGFloat { CGFloat(settings.margin) }
    private var isPaged: Bool { settings.pageMode != "捲動" }

    private var liveBook: Book {
        store.books.first(where: { $0.id == book.id }) ?? book
    }

    private var bookmarkOffsets: [Int] {
        liveBook.bookmarks.sorted()
    }

    private var isBookmarkedHere: Bool {
        bookmarkOffsets.contains(currentOffset)
    }

    private var currentChapterTitle: String {
        chapterTitle(at: chapterIndex)
    }

    private var percentText: String {
        guard !chars.isEmpty else { return "0.0%" }
        let p = Double(currentOffset) / Double(chars.count) * 100.0
        return String(format: "%.1f%%", min(100.0, max(0.0, p)))
    }

    private var pageInfoText: String {
        guard !pageRanges.isEmpty else { return "" }
        return "第 \(pageIndex + 1) / \(pageRanges.count) 頁"
    }

    private var rawPageText: String {
        guard pageRanges.indices.contains(pageIndex) else { return "" }
        let range = pageRanges[pageIndex]
        let low = max(0, min(chars.count, range.lowerBound))
        let high = max(low, min(chars.count, range.upperBound))
        guard low < high else { return "" }
        return String(chars[low..<high])
    }

    private var themeCycle: [String] {
        Themes.all.map { $0.name }
    }

    // MARK: - Body

    var body: some View {
        ZStack {
            theme.bg.ignoresSafeArea()

            contentView

            if showToolbar && !isLoading && loadError == nil {
                toolbarLayer
            }
        }
        .foregroundColor(theme.fg)
        .onAppear { start() }
        .onDisappear { finish() }
        .onChange(of: scenePhase) { phase in
            if phase == .background || phase == .inactive {
                persistProgress(force: true)
            }
        }
        .onChange(of: settings.convertTraditional) { _ in
            convertedCache.removeAll()
            pageTextCache.removeAll()
            refreshChapterDisplay()
            refreshPageText()
        }
        .sheet(isPresented: $showTOC) { tocSheet.presentationDetents([.medium, .large]).presentationDragIndicator(.visible) }
        .sheet(isPresented: $showBookmarks) { bookmarkSheet.presentationDetents([.medium, .large]).presentationDragIndicator(.visible) }
        .sheet(isPresented: $showSearch) { searchSheet.presentationDetents([.medium, .large]).presentationDragIndicator(.visible) }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }

    @ViewBuilder
    private var contentView: some View {
        if isLoading {
            VStack(spacing: 14) {
                ProgressView()
                Text("正在載入《\(book.title)》…")
                    .font(.system(size: 14))
                    .foregroundColor(theme.fg.opacity(0.7))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let message = loadError {
            errorView(message)
        } else if isPaged {
            pageModeView
        } else {
            scrollModeView
        }
    }

    // MARK: - 載入 / 離開

    private func start() {
        guard chars.isEmpty, !loadStarted else { return }
        loadStarted = true
        load()
        setupSpeechProgress()
    }

    private func load() {
        let token = UUID()
        loadToken = token
        isLoading = true
        loadError = nil
        convertedCache.removeAll()
        pageTextCache.removeAll()

        let book = self.book
        let store = self.store
        let convert = settings.convertTraditional
        // 用書庫最新紀錄（傳入的 book 是快照，進度可能已更新）
        let live = store.books.first(where: { $0.id == book.id }) ?? book
        let savedOffset = live.charOffset
        let savedChapter = live.lastChapterIndex
        let savedParagraph = live.scrollParagraphIndex
        let savedRatio = live.chapterRatio
        let loadStart = DispatchTime.now()

        // 讀檔/分章/Array/簡轉繁全部背景執行，主執行緒只顯示 loading 與最後賦值
        DispatchQueue.global(qos: .userInitiated).async {
            func ms(_ from: DispatchTime) -> Int {
                Int(Double(DispatchTime.now().uptimeNanoseconds - from.uptimeNanoseconds) / 1_000_000)
            }
            let tRead = DispatchTime.now()
            guard let raw = store.text(for: book) else {
                DispatchQueue.main.async {
                    guard self.loadToken == token else { return }
                    self.loadError = "無法讀取《\(book.title)》的內容。\n檔案可能已被移動或刪除，請回到書櫃重新匯入。"
                    self.isLoading = false
                    DiagLog.log("ReaderView 載入失敗：text(for:) 回傳 nil，bookID=\(book.id)")
                }
                return
            }
            let readMs = ms(tRead)
            let byteCount = raw.utf8.count

            guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                DispatchQueue.main.async {
                    guard self.loadToken == token else { return }
                    self.loadError = "《\(book.title)》的內容是空的。"
                    self.isLoading = false
                    DiagLog.log("ReaderView 載入失敗：內容為空，bookID=\(book.id)")
                }
                return
            }

            let tSplit = DispatchTime.now()
            let array = Array(raw)
            let splitResult = ChapterSplitter.splitWithDiagnostic(raw)
            var split = splitResult.chapters
            if split.isEmpty {
                split = [Chapter(index: 0, title: "全文", start: 0)]
            }
            let diagnostic = splitResult.diagnostic
            let splitMs = ms(tSplit)

            // 起始章定位（背景二分搜尋，不碰 @State）
            let target = max(0, min(array.count - 1, savedOffset))
            var lo = 0
            var hi = split.count - 1
            var index = 0
            while lo <= hi {
                let mid = (lo + hi) / 2
                if split[mid].start <= target {
                    index = mid
                    lo = mid + 1
                } else {
                    hi = mid - 1
                }
            }
            if savedOffset == 0, let savedChapter, split.indices.contains(savedChapter) {
                index = savedChapter
            }
            let boundsStart = max(0, min(array.count, split[index].start))
            let boundsEnd = max(boundsStart,
                                 min(array.count, index + 1 < split.count ? split[index + 1].start : array.count))
            let start = max(boundsStart, min(max(boundsStart, boundsEnd - 1), target))
            let rawChapter = boundsEnd > boundsStart ? String(array[boundsStart..<boundsEnd]) : ""

            // 簡轉繁只轉當前章節，不轉全書
            let tConvert = DispatchTime.now()
            let displayChapter = convert ? ChineseConvert.toTraditional(rawChapter) : rawChapter
            let convertMs = convert ? ms(tConvert) : 0
            let paragraphs = Self.makeParagraphs(displayChapter)
            let totalMs = ms(loadStart)

            DispatchQueue.main.async {
                guard self.loadToken == token else { return }
                self.chars = array
                self.chapters = split
                self.splitDiagnostic = diagnostic
                self.chapterIndex = index
                self.currentOffset = start
                // 還原章內位置：同章用存的段落，否則用比例/offset 估
                var restorePara: Int? = nil
                if paragraphs.count > 1 {
                    if savedChapter == index, let savedParagraph, savedParagraph > 0 {
                        restorePara = min(savedParagraph, paragraphs.count - 1)
                    } else if let savedRatio, savedRatio > 0.01 {
                        restorePara = min(paragraphs.count - 1,
                                           Int(savedRatio * Double(paragraphs.count - 1)))
                    } else if start > boundsStart, boundsEnd > boundsStart {
                        let ratio = Double(start - boundsStart) / Double(boundsEnd - boundsStart)
                        if ratio > 0.01 {
                            restorePara = min(paragraphs.count - 1,
                                               Int(ratio * Double(paragraphs.count - 1)))
                        }
                    }
                }
                self.restoreParagraphIndex = restorePara
                self.restoreChapterIndex = restorePara == nil ? nil : index
                self.currentParagraphIndex = restorePara ?? 0
                DiagLog.log("[進度] 還原 \(book.title) 章=\(index + 1)/\(split.count) "
                    + "段落=\(restorePara ?? 0)/\(paragraphs.count) offset=\(start)")
                self.chapterText = displayChapter
                self.chapterParagraphs = paragraphs
                if convert { self.convertedCache[index] = displayChapter }
                self.isLoading = false
                DiagLog.log("[開書] \(book.title) 檔案=\(byteCount)bytes 字數=\(array.count) 章數=\(split.count) "
                    + "讀檔=\(readMs)ms 分章=\(splitMs)ms 轉換當前章=\(convertMs)ms 總計=\(totalMs)ms 起始章=\(index) offset=\(start)")
            }
        }
    }

    /// 捲動模式段落切分：依換行分段，超長段再切塊，讓 LazyVStack 只渲染可視段落
    private static func makeParagraphs(_ text: String) -> [String] {
        var result: [String] = []
        for part in text.split(separator: "\n", omittingEmptySubsequences: true) {
            var rest = part
            while rest.count > 1500 {
                let cut = rest.index(rest.startIndex, offsetBy: 1500)
                result.append(String(rest[..<cut]))
                rest = rest[cut...]
            }
            if !rest.isEmpty { result.append(String(rest)) }
        }
        return result.isEmpty ? [""] : result
    }

    /// 當前章顯示文字：簡轉繁只轉當前章並快取，背景轉換、先顯示原文不卡 UI
    private func refreshChapterDisplay() {
        guard chapters.indices.contains(chapterIndex), !chars.isEmpty else { return }
        let index = chapterIndex
        let bounds = chapterBounds(index)
        let rawChapter = bounds.1 > bounds.0 ? String(chars[bounds.0..<bounds.1]) : ""
        guard settings.convertTraditional else {
            chapterText = rawChapter
            chapterParagraphs = Self.makeParagraphs(rawChapter)
            return
        }
        if let cached = convertedCache[index] {
            chapterText = cached
            chapterParagraphs = Self.makeParagraphs(cached)
            return
        }
        chapterText = rawChapter
        chapterParagraphs = Self.makeParagraphs(rawChapter)
        let token = loadToken
        DispatchQueue.global(qos: .userInitiated).async {
            let converted = ChineseConvert.toTraditional(rawChapter)
            DispatchQueue.main.async {
                guard self.loadToken == token else { return }
                self.convertedCache[index] = converted
                if self.chapterIndex == index {
                    self.chapterText = converted
                    self.chapterParagraphs = Self.makeParagraphs(converted)
                }
            }
        }
    }

    /// 翻頁模式當前頁顯示文字（逐頁轉換+快取）
    private func refreshPageText() {
        let raw = rawPageText
        guard settings.convertTraditional, !raw.isEmpty,
              pageRanges.indices.contains(pageIndex) else {
            displayPageText = raw
            return
        }
        let range = pageRanges[pageIndex]
        let key = "\(range.lowerBound)-\(range.upperBound)"
        if let cached = pageTextCache[key] {
            displayPageText = cached
            return
        }
        displayPageText = raw
        let token = loadToken
        DispatchQueue.global(qos: .userInitiated).async {
            let converted = ChineseConvert.toTraditional(raw)
            DispatchQueue.main.async {
                guard self.loadToken == token else { return }
                if self.pageTextCache.count > 200 { self.pageTextCache.removeAll() }
                self.pageTextCache[key] = converted
                if self.pageRanges.indices.contains(self.pageIndex),
                   self.pageRanges[self.pageIndex] == range {
                    self.displayPageText = converted
                }
            }
        }
    }

    /// 目前位置（捲動模式以可見段落推算 offset，翻頁模式用 currentOffset）
    private func progressSnapshot() -> (offset: Int, paragraph: Int, ratio: Double) {
        let bounds = chapterBounds(chapterIndex)
        if !isPaged, chapterParagraphs.count > 1 {
            let para = min(max(currentParagraphIndex, 0), chapterParagraphs.count - 1)
            let ratio = Double(para) / Double(chapterParagraphs.count - 1)
            let offset = bounds.0 + Int(ratio * Double(max(0, bounds.1 - bounds.0)))
            return (offset, para, ratio)
        }
        let length = max(1, bounds.1 - bounds.0)
        let ratio = Double(max(0, currentOffset - bounds.0)) / Double(length)
        return (currentOffset, currentParagraphIndex, min(max(ratio, 0), 1))
    }

    private func persistProgress(force: Bool) {
        guard !chars.isEmpty, chapters.indices.contains(chapterIndex) else { return }
        let snap = progressSnapshot()
        currentOffset = snap.offset
        store.updateProgress(bookID: book.id, charOffset: snap.offset,
                             chapterIndex: chapterIndex,
                             chapterTitle: chapterTitle(at: chapterIndex),
                             totalChapters: chapters.count,
                             paragraphIndex: snap.paragraph,
                             chapterRatio: snap.ratio,
                             force: force)
    }

    private func finish() {
        persistProgress(force: true)
        loadToken = UUID()
        speech.onProgress = nil
        speech.stop()
        DiagLog.log("ReaderView 離開：\(book.title)，offset \(currentOffset)")
    }

    private func setupSpeechProgress() {
        speech.onProgress = { relative in
            DispatchQueue.main.async {
                let total = self.chars.count
                guard total > 0 else { return }
                let global = min(total, max(0, self.speechBase + max(0, relative)))
                if abs(global - self.currentOffset) >= 60 {
                    self.currentOffset = global
                    self.store.updateProgress(bookID: self.book.id, charOffset: global)
                }
            }
        }
    }

    // MARK: - 章節工具

    private func chapterBounds(_ index: Int) -> (Int, Int) {
        guard chapters.indices.contains(index) else { return (0, 0) }
        let start = max(0, min(chars.count, chapters[index].start))
        let rawEnd = index + 1 < chapters.count ? chapters[index + 1].start : chars.count
        let end = max(start, min(chars.count, rawEnd))
        return (start, end)
    }

    private func chapterIndexForOffset(_ offset: Int) -> Int {
        guard !chapters.isEmpty else { return 0 }
        var low = 0
        var high = chapters.count - 1
        var answer = 0
        while low <= high {
            let mid = (low + high) / 2
            if chapters[mid].start <= offset {
                answer = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return answer
    }

    private func chapterTitle(at index: Int) -> String {
        guard chapters.indices.contains(index) else { return "" }
        let title = chapters[index].title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "第 \(index + 1) 章" : title
    }

    private func gotoChapter(_ index: Int, offset: Int?) {
        guard chapters.indices.contains(index) else { return }
        chapterIndex = index
        visibleParagraphs.removeAll()
        currentParagraphIndex = 0
        if restoreChapterIndex != index {
            restoreParagraphIndex = nil
            restoreChapterIndex = nil
        }
        let bounds = chapterBounds(index)
        refreshChapterDisplay()

        let upper = max(bounds.0, bounds.1 - 1)
        let target = offset.map { max(bounds.0, min(upper, $0)) } ?? bounds.0
        currentOffset = target

        if isPaged {
            rebuildPages(keepOffset: target)
        }
        persistProgress(force: false)
        DiagLog.log("ReaderView 切章 #\(index) \(chapterTitle(at: index)) offset=\(currentOffset)")
    }

    private func goNextChapter() {
        guard chapterIndex + 1 < chapters.count else { return }
        gotoChapter(chapterIndex + 1, offset: nil)
    }

    private func goPrevChapter() {
        guard chapterIndex > 0 else { return }
        gotoChapter(chapterIndex - 1, offset: nil)
    }

    // MARK: - 捲動模式

    private var scrollModeView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(Array(chapterParagraphs.enumerated()), id: \.offset) { paraIndex, paragraph in
                        Text(paragraph)
                            .id(paraIndex)
                            .font(.system(size: fontSizeValue))
                            .lineSpacing(lineSpacingValue)
                            .foregroundColor(theme.fg)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, marginValue)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    showToolbar.toggle()
                                }
                            }
                            .onAppear { paragraphAppeared(paraIndex) }
                            .onDisappear { visibleParagraphs.remove(paraIndex) }
                    }

                    HStack(spacing: 12) {
                        if chapterIndex > 0 {
                            chapterButton("上一章") { goPrevChapter() }
                        }
                        if chapterIndex + 1 < chapters.count {
                            chapterButton("下一章") { goNextChapter() }
                        } else {
                            Text("已到書末")
                                .font(.system(size: 13))
                                .foregroundColor(theme.fg.opacity(0.6))
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, marginValue)
                    .padding(.bottom, showToolbar ? 96 : 40)
                }
                .padding(.top, showToolbar ? 64 : 24)
            }
            .onAppear { restoreScroll(proxy) }
        }
        .id("scroll-\(chapterIndex)")
    }

    private func restoreScroll(_ proxy: ScrollViewProxy) {
        guard restoreChapterIndex == chapterIndex,
              let target = restoreParagraphIndex, target > 0,
              chapterParagraphs.indices.contains(target) else { return }
        isRestoringScroll = true
        currentParagraphIndex = target
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            proxy.scrollTo(target, anchor: .top)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            proxy.scrollTo(target, anchor: .top)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            self.isRestoringScroll = false
            self.restoreParagraphIndex = nil
            self.restoreChapterIndex = nil
            DiagLog.log("[進度] 捲動還原完成 段落=\(target)")
        }
    }

    private func paragraphAppeared(_ paraIndex: Int) {
        visibleParagraphs.insert(paraIndex)
        guard !isRestoringScroll, !isLoading else { return }
        guard let top = visibleParagraphs.min() else { return }
        if top != currentParagraphIndex {
            currentParagraphIndex = top
        }
        // 節流：最多每 1.5 秒寫一次進度（store 內再節流寫檔）
        let now = Date()
        guard now.timeIntervalSince(lastProgressSave) >= 1.5 else { return }
        lastProgressSave = now
        persistProgress(force: false)
    }

    private func chapterButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 15, weight: .medium))
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(theme.accent.opacity(0.16))
                .foregroundColor(theme.accent)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 翻頁模式

    private var pageModeView: some View {
        GeometryReader { geo in
            ZStack {
                if pageRanges.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    pageContent(size: geo.size)
                }
            }
            .onAppear {
                pageSize = geo.size
                rebuildPages(keepOffset: currentOffset)
            }
            .onChange(of: geo.size) { newSize in
                pageSize = newSize
                rebuildPages(keepOffset: currentOffset)
            }
            .onChange(of: settings.fontSize) { _ in
                rebuildPages(keepOffset: currentOffset)
            }
            .onChange(of: settings.lineSpacing) { _ in
                rebuildPages(keepOffset: currentOffset)
            }
            .onChange(of: settings.margin) { _ in
                rebuildPages(keepOffset: currentOffset)
            }
        }
    }

    private var pageIdentity: String {
        let start = pageRanges.indices.contains(pageIndex) ? pageRanges[pageIndex].lowerBound : currentOffset
        return "\(chapterIndex)-\(pageIndex)-\(start)"
    }

    private var pageEffectDuration: Double {
        switch settings.pageEffect {
        case "無特效": return 0.02
        case "淡入淡出": return 0.28
        default: return 0.45
        }
    }

    private func pageContent(size: CGSize) -> some View {
        ZStack {
            pageBody(size: size)
                .id(pageIdentity)
                .transition(.pageTurn(effect: settings.pageEffect, forward: pageForward))
                .zIndex(pageLayerZ)
            tapZones(size: size)
                .zIndex(10000)
        }
        .offset(x: pageNudge)
        .simultaneousGesture(pageSwipeGesture)
    }

    private var pageSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 24)
            .onEnded { value in
                let dx = value.translation.width
                let dy = value.translation.height
                guard abs(dx) > 56, abs(dx) > abs(dy) * 1.4 else { return }
                turnPage(forward: dx < 0)
            }
    }

    /// 翻頁入口：方向與層次先寫入同一更新週期，再 withAnimation 換頁
    private func turnPage(forward: Bool) {
        guard !isPageTurning else { return }
        let canGo = forward
            ? (pageIndex + 1 < pageRanges.count || chapterIndex + 1 < chapters.count)
            : (pageIndex > 0 || chapterIndex > 0)
        guard canGo else {
            // 首頁/末頁邊界回饋：輕震 + 回彈，不動頁碼
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
            DiagLog.log(forward ? "ReaderView 已到書末" : "ReaderView 已到書首")
            withAnimation(.spring(response: 0.16, dampingFraction: 0.55)) {
                pageNudge = forward ? -14 : 14
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.13) {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.75)) {
                    pageNudge = 0
                }
            }
            return
        }
        isPageTurning = true
        pageForward = forward
        // 只有「仿真翻頁 + 下一頁」舊頁在上（翻走露出新頁），其餘新頁在上
        pageLayerZ += (settings.pageEffect == "仿真翻頁" && forward) ? -1 : 1
        withAnimation(.easeInOut(duration: pageEffectDuration)) {
            if forward { goNextPage() } else { goPrevPage() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + pageEffectDuration + 0.02) {
            isPageTurning = false
        }
    }

    private func pageBody(size: CGSize) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(displayPageText)
                .font(.system(size: fontSizeValue))
                .lineSpacing(lineSpacingValue)
                .foregroundColor(theme.fg)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.horizontal, marginValue)
                .padding(.top, showToolbar ? 64 : 24)
                .padding(.bottom, 8)

            HStack(spacing: 8) {
                Text(pageInfoText)
                Spacer(minLength: 6)
                Text(currentChapterTitle)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 6)
                Text("全書 \(percentText)")
            }
            .font(.system(size: 12))
            .foregroundColor(theme.fg.opacity(0.6))
            .padding(.horizontal, marginValue)
            .padding(.bottom, showToolbar ? 84 : 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.bg)
        .contentShape(Rectangle())
    }

    private func tapZones(size: CGSize) -> some View {
        HStack(spacing: 0) {
            Color.clear
                .frame(width: max(1, size.width / 3))
                .contentShape(Rectangle())
                .onTapGesture { turnPage(forward: false) }

            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        showToolbar.toggle()
                    }
                    if showSettingsPanel {
                        showSettingsPanel = false
                    }
                }

            Color.clear
                .frame(width: max(1, size.width / 3))
                .contentShape(Rectangle())
                .onTapGesture { turnPage(forward: true) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func estimatedPageChars(size: CGSize) -> Int {
        let width = max(120, size.width - 2 * marginValue)
        let height = max(120, size.height - 120)
        let font = max(10, fontSizeValue)
        let charsPerLine = max(4, width / (font * 0.95))
        let lines = max(4, height / (font + lineSpacingValue))
        let total = Int((charsPerLine * lines).rounded())
        return min(3000, max(200, total))
    }

    private func rebuildPages(keepOffset anchor: Int) {
        guard !chars.isEmpty, chapters.indices.contains(chapterIndex) else {
            pageRanges = []
            pageIndex = 0
            return
        }

        let bounds = chapterBounds(chapterIndex)
        let limit = bounds.1
        let pageChars = estimatedPageChars(size: pageSize)

        var ranges: [Range<Int>] = []
        var cursor = bounds.0
        while cursor < limit {
            var end = min(cursor + pageChars, limit)
            if end < limit {
                var probe = end
                let probeLimit = min(limit, end + 80)
                while probe < probeLimit {
                    if chars[probe] == "\n" {
                        end = probe + 1
                        break
                    }
                    probe += 1
                }
            }
            if end <= cursor {
                end = min(cursor + pageChars, limit)
            }
            ranges.append(cursor..<end)
            cursor = end
        }

        if ranges.isEmpty {
            ranges = [bounds.0..<bounds.1]
        }

        pageRanges = ranges

        let upper = max(bounds.0, limit - 1)
        let target = max(bounds.0, min(upper, anchor))
        var index = 0
        for (i, range) in ranges.enumerated() where range.contains(target) {
            index = i
            break
        }
        pageIndex = index
        if ranges.indices.contains(index) {
            currentOffset = ranges[index].lowerBound
        }
        refreshPageText()
    }

    private func goNextPage() {
        guard !pageRanges.isEmpty else {
            goNextChapter()
            return
        }
        if pageIndex + 1 < pageRanges.count {
            pageIndex += 1
            currentOffset = pageRanges[pageIndex].lowerBound
            refreshPageText()
            store.updateProgress(bookID: book.id, charOffset: currentOffset)
        } else if chapterIndex + 1 < chapters.count {
            gotoChapter(chapterIndex + 1, offset: nil)
        } else {
            DiagLog.log("ReaderView 已到書末")
        }
    }

    private func goPrevPage() {
        guard !pageRanges.isEmpty else {
            goPrevChapter()
            return
        }
        if pageIndex > 0 {
            pageIndex -= 1
            currentOffset = pageRanges[pageIndex].lowerBound
            refreshPageText()
            store.updateProgress(bookID: book.id, charOffset: currentOffset)
        } else if chapterIndex > 0 {
            gotoChapter(chapterIndex - 1, offset: nil)
            if !pageRanges.isEmpty {
                pageIndex = pageRanges.count - 1
                currentOffset = pageRanges[pageIndex].lowerBound
                refreshPageText()
                store.updateProgress(bookID: book.id, charOffset: currentOffset)
            }
        }
    }

    // MARK: - 錯誤畫面

    private func errorView(_ message: String) -> some View {
        VStack(spacing: 18) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 44))
                .foregroundColor(theme.accent)

            Text("無法開啟這本書")
                .font(.system(size: 20, weight: .semibold))

            Text(message)
                .font(.system(size: 14))
                .multilineTextAlignment(.center)
                .foregroundColor(theme.fg.opacity(0.75))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 32)

            Button {
                load()
            } label: {
                Text("重新載入")
                    .font(.system(size: 15, weight: .medium))
                    .padding(.horizontal, 22)
                    .padding(.vertical, 10)
                    .background(theme.accent.opacity(0.16))
                    .foregroundColor(theme.accent)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)

            Button {
                dismiss()
            } label: {
                Text("返回書櫃")
                    .font(.system(size: 14))
                    .foregroundColor(theme.fg.opacity(0.7))
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }


    // MARK: - Toolbar

    private var toolbarLayer: some View {
        VStack(spacing: 0) {
            topBar
            Spacer(minLength: 0)
            if showSettingsPanel {
                settingsPanel
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }
            bottomBar
        }
        .transition(.opacity)
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(theme.fg)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Text(book.title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(theme.fg)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 4)

            Text(percentText)
                .font(.system(size: 13))
                .foregroundColor(theme.fg.opacity(0.7))
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(theme.bg.opacity(0.97))
        .overlay(
            Rectangle()
                .fill(theme.fg.opacity(0.08))
                .frame(height: 1),
            alignment: .bottom
        )
    }

    private var bottomBar: some View {
        HStack(spacing: 0) {
            toolButton(chapters.count > 1 ? "目錄 \(chapters.count)" : "目錄", "list.bullet") { showTOC = true }
            toolButton("書籤", isBookmarkedHere ? "bookmark.fill" : "bookmark") { showBookmarks = true }
            toolButton("搜尋", "magnifyingglass") { showSearch = true }
            speechMenu
            toolButton("設定", "textformat.size") {
                withAnimation(.easeInOut(duration: 0.18)) {
                    showSettingsPanel.toggle()
                }
            }
        }
        .padding(.top, 6)
        .padding(.bottom, 4)
        .background(theme.bg.opacity(0.97))
        .overlay(
            Rectangle()
                .fill(theme.fg.opacity(0.08))
                .frame(height: 1),
            alignment: .top
        )
    }

    private func toolButton(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 18))
                Text(title)
                    .font(.system(size: 10))
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .foregroundColor(theme.fg)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var speechMenu: some View {
        Menu {
            Button {
                startSpeech()
            } label: {
                Label("從目前位置播放", systemImage: "play.fill")
            }
            Button {
                speech.pause()
            } label: {
                Label("暫停", systemImage: "pause.fill")
            }
            .disabled(!speech.isSpeaking || speech.isPaused)
            Button {
                speech.resume()
            } label: {
                Label("繼續", systemImage: "playpause.fill")
            }
            .disabled(!speech.isPaused)
            Button(role: .destructive) {
                stopSpeech()
            } label: {
                Label("停止", systemImage: "stop.fill")
            }
            .disabled(!speech.isSpeaking)
        } label: {
            VStack(spacing: 3) {
                Image(systemName: speech.isSpeaking ? (speech.isPaused ? "pause.circle" : "waveform") : "speaker.wave.2")
                    .font(.system(size: 18))
                Text(speech.isSpeaking ? (speech.isPaused ? "已暫停" : "播放中") : "聽書")
                    .font(.system(size: 10))
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .foregroundColor(speech.isSpeaking ? theme.accent : theme.fg)
            .contentShape(Rectangle())
        }
    }



    private var settingsPanel: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Text("字級")
                    .font(.system(size: 13))
                    .foregroundColor(theme.fg.opacity(0.7))
                    .frame(width: 40, alignment: .leading)

                Button { decreaseFont() } label: {
                    Image(systemName: "textformat.size.smaller")
                        .foregroundColor(theme.fg)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Text("\(Int(fontSizeValue))")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(theme.fg)
                    .frame(width: 34)

                Button { increaseFont() } label: {
                    Image(systemName: "textformat.size.larger")
                        .foregroundColor(theme.fg)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 0)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    Button { cycleTheme() } label: {
                        Label("主題：\(theme.name)", systemImage: "paintpalette")
                            .font(.system(size: 14))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .foregroundColor(theme.fg)
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 0)

                    Button { cyclePageEffect() } label: {
                        Label(settings.pageEffect, systemImage: "rectangle.on.rectangle")
                            .font(.system(size: 14))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .foregroundColor(theme.fg)
                    }
                    .buttonStyle(.plain)

                    Button { togglePageMode() } label: {
                        Label(settings.pageMode, systemImage: "book")
                            .font(.system(size: 14))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .foregroundColor(theme.fg)
                    }
                    .buttonStyle(.plain)
                }

                VStack(alignment: .leading, spacing: 10) {
                    Button { cyclePageEffect() } label: {
                        Label("翻頁特效：\(settings.pageEffect)", systemImage: "rectangle.on.rectangle")
                            .font(.system(size: 14))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .foregroundColor(theme.fg)
                    }
                    .buttonStyle(.plain)

                    Button { cycleTheme() } label: {
                        Label("主題：\(theme.name)", systemImage: "paintpalette")
                            .font(.system(size: 14))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .foregroundColor(theme.fg)
                    }
                    .buttonStyle(.plain)

                    Button { togglePageMode() } label: {
                        Label(settings.pageMode, systemImage: "book")
                            .font(.system(size: 14))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .foregroundColor(theme.fg)
                    }
                    .buttonStyle(.plain)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(14)
        .background(theme.bg)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(theme.fg.opacity(0.15), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private func increaseFont() {
        settings.fontSize = min(30, settings.fontSize + 2)
    }

    private func decreaseFont() {
        settings.fontSize = max(14, settings.fontSize - 2)
    }

    private func cycleTheme() {
        let names = themeCycle
        let index = names.firstIndex(of: settings.themeName) ?? -1
        settings.themeName = names[(index + 1) % names.count]
    }

    private func cyclePageEffect() {
        let effects = ["仿真翻頁", "滑動", "覆蓋", "淡入淡出", "無特效"]
        let index = effects.firstIndex(of: settings.pageEffect) ?? -1
        settings.pageEffect = effects[(index + 1) % effects.count]
    }

    private func togglePageMode() {
        if settings.pageMode == "捲動" {
            settings.pageMode = "翻頁"
        } else {
            settings.pageMode = "捲動"
        }
    }

    // MARK: - 聽書

    private func startSpeech() {
        guard !chars.isEmpty else { return }
        let bounds = chapterBounds(chapterIndex)
        let start = max(bounds.0, min(max(bounds.0, bounds.1), currentOffset))
        guard start < bounds.1 else {
            DiagLog.log("ReaderView 聽書：目前位置已超出章節範圍")
            return
        }
        speechBase = start
        // 朗讀目前位置往後最多 30000 字（跨章連播，避免整本書一次塞爆 utterance 佇列）
        let speakEnd = min(chars.count, start + 30000)
        let rawText = String(chars[start..<speakEnd])
        let convert = settings.convertTraditional
        let rate = Float(settings.speechRate)
        let token = loadToken
        DispatchQueue.global(qos: .userInitiated).async {
            let text = convert ? ChineseConvert.toTraditional(rawText) : rawText
            DispatchQueue.main.async {
                guard self.loadToken == token else { return }
                self.speech.speak(text: text, from: 0, rate: rate)
            }
        }
        DiagLog.log("ReaderView 聽書開始：offset \(start)，長度 \(speakEnd - start)")
    }

    private func stopSpeech() {
        speech.stop()
        DiagLog.log("ReaderView 聽書停止：offset \(currentOffset)")
    }

    // MARK: - 書籤

    private func snippet(at offset: Int, before: Int = 12, after: Int = 28) -> String {
        guard !chars.isEmpty else { return "" }
        let low = max(0, min(chars.count, offset - before))
        let high = max(low, min(chars.count, offset + after))
        guard low < high else { return "" }
        return String(chars[low..<high]).replacingOccurrences(of: "\n", with: " ")
    }

    private func jump(to offset: Int) {
        let index = chapterIndexForOffset(offset)
        gotoChapter(index, offset: offset)
    }

    private var bookmarkSheet: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        store.toggleBookmark(bookID: book.id, offset: currentOffset)
                        DiagLog.log("ReaderView 切換書籤：offset \(currentOffset)")
                    } label: {
                        Label(isBookmarkedHere ? "移除此處書籤" : "加入目前位置書籤",
                              systemImage: isBookmarkedHere ? "bookmark.slash" : "bookmark")
                            .foregroundColor(theme.accent)
                    }
                    .buttonStyle(.plain)
                }

                Section("書籤列表") {
                    if bookmarkOffsets.isEmpty {
                        Text("尚無書籤")
                            .font(.system(size: 14))
                            .foregroundColor(theme.fg.opacity(0.6))
                    } else {
                        ForEach(bookmarkOffsets, id: \.self) { offset in
                            Button {
                                jump(to: offset)
                                showBookmarks = false
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("第 \(chapterIndexForOffset(offset) + 1) 章 · 位置 \(offset)")
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundColor(theme.fg)
                                    Text(snippet(at: offset))
                                        .font(.system(size: 12))
                                        .foregroundColor(theme.fg.opacity(0.6))
                                        .lineLimit(2)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(theme.bg)
            .foregroundColor(theme.fg)
            .navigationTitle("書籤")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("關閉") { showBookmarks = false }
                }
            }
        }
        .preferredColorScheme(nil)
    }

    // MARK: - 目錄

    private var tocSheet: some View {
        NavigationStack {
            List {
                Section {
                    Text("共 \(chapters.count) 章 · 目前第 \(chapterIndex + 1) 章")
                        .font(.system(size: 13))
                        .foregroundColor(theme.fg.opacity(0.7))
                    if chapters.count <= 1, !splitDiagnostic.isEmpty {
                        Text("分章診斷：\(splitDiagnostic)")
                            .font(.system(size: 11))
                            .foregroundColor(theme.fg.opacity(0.55))
                            .textSelection(.enabled)
                    }
                }
                ForEach(chapters.indices, id: \.self) { index in
                    Button {
                        gotoChapter(index, offset: nil)
                        showTOC = false
                    } label: {
                        HStack(spacing: 8) {
                            Text(chapterTitle(at: index))
                                .font(.system(size: 15, weight: index == chapterIndex ? .semibold : .regular))
                                .foregroundColor(index == chapterIndex ? theme.accent : theme.fg)
                                .lineLimit(2)
                            Spacer(minLength: 0)
                            if index == chapterIndex {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(theme.accent)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(theme.bg)
            .foregroundColor(theme.fg)
            .navigationTitle("目錄")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("關閉") { showTOC = false }
                }
            }
        }
    }

    // MARK: - 搜尋

    private var searchSheet: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    TextField("輸入關鍵字", text: $searchQuery)
                        .textFieldStyle(.roundedBorder)
                        .submitLabel(.search)
                        .onSubmit { runSearch(searchQuery) }

                    Button("搜尋") { runSearch(searchQuery) }
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(theme.accent)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                if searchResults.isEmpty {
                    VStack(spacing: 10) {
                        Text(searchRan ? "沒有找到符合的內容" : "輸入關鍵字後開始搜尋")
                            .font(.system(size: 14))
                            .foregroundColor(theme.fg.opacity(0.6))
                        if searchRan {
                            Text("（最多顯示 200 筆）")
                                .font(.system(size: 12))
                                .foregroundColor(theme.fg.opacity(0.4))
                        }
                    }
                    .padding(.top, 40)
                    Spacer(minLength: 0)
                } else {
                    List(searchResults) { hit in
                        Button {
                            jump(to: hit.offset)
                            showSearch = false
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("第 \(hit.chapterIndex + 1) 章 · 位置 \(hit.offset)")
                                    .font(.system(size: 12))
                                    .foregroundColor(theme.accent)
                                Text(hit.snippet)
                                    .font(.system(size: 14))
                                    .foregroundColor(theme.fg)
                                    .lineLimit(3)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .background(theme.bg)
            .foregroundColor(theme.fg)
            .navigationTitle("搜尋")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("關閉") { showSearch = false }
                }
            }
        }
    }

    private func runSearch(_ raw: String) {
        let keyword = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        searchRan = true
        guard !keyword.isEmpty, !chars.isEmpty else {
            searchResults = []
            return
        }
        let snapshot = chars
        let chapterStarts = chapters.map { $0.start }
        let token = loadToken
        // 全文搜尋背景執行；原文未轉換，關鍵字同時試繁體與簡體形
        DispatchQueue.global(qos: .userInitiated).async {
            var needles: [[Character]] = [Array(keyword)]
            let simplified = ChineseConvert.toSimplified(keyword)
            if simplified != keyword { needles.append(Array(simplified)) }
            let total = snapshot.count
            var found: [Int: ReaderSearchHit] = [:]
            for needle in needles {
                let length = needle.count
                guard length > 0, total >= length else { continue }
                var cursor = 0
                while cursor <= total - length && found.count < 200 {
                    if snapshot[cursor] == needle[0] {
                        var matched = true
                        var k = 1
                        while k < length {
                            if snapshot[cursor + k] != needle[k] {
                                matched = false
                                break
                            }
                            k += 1
                        }
                        if matched {
                            if found[cursor] == nil {
                                let low = max(0, cursor - 18)
                                let high = min(total, cursor + length + 18)
                                var snippet = String(snapshot[low..<high])
                                snippet = snippet.replacingOccurrences(of: "\n", with: " ")
                                var chapterIndex = 0
                                for (i, startAt) in chapterStarts.enumerated() where startAt <= cursor {
                                    chapterIndex = i
                                }
                                found[cursor] = ReaderSearchHit(id: cursor,
                                                                 offset: cursor,
                                                                 chapterIndex: chapterIndex,
                                                                 snippet: snippet)
                            }
                            cursor += length
                            continue
                        }
                    }
                    cursor += 1
                }
            }
            let results = found.values.sorted { $0.offset < $1.offset }
            DispatchQueue.main.async {
                guard self.loadToken == token else { return }
                self.searchResults = results
                DiagLog.log("ReaderView 搜尋「\(keyword)」共 \(results.count) 筆")
            }
        }
    }
}


// MARK: - 翻頁特效

/// 仿真翻頁：繞書脊（左緣）3D 旋轉 + 陰影漸層模擬紙張抬起
private struct PageCurlModifier: ViewModifier, Animatable {
    var angle: Double
    var shade: Double

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(angle, shade) }
        set { angle = newValue.first; shade = newValue.second }
    }

    func body(content: Content) -> some View {
        content
            .overlay(
                LinearGradient(
                    colors: [
                        Color.black.opacity(shade * 0.55),
                        Color.black.opacity(shade * 0.15),
                        Color.clear
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .allowsHitTesting(false)
            )
            .rotation3DEffect(
                .degrees(angle),
                axis: (x: 0, y: 1, z: 0),
                anchor: .leading,
                anchorZ: 0,
                perspective: 0.6
            )
    }
}

/// 讓被移除的舊頁留在原位直到動畫結束（覆蓋 / 上一頁翻入用）
private struct PageHoldModifier: ViewModifier, Animatable {
    var progress: CGFloat = 0

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        content.opacity(progress >= 0.999 ? 0 : 1)
    }
}

private extension AnyTransition {
    static func pageTurn(effect: String, forward: Bool) -> AnyTransition {
        let inEdge: Edge = forward ? .trailing : .leading
        let outEdge: Edge = forward ? .leading : .trailing
        switch effect {
        case "無特效":
            return .identity
        case "淡入淡出":
            return .asymmetric(insertion: .opacity, removal: .opacity)
        case "滑動":
            return .asymmetric(insertion: .move(edge: inEdge),
                               removal: .move(edge: outEdge))
        case "覆蓋":
            return .asymmetric(
                insertion: .move(edge: inEdge),
                removal: .modifier(active: PageHoldModifier(progress: 1),
                                   identity: PageHoldModifier(progress: 0))
            )
        default: // 仿真翻頁
            let flip = AnyTransition.modifier(
                active: PageCurlModifier(angle: -90, shade: 0.85),
                identity: PageCurlModifier(angle: 0, shade: 0)
            )
            let hold = AnyTransition.modifier(
                active: PageHoldModifier(progress: 1),
                identity: PageHoldModifier(progress: 0)
            )
            return forward
                ? .asymmetric(insertion: .identity, removal: flip)
                : .asymmetric(insertion: flip, removal: hold)
        }
    }
}
