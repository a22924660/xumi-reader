import SwiftUI
import Foundation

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

    private var pageText: String {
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
        guard chars.isEmpty else { return }
        load()
        setupSpeechProgress()
    }

    private func load() {
        isLoading = true
        loadError = nil

        guard let raw = store.text(for: book) else {
            loadError = "無法讀取《\(book.title)》的內容。\n檔案可能已被移動或刪除，請回到書櫃重新匯入。"
            isLoading = false
            DiagLog.log("ReaderView 載入失敗：text(for:) 回傳 nil，bookID=\(book.id)")
            return
        }

        var text = raw
        if settings.convertTraditional {
            text = ChineseConvert.toTraditional(text)
        }

        guard !text.isEmpty else {
            loadError = "《\(book.title)》的內容是空的。"
            isLoading = false
            DiagLog.log("ReaderView 載入失敗：內容為空，bookID=\(book.id)")
            return
        }

        let array = Array(text)
        chars = array

        var split = ChapterSplitter.split(text)
        if split.isEmpty {
            split = [Chapter(index: 0, title: "全文", start: 0)]
        }
        chapters = split

        let target = max(0, min(array.count - 1, book.charOffset))
        let index = chapterIndexForOffset(target)
        chapterIndex = index

        let bounds = chapterBounds(index)
        let start = max(bounds.0, min(max(bounds.0, bounds.1 - 1), target))
        currentOffset = start
        chapterText = bounds.1 > bounds.0 ? String(array[bounds.0..<bounds.1]) : ""

        isLoading = false
        DiagLog.log("ReaderView 載入完成：\(book.title)，\(array.count) 字，\(split.count) 章，起始章 \(index)，offset \(currentOffset)")
    }

    private func finish() {
        speech.onProgress = nil
        speech.stop()
        if !chars.isEmpty {
            store.updateProgress(bookID: book.id, charOffset: currentOffset)
            store.saveNow()
        }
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
        let bounds = chapterBounds(index)
        chapterText = bounds.1 > bounds.0 ? String(chars[bounds.0..<bounds.1]) : ""

        let upper = max(bounds.0, bounds.1 - 1)
        let target = offset.map { max(bounds.0, min(upper, $0)) } ?? bounds.0
        currentOffset = target

        if isPaged {
            rebuildPages(keepOffset: target)
        }
        store.updateProgress(bookID: book.id, charOffset: currentOffset)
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
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text(chapterText)
                    .font(.system(size: fontSizeValue))
                    .lineSpacing(lineSpacingValue)
                    .foregroundColor(theme.fg)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, marginValue)
                    .padding(.top, showToolbar ? 64 : 24)
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showToolbar.toggle()
                        }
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
        }
        .id("scroll-\(chapterIndex)")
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

    private func pageContent(size: CGSize) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(pageText)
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
        .contentShape(Rectangle())
        .overlay(tapZones(size: size))
    }

    private func tapZones(size: CGSize) -> some View {
        HStack(spacing: 0) {
            Color.clear
                .frame(width: max(1, size.width / 3))
                .contentShape(Rectangle())
                .onTapGesture { goPrevPage() }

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
                .onTapGesture { goNextPage() }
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
    }

    private func goNextPage() {
        guard !pageRanges.isEmpty else {
            goNextChapter()
            return
        }
        if pageIndex + 1 < pageRanges.count {
            pageIndex += 1
            currentOffset = pageRanges[pageIndex].lowerBound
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
            store.updateProgress(bookID: book.id, charOffset: currentOffset)
        } else if chapterIndex > 0 {
            gotoChapter(chapterIndex - 1, offset: nil)
            if !pageRanges.isEmpty {
                pageIndex = pageRanges.count - 1
                currentOffset = pageRanges[pageIndex].lowerBound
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
            toolButton("目錄", "list.bullet") { showTOC = true }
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
        let text = String(chars[start..<speakEnd])
        speech.speak(text: text, from: 0, rate: Float(settings.speechRate))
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
        guard !keyword.isEmpty else {
            searchResults = []
            return
        }
        let needle = Array(keyword)
        guard !needle.isEmpty, !chars.isEmpty else {
            searchResults = []
            return
        }

        let total = chars.count
        let length = needle.count
        var results: [ReaderSearchHit] = []
        results.reserveCapacity(32)

        var cursor = 0
        while cursor <= total - length && results.count < 200 {
            if chars[cursor] == needle[0] {
                var matched = true
                var k = 1
                while k < length {
                    if chars[cursor + k] != needle[k] {
                        matched = false
                        break
                    }
                    k += 1
                }
                if matched {
                    let low = max(0, cursor - 18)
                    let high = min(total, cursor + length + 18)
                    var snippet = String(chars[low..<high])
                    snippet = snippet.replacingOccurrences(of: "\n", with: " ")
                    results.append(ReaderSearchHit(id: cursor,
                                                   offset: cursor,
                                                   chapterIndex: chapterIndexForOffset(cursor),
                                                   snippet: snippet))
                    cursor += length
                    continue
                }
            }
            cursor += 1
        }

        searchResults = results
        DiagLog.log("ReaderView 搜尋「\(keyword)」共 \(results.count) 筆")
    }
}
