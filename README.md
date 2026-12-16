# 許咪閱讀 XumiReader v1

iOS 本地小說閱讀器（多多閱讀替代品自製版）。SwiftUI 原生、iOS 16+、無第三方依賴、無廣告、無帳號、純本地。

- Bundle ID：`cc.rurudo.xumireader`，顯示名「許咪閱讀」
- 匯入 TXT / EPUB / MD：檔案 App 匯入、其他 App 分享開啟、Wi-Fi 傳書（同網域瀏覽器上傳）
- 編碼自動辨識 GB18030 / Big5 / UTF-8 / UTF-16；簡轉繁可開關（顯示時轉換，原文保留）
- 書架資料夾（新增/移動/長按刪除）、搜尋、排序（最近閱讀/加入時間/書名）、進度記憶
- 自動分章目錄、字級/行距/邊距、紙色/護眼/粉紫/夜間主題、捲動＋點擊翻頁、書籤、全文搜尋
- 系統語音聽書（背景播放，一次朗讀目前位置往後 30000 字，跨章連播）
- 設定頁顯示版本與建置戳；診斷 log 在「設定 → 診斷記錄」可查看/匯出

## 怎麼編出 IPA（GitHub Actions）

GitHub connector 目前已連線（2026-12-16 檢查：connected）。兩個選項：

**選項 A：Ming 自己建 repo（最穩）**
1. GitHub 建一個新 repo（例如 `xumi-reader`，公開或私人皆可）。
2. 把本 zip 解壓後的全部檔案上傳到 repo 根目錄（**包含 `.github/workflows/build-ipa.yml`**，網頁上傳時注意隱藏資料夾也要傳；用 git push 最保險）。
3. 到 repo 的 **Actions** 分頁 → 「Build unsigned IPA」→ **Run workflow**（push 到 main 也會自動跑）。
4. 跑完在該次 run 的 **Artifacts** 下載 `XumiReader-unsigned-ipa`，解壓得到 `XumiReader-unsigned.ipa`。
5. 用自己的證書 / AltStore / SideStore 簽名安裝。

**選項 B：讓 Muse 代推**
把 repo 建好並在 Muse 的 GitHub App 選取該 repo 後跟 Muse 說一聲，Muse 再推檔案（注意：GitHub App 可能沒有 workflows 權限，workflow 檔推不上去時需 Ming 手動補傳該一個檔案，許咪鍵盤曾遇到）。

本機有 Mac 的話：`brew install xcodegen && xcodegen generate && open XumiReader.xcodeproj`。

## 測試清單（裝好後照順序測，失敗先看診斷 log）

用 `samples/` 裡三個測試檔：
1. 匯入 `測試-GBK簡體.txt` → 顯示繁體、無亂碼；設定關掉「簡體轉繁體」重開書 → 變回簡體。
2. 匯入 `測試-Big5繁體.txt` → 繁體正常，目錄有楔子/第一章/第二章。
3. 匯入 `測試-EPUB.epub` → 兩章內容都看得到，`&` 正常顯示。
4. Wi-Fi 傳書：點書架右上 Wi-Fi 圖示，電腦瀏覽器開顯示的網址（同一個 Wi-Fi，首次會跳本機網路權限要允許），上傳一本 TXT。
5. 閱讀：捲動模式上下滑；設定切「翻頁」，點右側下一頁、左側上一頁、中間開關工具列。
6. 目錄跳章、書籤加入後跳回、搜尋關鍵字跳轉。
7. 聽書：播放後鎖屏，應繼續朗讀；暫停/繼續/停止正常。
8. 殺掉 App 重開 → 進度還在；設定頁建置戳是編譯日期（不是 dev-local）。
9. 長按書卡：改名、移動資料夾、刪除；長按資料夾標籤可刪除資料夾。

## 已知限制 v1

- 捲動模式進度以「章」為單位記憶（翻頁模式精確到頁）。
- EPUB 只抽純文字（無插圖/原排版），ZIP64 與加密 EPUB 不支援，失敗會顯示明確錯誤。
- 聽書一次最多朗讀 30000 字，唸完要再按一次播放。
- 尚未在真機驗證（開發環境無 Xcode），第一次 Actions 編譯若報錯，把 build log 給 Muse 修。
