import Foundation

/// 建置戳：GitHub Actions 編譯前會以 sed 換成實際日期時間，用來分辨新舊版。
enum BuildStamp {
    static let stamp = "dev-local"
}
