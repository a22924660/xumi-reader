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
    @State private var showWiFi = false
    @State private var activeAlert: LibraryAlert?
    @State private var renameText = ""
    @State private var newFolderName = ""
    @State private var pendingDelete: Book?
    @State private var showDeleteDialog = false

    var body: some View {
        NavigationStack {
            ZStack {
                LibraryPalette.cream.ignoresSafeArea()
                content
            }
            .navigationTitle("許咪閱讀")
            .navigationBarTitleDisplayMode(.large)
            .searchable(text: $searchText,
                        placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "搜尋書名")
            .toolbar { toolbarContent }
            .sheet(isPresented: $showWiFi) {
                WiFiSheet(store: store)
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: allowedTypes,
                          allowsMultipleSelection: true) { result in
                handleImport(result)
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
            .tint(LibraryPalette.purple)
        }
    }

    // MARK: 內容

    private var content: some View {
        VStack(spacing: 10) {
            folderChips

            HStack {
                Text("共 \(filteredBooks.count) 本")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                sortMenu
            }
            .padding(.horizontal, 16)

            if filteredBooks.isEmpty {
                emptyState
            } else {
                bookGrid
            }
        }
        .padding(.top, 4)
    }

    private var bookGrid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 14),
                                GridItem(.flexible(), spacing: 14)],
                      spacing: 14) {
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
            .padding(.bottom, 24)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)

            Image("shion-empty")
                .resizable()
                .scaledToFit()
                .frame(height: 180)

            Text("書架空空的，匯入一本小說陪詩音一起讀吧")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            Button {
                showImporter = true
            } label: {
                Label("匯入書籍", systemImage: "plus.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 20)
                    .padding(.vertical, 11)
                    .background(Capsule().fill(LibraryPalette.purple))
                    .foregroundColor(.white)
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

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
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Capsule().fill(selected ? LibraryPalette.pink : Color.white))
                .foregroundColor(selected ? .white : LibraryPalette.purple)
                .overlay(
                    Capsule().stroke(LibraryPalette.pink.opacity(selected ? 0 : 0.35), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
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
            .font(.caption.weight(.semibold))
            .foregroundColor(LibraryPalette.purple)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Capsule().fill(Color.white))
        }
    }

    private var currentSortName: String {
        LibrarySortKey(rawValue: settings.sortName)?.rawValue ?? LibrarySortKey.recent.rawValue
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigationBarLeading) {
            Button {
                newFolderName = ""
                activeAlert = .newFolder
            } label: {
                Image(systemName: "folder.badge.plus")
            }
            .accessibilityLabel("新增資料夾")
        }

        ToolbarItemGroup(placement: .navigationBarTrailing) {
            Button {
                showImporter = true
            } label: {
                Image(systemName: "square.and.arrow.down")
            }
            .accessibilityLabel("匯入書籍")

            Button {
                showWiFi = true
            } label: {
                Image(systemName: "wifi")
            }
            .accessibilityLabel("Wi-Fi 傳書")

            NavigationLink {
                SettingsView()
            } label: {
                Image(systemName: "gearshape")
            }
            .accessibilityLabel("設定")
        }
    }

    // MARK: 資料整理

    private var filteredBooks: [Book] {
        var list = store.books

        if let folder = selectedFolder {
            list = list.filter { $0.folder == folder }
        }

        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !keyword.isEmpty {
            list = list.filter { $0.title.localizedCaseInsensitiveContains(keyword) }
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
        var types: [UTType] = [.plainText]
        if let epub = UTType(filenameExtension: "epub") {
            types.append(epub)
        }
        return types
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            activeAlert = .importFailed(error.localizedDescription)

        case .success(let urls):
            guard !urls.isEmpty else { return }

            var successCount = 0
            var failures: [String] = []

            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    _ = try store.importFile(url: url)
                    successCount += 1
                } catch {
                    failures.append("\(url.lastPathComponent)：\(error.localizedDescription)")
                }
            }

            store.saveNow()

            if failures.isEmpty {
                activeAlert = .importSummary("成功匯入 \(successCount) 本書。")
            } else if successCount > 0 {
                activeAlert = .importSummary("成功 \(successCount) 本，失敗 \(failures.count) 本。\n" + failures.joined(separator: "\n"))
            } else {
                activeAlert = .importFailed(failures.joined(separator: "\n"))
            }
        }
    }

    private func consumeImportError(_ message: String?) {
        guard let message, !message.isEmpty else { return }
        importError = nil
        activeAlert = .importFailed(message)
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
        let raw = String(describing: book.folder)
        return (raw.isEmpty || raw == "nil") ? "未分類" : raw
    }

    private var formatLabel: String {
        String(describing: book.sourceFormat).uppercased()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(
                        LinearGradient(colors: [LibraryPalette.softPink,
                                                LibraryPalette.pink.opacity(0.55)],
                                       startPoint: .topLeading,
                                       endPoint: .bottomTrailing)
                    )
                    .frame(height: 108)
                    .overlay(
                        Image(systemName: "book.closed.fill")
                            .font(.system(size: 30, weight: .semibold))
                            .foregroundColor(.white.opacity(0.92))
                    )

                Text(formatLabel)
                    .font(.system(size: 10, weight: .bold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.white.opacity(0.92)))
                    .foregroundColor(LibraryPalette.purple)
                    .padding(8)
            }

            Text(book.title)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(LibraryPalette.ink)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(height: 38, alignment: .topLeading)

            Text(folderLabel)
                .font(.caption2)
                .foregroundColor(LibraryPalette.purple.opacity(0.85))
                .lineLimit(1)

            HStack(spacing: 6) {
                ProgressView(value: progressValue)
                    .progressViewStyle(.linear)
                    .tint(LibraryPalette.purple)
                Text("\(Int(progressValue * 100))%")
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.white)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(LibraryPalette.pink.opacity(0.25), lineWidth: 1)
        )
        .shadow(color: LibraryPalette.pink.opacity(0.12), radius: 6, x: 0, y: 3)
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
            VStack(spacing: 18) {
                Spacer(minLength: 8)

                Image(systemName: "wifi.router.fill")
                    .font(.system(size: 46, weight: .semibold))
                    .foregroundColor(LibraryPalette.purple)

                Text("在同一個 Wi-Fi 網域下，用瀏覽器打開這個網址就能傳書給詩音")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)

                Text(server.urlString ?? "伺服器啟動中…")
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .foregroundColor(LibraryPalette.purple)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                    .padding(.vertical, 16)
                    .padding(.horizontal, 18)
                    .frame(maxWidth: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(LibraryPalette.softPink)
                    )
                    .padding(.horizontal, 24)

                Label(server.isRunning ? "伺服器運作中" : "伺服器已停止",
                      systemImage: server.isRunning ? "checkmark.circle.fill" : "stop.circle")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(server.isRunning ? .green : .secondary)

                Text(status)
                    .font(.footnote)
                    .foregroundColor(LibraryPalette.ink)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)

                Button {
                    #if canImport(UIKit)
                    UIPasteboard.general.string = server.urlString
                    status = "網址已複製"
                    #endif
                } label: {
                    Label("複製網址", systemImage: "doc.on.doc")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(Capsule().fill(LibraryPalette.pink))
                        .foregroundColor(.white)
                }
                .buttonStyle(.plain)

                Spacer()
            }
            .frame(maxWidth: .infinity)
            .background(LibraryPalette.cream.ignoresSafeArea())
            .navigationTitle("Wi-Fi 傳書")
            .navigationBarTitleDisplayMode(.inline)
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
            server.start()
            status = "等待檔案上傳…"
        }
        .onDisappear {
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
                HStack(spacing: 12) {
                    Image("shion-settings")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 48, height: 48)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                    VStack(alignment: .leading, spacing: 2) {
                        Text("許咪閱讀")
                            .font(.subheadline.weight(.semibold))
                        Text("版本 \(appVersion)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text("建置 \(BuildStamp.stamp)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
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
