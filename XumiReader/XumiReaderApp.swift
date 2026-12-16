import SwiftUI

@main
struct XumiReaderApp: App {
    @StateObject private var store = LibraryStore()
    @StateObject private var settings = SettingsStore.shared
    @State private var importError: String?

    init() {
        DiagLog.log("許咪閱讀啟動，建置戳 \(BuildStamp.stamp)")
    }

    var body: some Scene {
        WindowGroup {
            LibraryView(importError: $importError)
                .environmentObject(store)
                .environmentObject(settings)
                .onOpenURL { url in
                    DiagLog.log("onOpenURL 匯入：\(url.lastPathComponent)")
                    do {
                        let book = try store.importFile(url: url)
                        DiagLog.log("分享匯入成功：\(book.title)")
                    } catch {
                        let message = "匯入「\(url.lastPathComponent)」失敗：\(error.localizedDescription)"
                        DiagLog.log(message)
                        importError = message
                    }
                }
        }
    }
}
