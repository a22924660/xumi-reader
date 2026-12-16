# 許咪閱讀 XumiReader

iOS 本地小說閱讀器。SwiftUI 原生、iOS 16+、無第三方依賴、無廣告、無帳號、純本地——書都在你手機裡，不上傳任何地方。

多多閱讀下架之後自製的替代品，照著「乾淨本地閱讀器」的路子做。

## 功能

- **匯入**：TXT / EPUB / MD，從「檔案」App 匯入、其他 App 分享開啟，或 Wi-Fi 傳書（同網域電腦瀏覽器開網頁整批上傳）
- **不亂碼**：自動辨識 GB18030 / Big5 / UTF-8 / UTF-16 編碼；簡體轉繁體可開關（顯示時轉換，原文保留，關掉就變回簡體）
- **書架**：資料夾分類（新增／移動／長按刪除）、搜尋、排序（最近閱讀／加入時間／書名）、閱讀進度自動記憶
- **閱讀**：自動分章目錄（第X章／節／回／卷、楔子、序章、番外…）、字級／行距／邊距可調、紙色／護眼／粉紫／夜間四種主題、捲動＋點擊翻頁、書籤、全文搜尋
- **聽書**：系統語音朗讀，背景播放、鎖屏繼續，跨章連播（一次最多 30,000 字）
- **診斷**：設定頁顯示版本與建置戳；「設定 → 診斷記錄」可查看／匯出 log

## 安裝

到 [Releases](../../releases) 下載 `XumiReader-unsigned.ipa`，用自己的證書或 AltStore / SideStore 簽名安裝。IPA 未簽名，Bundle ID 為 `cc.rurudo.xumireader`。

## 自己編譯

有 Mac：`brew install xcodegen && xcodegen generate && open XumiReader.xcodeproj`

沒 Mac：fork 本 repo 後到 Actions 分頁跑「Build unsigned IPA」，或 push 到 main 自動編譯，產物在該次 run 的 Artifacts。

> icon 與詩音圖以 base64 放在 `assets-base64/`，workflow 編譯前會自動還原成 PNG；本機編譯請先依 workflow 步驟手動還原。

## 已知限制（v1）

- 捲動模式進度以「章」為單位記憶（翻頁模式精確到頁）
- EPUB 只抽純文字（無插圖／原排版），ZIP64 與加密 EPUB 不支援
- 聽書一次最多朗讀 30,000 字
- 超大 TXT 開書可能頓一下

## 授權

MIT License，見 [LICENSE](LICENSE)。
