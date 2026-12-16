import Foundation
import Compression

// MARK: - 1) 文字編碼偵測與解碼

enum TextDecode {

    private static let gb18030Encoding: String.Encoding = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))

    private static let big5Encoding: String.Encoding = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.big5.rawValue)))

    static func decode(_ data: Data) -> (text: String, encodingName: String)? {
        guard !data.isEmpty else { return ("", "UTF-8") }

        // 1. BOM 優先判斷
        if data.count >= 3, byte(data, 0) == 0xEF, byte(data, 1) == 0xBB, byte(data, 2) == 0xBF {
            let body = data.subdata(in: (data.startIndex + 3)..<data.endIndex)
            if let s = String(data: body, encoding: .utf8) {
                return (normalizeNewlines(stripBOM(s)), "UTF-8")
            }
        }
        if data.count >= 2 {
            let b0 = byte(data, 0)
            let b1 = byte(data, 1)
            if b0 == 0xFF && b1 == 0xFE {
                let body = data.subdata(in: (data.startIndex + 2)..<data.endIndex)
                if let s = decodeUTF16(body, littleEndian: true) {
                    return (normalizeNewlines(stripBOM(s)), "UTF-16LE")
                }
            } else if b0 == 0xFE && b1 == 0xFF {
                let body = data.subdata(in: (data.startIndex + 2)..<data.endIndex)
                if let s = decodeUTF16(body, littleEndian: false) {
                    return (normalizeNewlines(stripBOM(s)), "UTF-16BE")
                }
            }
        }

        // 2. 無 BOM：依序嘗試並以品質分數挑選
        var best: (text: String, name: String, score: Int)? = nil

        func consider(_ text: String?, _ name: String) {
            guard let t = text, !t.isEmpty else { return }
            let sc = badScore(t)
            if let b = best {
                if sc < b.score { best = (t, name, sc) }
            } else {
                best = (t, name, sc)
            }
        }

        if let s = String(data: data, encoding: .utf8) {
            let sc = badScore(s)
            if sc == 0 { return (normalizeNewlines(stripBOM(s)), "UTF-8") }
            consider(s, "UTF-8")
        }
        consider(String(data: data, encoding: gb18030Encoding), "GB18030")
        consider(String(data: data, encoding: big5Encoding), "Big5")
        consider(decodeUTF16(data, littleEndian: true), "UTF-16LE")
        consider(decodeUTF16(data, littleEndian: false), "UTF-16BE")

        guard let b = best else { return nil }
        let scalarCount = max(1, b.text.unicodeScalars.count)
        // 壞字元比例過高視為解碼失敗
        if b.score > 0 && b.score * 100 > scalarCount { return nil }
        return (normalizeNewlines(stripBOM(b.text)), b.name)
    }

    // MARK: 內部工具

    private static func byte(_ d: Data, _ offset: Int) -> UInt8 {
        guard offset >= 0 else { return 0 }
        let i = d.startIndex + offset
        guard i >= d.startIndex, i < d.endIndex else { return 0 }
        return d[i]
    }

    private static func stripBOM(_ s: String) -> String {
        if s.hasPrefix("\u{FEFF}") { return String(s.dropFirst()) }
        return s
    }

    private static func normalizeNewlines(_ s: String) -> String {
        guard s.contains("\r") else { return s }
        return s
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func decodeUTF16(_ data: Data, littleEndian: Bool) -> String? {
        guard !data.isEmpty else { return nil }
        var body = data
        if body.count % 2 != 0 {
            body = body.subdata(in: body.startIndex..<(body.startIndex + body.count - 1))
        }
        guard !body.isEmpty else { return nil }
        return String(data: body, encoding: littleEndian ? .utf16LittleEndian : .utf16BigEndian)
    }

    private static func badScore(_ s: String) -> Int {
        var bad = 0
        for u in s.unicodeScalars {
            let v = u.value
            if v == 0xFFFD {
                bad += 5
            } else if v < 0x20 {
                if v != 0x0A && v != 0x0D && v != 0x09 { bad += 5 }
            } else if v == 0x7F {
                bad += 1
            } else if v >= 0x80 && v <= 0x9F {
                bad += 2
            } else if v >= 0xE000 && v <= 0xF8FF {
                bad += 2
            }
        }
        return bad
    }
}

// MARK: - 2) 簡轉繁

enum ChineseConvert {

    private static let chunkSize = 20000

    static func toTraditional(_ s: String) -> String {
        guard !s.isEmpty else { return s }
        var result = ""
        result.reserveCapacity(s.count)
        var idx = s.startIndex
        while idx < s.endIndex {
            let end = s.index(idx, offsetBy: chunkSize, limitedBy: s.endIndex) ?? s.endIndex
            result += transformChunk(String(s[idx..<end]))
            idx = end
        }
        return result
    }

    private static func transformChunk(_ chunk: String) -> String {
        let mutable = NSMutableString(string: chunk)
        let ok = CFStringTransform(mutable as CFMutableString, nil, "Hans-Hant" as CFString, false)
        return ok ? (mutable as String) : chunk
    }

    /// 繁轉簡（搜尋關鍵字對照原文用，短字串）
    static func toSimplified(_ s: String) -> String {
        guard !s.isEmpty else { return s }
        let mutable = NSMutableString(string: s)
        let ok = CFStringTransform(mutable as CFMutableString, nil, "Hant-Hans" as CFString, false)
        return ok ? (mutable as String) : s
    }
}

// MARK: - 3) 章節切分

struct Chapter: Identifiable, Equatable {
    let index: Int
    let title: String
    let start: Int

    var id: Int { index }
}

enum ChapterSplitter {

    // 寬容識別、靠防誤判把關（v1.2.0）：
    // 嚴格規則：行首裝飾/括號 + 標題核心（第X章/卷一/上卷/Chapter One/楔子…），整行 <=60 字。
    // 純數字小節（1. / 2、/ 【3】/ 1話 / No.1）：全書 >=3 個且大致遞增才收。
    // 嚴格結果 <3 章時寬鬆補掃：行首 10 字內（前綴須以括號/分隔符結尾，如《書名》第一章）
    // 出現第X章/Chapter X 模式、整行 <=60、排除問句與引號開頭對話行，較多才採用。

    private static let num = "[0-9０-９]+|[零〇○一二三四五六七八九十百千萬万两兩壹貳贰參叁肆伍陸陆柒捌玖拾佰仟廿卅卌壱弐]+"
    private static let deco = "[\\s　★☆◆◇■□●○※§¶#\\*=\\-—·~～]*"
    // 注意：ICU regex 不支援 \u{XXXX} 語法（會讓 NSRegularExpression 初始化失敗變 nil，
    // 嚴格/寬鬆/數字 regex 全滅），必須用實字。v1.2.2 前分章失敗主因即此。
    private static let openBracket = "[【〔\\[《〈「『\\(（〖]"
    private static let closeBracket = "[】〕\\]》〉」』\\)）〗]"
    private static let engNum = "(?i:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty)"

    private static let roman = "(?i:X{0,3}(?:IX|IV|V?I{0,3})|L?X{0,3}(?:IX|IV|V?I{0,3}))"
    private static let keyword = "楔子|序章|序言|前言|引子|序幕|尾聲|尾声|後記|后记|終章|终章|終幕|终幕|終曲|终曲|尾章|尾篇"
        + "|最終章|最终章|最終回|最终回|最終話|最终话|完結篇|完结篇|大結局|大结局"
        + "|間章|间章|幕間|幕间|特別篇|特别篇|特典|附篇|補遺|补遗|附錄|附录"
        + "|前篇|後篇|后篇|前編|前编|後編|后编|上篇|下篇|上部|下部"
        + "|全書完|全书完|全文完|正文完|完結撒花|完结撒花"
        + "|作者有話要說|作者有话要说|上架感言|完本感言|請假條|请假条"
        + "|內容簡介|内容简介|簡介|简介"
        + "|プロローグ|エピローグ|まえがき|あとがき|前書き|後書き|閑話|外伝|後日談|最終話|最終章"
        + "|프롤로그|에필로그|외전|번외|막간|서장|종장"

    private static var core: String {
        "(?:第\\s*(?:" + num + ")(?:\\s*[.．\\-]\\s*[0-9０-９]+)?\\s*[章節节回卷部篇集話话幕折齣案季冊册]"
            + "|第\\s*(?:" + num + ")\\s*(?:單元|单元|樂章|乐章|篇章|章節|章节)"
            + "|章(?:" + num + ")(?=$|" + closeBracket + "|[\\s　：:、\\.—·])"
            + "|(?:上|中|下)卷|卷(?:" + num + ")"
            + "|(?:番外|外傳|外传)(?:篇|編|编)?(?:之?(?:" + num + "))?(?:之(?:" + num + "))?"
            + "(?=$|" + closeBracket + "|[\\s　：:、\\.—·（(])"
            + "|(?:その|其の)(?:" + num + ")(?=$|" + closeBracket + "|[\\s　：:、\\.—·])"
            + "|제\\s*[0-9０-９]+\\s*화|[0-9０-９]+\\s*화(?=$|" + closeBracket + "|[\\s　：:、\\.—·])"
            + "|(?i:chapter|part|episode|book|volume|vol\\.?|arc|ch\\.?)[\\s\\.．:：\\-—]*(?:[0-9０-９]+(?:\\s*[.．\\-]\\s*[0-9０-９]+)?|" + engNum + "|" + roman + ")(?=$|[\\s　：:、\\.—·\\-])"
            + "|(?i:prologue|epilogue|interlude|afterword|side story|omake|author'?s note|a/n)"
            + "(?=$|" + closeBracket + "|[\\s　：:、\\.—·\\-0-9])"
            + "|(?:" + keyword + ")(?=$|" + closeBracket + "|[\\s　：:、\\.—·]))"
    }

    // 站點欄位前綴（正文/VIP/付費/加更…）與序號前綴（001 第一章），後面必須接強核心
    private static let labelPrefix = "(?:(?:【|\\[|\\(|（)?(?:正文卷|正文|作品相關|作品相关|(?i:vip)(?:章節|章节|卷)?|付費章節|付费章节|免費章節|免费章节|加更|補更|补更)(?:】|\\]|\\)|）)?[\\s　：:_—·\\-]*)?"
    private static let seqPrefix = "(?:[0-9０-９]{1,6}[\\s　、\\.．]+(?=第))?"

    private static let strictRegex: NSRegularExpression? = {
        let pattern = "^" + deco + labelPrefix + seqPrefix + "(?:" + openBracket + "\\s*)?" + core
            + "(?:\\s*" + closeBracket + ")?(?:[\\s　：:、\\.\\-—·]*.*)?$"
        return try? NSRegularExpression(pattern: pattern)
    }()

    private static let numOnlyRegex: NSRegularExpression? = {
        let pattern = "^" + deco + "(?:" + openBracket + "\\s*)?(?:(?i:no)\\.?\\s*)?"
            + "([0-9０-９]{1,4})[\\s　]*(?:[話话])?[\\s　]*[\\.、．:]?[\\s　]*(?:" + closeBracket + ")?$"
        return try? NSRegularExpression(pattern: pattern)
    }()

    private static let numTitleRegex: NSRegularExpression? = {
        let pattern = "^" + deco + "(?:#|§)?\\s*([0-9０-９]{2,4})[\\s　\\.．_—\\-]+(\\S.*)$"
        return try? NSRegularExpression(pattern: pattern)
    }()

    private static let hierRegex: NSRegularExpression? = {
        let pattern = "^" + deco + "([0-9０-９]{1,3})[\\.\\-]([0-9０-９]{1,3})(?:[\\.\\-]([0-9０-９]{1,3}))?(?:[\\s　：:]+(\\S.*))?$"
        return try? NSRegularExpression(pattern: pattern)
    }()

    // 「（1）」「(1)」獨立行或同行接標題
    private static let parenNumRegex: NSRegularExpression? = {
        let pattern = "^" + deco + "[\\(（]\\s*([0-9０-９]{1,4})\\s*[\\)）]\\s*(\\S.*)?$"
        return try? NSRegularExpression(pattern: pattern)
    }()

    // 「1、標題」「1.標題」同行（1 位數也可；標題首字不可為數字，擋 1.5 小數）
    private static let numDotTitleRegex: NSRegularExpression? = {
        let pattern = "^" + deco + "([0-9０-９]{1,4})[\\s　]*[、.．][\\s　]*([^0-9０-９\\s　].*)$"
        return try? NSRegularExpression(pattern: pattern)
    }()

    // 「一、」「二、標題」中文數字頓號
    private static let cnNumRegex: NSRegularExpression? = {
        let pattern = "^" + deco + "([一二三四五六七八九十百]{1,6})[\\s　]*、[\\s　]*(\\S.*)?$"
        return try? NSRegularExpression(pattern: pattern)
    }()

    private static let looseRegex: NSRegularExpression? = {
        let pattern = "^(?:" + deco + "|.{1,10}?(?:" + closeBracket + "|[\\s　：:、\\-—·]))\\s*"
            + "(?:第(?:" + num + ")[章節节回卷部篇集話话幕折齣案季冊册]"
            + "|(?i:chapter|episode|book|volume)[\\s\\.．]*(?:[0-9０-９]+|" + engNum + "|" + roman + "))"
        return try? NSRegularExpression(pattern: pattern)
    }()

    private static let leadingDecoRegex = try? NSRegularExpression(pattern: "^[★☆◆◇■□●○※§¶#\\*=\\-—·~～\\s　]+")
    private static let trailingDecoRegex = try? NSRegularExpression(pattern: "[★☆◆◇■□●○※§¶#\\*=\\-—·~～\\s　]+$")
    private static let bracketPairRegex = try? NSRegularExpression(
        pattern: "^" + openBracket + "\\s*(.*?)\\s*" + closeBracket + "\\s*")
    private static let multiSpaceRegex = try? NSRegularExpression(pattern: "\\s+")

    static func split(_ text: String) -> [Chapter] {
        splitWithDiagnostic(text).chapters
    }

    static func splitWithDiagnostic(_ text: String) -> (chapters: [Chapter], diagnostic: String) {
        guard !text.isEmpty else {
            let diag = "[分章] 總行數=0 嚴格=0 寬鬆=0 數字候選=0 序列=[] 最終章數=1（空文字）"
            DiagLog.log(diag)
            return ([Chapter(index: 0, title: "全文", start: 0)], diag)
        }

        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var lines: [String] = []
        var offsets: [Int] = []
        lines.reserveCapacity(rawLines.count)
        offsets.reserveCapacity(rawLines.count)
        var offset = 0
        for line in rawLines {
            // 統一 strip 行尾 \r、行首尾空白（含全形空格）與零寬字元再判斷
            lines.append(line.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\u{200B}", with: "")
                .replacingOccurrences(of: "\u{FEFF}", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines))
            offsets.append(offset)
            offset += line.count + 1
        }

        // 序號小節兩階段（純數字 1. / 1、/ （1）/ 一、/ 序號+標題 0001 重生 / 層級 1-1 初遇）：
        // 全書 >=3 個、大致遞增、且候選間隔夠大（擋正文條列）才啟用
        var numeric: [(line: Int, value: Int, title: String?)] = []
        // 兜底候選：允許「1、正文長句。」同行（行長放寬、結尾標點不拒），僅在章節 <3 時用
        var fallbackNumeric: [(line: Int, value: Int, title: String?)] = []
        for (i, t) in lines.enumerated() where !t.isEmpty && t.count <= 300 {
            guard let first = t.first, "0123456789０１２３４５６７８９【〔[《〈「『(（〖#§一二三四五六七八九十".contains(first) else { continue }
            if t.count <= 40 {
                if t.count <= 12, let v = numericValue(t) {
                    numeric.append((i, v, nil)); fallbackNumeric.append((i, v, nil)); continue
                } else if let v = parenNumValue(t) {
                    let item = (line: i, value: v, title: hasTitleSuffix(t) ? t : nil)
                    numeric.append(item); fallbackNumeric.append(item); continue
                } else if let v = cnNumValue(t) {
                    let item = (line: i, value: v, title: hasTitleSuffix(t) ? t : nil)
                    numeric.append(item); fallbackNumeric.append(item); continue
                } else if let v = hierValue(t) {
                    numeric.append((i, v, t)); fallbackNumeric.append((i, v, t)); continue
                } else if let v = numTitleValue(t) {
                    numeric.append((i, v, t)); fallbackNumeric.append((i, v, t)); continue
                } else if let v = numDotTitleValue(t) {
                    numeric.append((i, v, t)); fallbackNumeric.append((i, v, t)); continue
                }
            }
            // 長行/句號結尾的「1、……」只進兜底候選，標題顯示「第 N 節」
            if let v = numDotTitleValue(t, allowEndingPunctuation: true) {
                fallbackNumeric.append((i, v, nil))
            } else if let v = cnNumValue(t, allowEndingPunctuation: true) {
                fallbackNumeric.append((i, v, nil))
            }
        }

        func sequenceOK(_ items: [(line: Int, value: Int, title: String?)],
                        minGap: Int, ratio: Double) -> Bool {
            guard items.count >= 2 else { return false }
            var increasing = 0
            var bigGaps = 0
            for k in 1..<items.count {
                if items[k].value > items[k - 1].value { increasing += 1 }
                if items[k].line - items[k - 1].line >= minGap { bigGaps += 1 }
            }
            let need = max(1.0, Double(items.count - 1) * ratio)
            return Double(increasing) >= need && Double(bigGaps) >= need
        }

        var numericTitles: [Int: String] = [:]
        if numeric.count >= 3 && sequenceOK(numeric, minGap: 4, ratio: 0.6) {
            for item in numeric {
                numericTitles[item.line] = item.title.map(cleanTitle) ?? "第 \(item.value) 節"
            }
        }

        // 單趟掃描同時算嚴格/寬鬆，避免整本書 regex 跑兩遍
        var strictFound: [(title: String, start: Int)] = []
        var looseFound: [(title: String, start: Int)] = []
        for (i, t) in lines.enumerated() {
            if isStrictTitle(t) {
                let item = (title: cleanTitle(t), start: offsets[i])
                strictFound.append(item)
                looseFound.append(item)
            } else if let title = numericTitles[i] {
                let item = (title: title, start: offsets[i])
                strictFound.append(item)
                looseFound.append(item)
            } else if isLooseTitle(t) {
                looseFound.append((cleanTitle(t), offsets[i]))
            }
        }

        var found = strictFound
        if found.count < 3 && looseFound.count > found.count {
            found = looseFound
        }

        // 兜底：嚴格+寬鬆章節 <3 時（舊版只在 0 章時，書有簡介/序章就會擋掉小節），
        // 數字小節放寬：先抽單調遞增子序列（擋章內條列重複/倒退混入），
        // >=2 且間隔>=2 行比例過半，或只有 1 個且全書零章節，都收並與既有章節合併。
        var usedFallback = false
        if found.count < 3 && !fallbackNumeric.isEmpty {
            var cleaned: [(line: Int, value: Int, title: String?)] = []
            for item in fallbackNumeric {
                if let last = cleaned.last, item.value <= last.value { continue }
                cleaned.append(item)
            }
            let accept = (cleaned.count >= 2 && sequenceOK(cleaned, minGap: 2, ratio: 0.5))
                || (cleaned.count == 1 && found.isEmpty)
            if accept {
                let existingStarts = Set(found.map { $0.start })
                var merged = found
                for item in cleaned where !existingStarts.contains(offsets[item.line]) {
                    let title = item.title.flatMap { $0.count <= 30 ? cleanTitle($0) : nil }
                        ?? "第 \(item.value) 節"
                    merged.append((title: title, start: offsets[item.line]))
                }
                merged.sort { $0.start < $1.start }
                if merged.count > found.count {
                    found = merged
                    usedFallback = true
                }
            }
        }

        let seq = fallbackNumeric.prefix(20).map { String($0.value) }.joined(separator: ",")
        let regexStatus = "嚴格regex=\(strictRegex == nil ? "nil!" : "ok") 寬鬆regex=\(looseRegex == nil ? "nil!" : "ok")"
        func makeDiag(finalCount: Int) -> String {
            "[分章] 總行數=\(lines.count) 嚴格=\(strictFound.count) 寬鬆=\(looseFound.count) "
                + "數字候選=\(fallbackNumeric.count) 序列=[\(seq)] 兜底=\(usedFallback ? "是" : "否") "
                + "\(regexStatus) 最終章數=\(finalCount)"
        }

        guard !found.isEmpty else {
            let diag = makeDiag(finalCount: 1)
            DiagLog.log(diag)
            return ([Chapter(index: 0, title: "全文", start: 0)], diag)
        }

        var chapters: [Chapter] = []
        if found[0].start > 0 {
            let prefix = text.prefix(found[0].start)
            if prefix.contains(where: { !$0.isWhitespace }) {
                chapters.append(Chapter(index: 0, title: "開始", start: 0))
            }
        }
        for item in found {
            chapters.append(Chapter(index: chapters.count, title: item.title, start: item.start))
        }
        let diag = makeDiag(finalCount: chapters.count)
        DiagLog.log(diag)
        return (chapters, diag)
    }

    private static func fullMatch(_ re: NSRegularExpression?, _ s: String) -> Bool {
        guard let re = re else { return false }
        let range = NSRange(s.startIndex..<s.endIndex, in: s)
        guard let m = re.firstMatch(in: s, options: [], range: range) else { return false }
        return m.range == range
    }

    private static func isStrictTitle(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 60 else { return false }
        // 首字快速門檻：標題必以裝飾/括號/核心首字/英文字母開頭，對話與正文行直接跳過 regex
        guard let first = s.first,
              "★☆◆◇■□●○※§¶#*=—·~～-【〔[《〈「『(（〖第章卷上中下番外楔序前引尾後后終终間间幕特附補补全作請请內内简簡正付免加0123456789０１２３４５６７８９".contains(first)
                || (first.isASCII && first.isLetter) else { return false }
        guard fullMatch(strictRegex, s) else { return false }
        // 英文核心開頭且像完整句子（Book 1 is on the table.）不算標題
        let lower = s.lowercased()
        let engHeads = ["chapter", "book", "volume", "vol", "arc", "part", "episode",
                        "prologue", "epilogue", "interlude"]
        if engHeads.contains(where: { lower.hasPrefix($0) }),
           s.hasSuffix("."), s.split(separator: " ").count >= 4 {
            return false
        }
        return true
    }

    private static func digitsValue(_ s: String) -> Int? {
        let digits = s.map { ch -> Character in
            if let v = ch.unicodeScalars.first?.value, (0xFF10...0xFF19).contains(v) {
                return Character(UnicodeScalar(v - 0xFF10 + 0x30)!)
            }
            return ch
        }
        return Int(String(digits))
    }

    private static func groupValue(_ re: NSRegularExpression?, _ s: String, _ group: Int) -> Int? {
        guard let re = re else { return nil }
        let range = NSRange(s.startIndex..<s.endIndex, in: s)
        guard let m = re.firstMatch(in: s, options: [], range: range),
              m.range == range, m.numberOfRanges > group,
              let r = Range(m.range(at: group), in: s) else { return nil }
        return digitsValue(String(s[r]))
    }

    private static func numTitleValue(_ s: String) -> Int? {
        if let last = s.last, "。！？!?".contains(last) { return nil }
        return groupValue(numTitleRegex, s, 1)
    }

    private static func hierValue(_ s: String) -> Int? {
        guard let major = groupValue(hierRegex, s, 1),
              let minor = groupValue(hierRegex, s, 2) else { return nil }
        let patch = groupValue(hierRegex, s, 3) ?? 0
        return major * 1_000_000 + minor * 1_000 + patch
    }

    private static func isLooseTitle(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 60 else { return false }
        guard s.contains("第") || s.range(of: "chapter|episode|book|volume",
              options: [.regularExpression, .caseInsensitive]) != nil else { return false }
        if let first = s.first, "“「『\"'".contains(first) { return false }
        // 標題可「？！…」結尾（如第一章 许然？）；正文誤判靠核心+行長+對話首字擋，不靠標點
        guard let re = looseRegex else { return false }
        let range = NSRange(s.startIndex..<s.endIndex, in: s)
        return re.firstMatch(in: s, options: [], range: range) != nil
    }

    private static func numericValue(_ s: String) -> Int? {
        guard let re = numOnlyRegex else { return nil }
        let range = NSRange(s.startIndex..<s.endIndex, in: s)
        guard let m = re.firstMatch(in: s, options: [], range: range),
              m.range == range, m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: s) else { return nil }
        let digits = String(s[r]).map { ch -> Character in
            if let v = ch.unicodeScalars.first?.value, (0xFF10...0xFF19).contains(v) {
                return Character(UnicodeScalar(v - 0xFF10 + 0x30)!)
            }
            return ch
        }
        return Int(String(digits))
    }

    private static func parenNumValue(_ s: String) -> Int? {
        if let last = s.last, "。！？!?".contains(last) { return nil }
        return groupValue(parenNumRegex, s, 1)
    }

    private static func numDotTitleValue(_ s: String, allowEndingPunctuation: Bool = false) -> Int? {
        if !allowEndingPunctuation, let last = s.last, "。！？!?".contains(last) { return nil }
        return groupValue(numDotTitleRegex, s, 1)
    }

    private static func cnNumValue(_ s: String, allowEndingPunctuation: Bool = false) -> Int? {
        if !allowEndingPunctuation, let last = s.last, "。！？!?".contains(last) { return nil }
        guard let re = cnNumRegex else { return nil }
        let range = NSRange(s.startIndex..<s.endIndex, in: s)
        guard let m = re.firstMatch(in: s, options: [], range: range),
              m.range == range, m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: s) else { return nil }
        return chineseNumberValue(String(s[r]))
    }

    /// 一到九百九十九的中文數字（小節編號用）
    private static func chineseNumberValue(_ s: String) -> Int? {
        let digits: [Character: Int] = ["一": 1, "二": 2, "三": 3, "四": 4, "五": 5,
                                        "六": 6, "七": 7, "八": 8, "九": 9]
        var total = 0
        var current = 0
        var seen = false
        for ch in s {
            if let d = digits[ch] {
                current = d
                seen = true
            } else if ch == "十" {
                total += (current == 0 ? 1 : current) * 10
                current = 0
                seen = true
            } else if ch == "百" {
                total += (current == 0 ? 1 : current) * 100
                current = 0
                seen = true
            } else {
                return nil
            }
        }
        let value = total + current
        return (seen && value > 0) ? value : nil
    }

    /// 候選行在編號後是否還接標題文字（決定目錄顯示原行或「第 N 節」）
    private static func hasTitleSuffix(_ s: String) -> Bool {
        if let idx = s.firstIndex(of: "、") {
            return !s[s.index(after: idx)...].trimmingCharacters(in: .whitespaces).isEmpty
        }
        if let idx = s.lastIndex(where: { $0 == "）" || $0 == ")" }) {
            return !s[s.index(after: idx)...].trimmingCharacters(in: .whitespaces).isEmpty
        }
        return false
    }

    /// 目錄標題清理：去裝飾符號與外層括號（【第1章】→ 第1章），保留後面標題。
    private static func cleanTitle(_ s: String) -> String {
        var result = s.trimmingCharacters(in: .whitespacesAndNewlines)
        result = replace(leadingDecoRegex, in: result, with: "")
        result = replace(trailingDecoRegex, in: result, with: "")
        result = replace(bracketPairRegex, in: result, with: "$1 ")
        result = replace(multiSpaceRegex, in: result, with: " ")
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replace(_ re: NSRegularExpression?, in s: String, with template: String) -> String {
        guard let re = re else { return s }
        let range = NSRange(s.startIndex..<s.endIndex, in: s)
        return re.stringByReplacingMatches(in: s, options: [], range: range, withTemplate: template)
    }
}

// MARK: - 4) EPUB 解析

enum EPUBError: Error, LocalizedError {
    case notZip
    case missingContainer
    case missingOPF
    case emptyContent
    case unsupportedCompression(Int)

    var errorDescription: String? {
        switch self {
        case .notZip:
            return "檔案不是有效的 ZIP 壓縮檔，無法解析。"
        case .missingContainer:
            return "找不到或無法解析 META-INF/container.xml。"
        case .missingOPF:
            return "找不到或無法解析 OPF 內容清單檔。"
        case .emptyContent:
            return "電子書內容為空，沒有可顯示的文字。"
        case .unsupportedCompression(let method):
            return "不支援的壓縮方式（method = \(method)）。"
        }
    }
}

enum EPUBParser {

    private static let maxUncompressedSize = 200 * 1024 * 1024

    private struct ZipEntry {
        let name: String
        let method: Int
        let compressedSize: Int
        let uncompressedSize: Int
        let localOffset: Int
    }

    private struct ManifestItem {
        let id: String
        let href: String
        let mediaType: String
    }

    static func extractText(_ data: Data) throws -> String {
        let entries = try centralDirectory(data)
        guard !entries.isEmpty else { throw EPUBError.notZip }

        guard let containerEntry = lookup(entries, "META-INF/container.xml") else {
            throw EPUBError.missingContainer
        }
        let containerData = try payload(of: containerEntry, in: data)
        guard let containerXML = decodeXML(containerData) else { throw EPUBError.missingContainer }
        guard let rootPathRaw = rootfilePath(in: containerXML) else { throw EPUBError.missingContainer }

        let opfPath = resolvePath(rootPathRaw, baseDir: "")
        guard let opfEntry = lookup(entries, opfPath) else { throw EPUBError.missingOPF }
        let opfData = try payload(of: opfEntry, in: data)
        guard let opfXML = decodeXML(opfData) else { throw EPUBError.missingOPF }

        let parsed = parseOPF(opfXML)
        guard !parsed.manifest.isEmpty else { throw EPUBError.missingOPF }

        let baseDir = directoryPath(of: opfPath)
        var spineIDs = parsed.spine
        if spineIDs.isEmpty { spineIDs = parsed.manifest.keys.sorted() }

        var parts: [String] = []
        for idref in spineIDs {
            guard let item = parsed.manifest[idref] else { continue }
            let path = resolvePath(item.href, baseDir: baseDir)
            guard let entry = lookup(entries, path) else { continue }
            let raw = try payload(of: entry, in: data)
            guard let html = decodeXML(raw) else { continue }
            let text = cleanText(htmlToText(html))
            if !text.isEmpty { parts.append(text) }
        }

        var result = parts.joined(separator: "\n\n")
        result = result
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { throw EPUBError.emptyContent }
        return result
    }

    // MARK: ZIP 中央目錄

    private static func endOfCentralDirectory(_ data: Data) -> Int? {
        guard data.count >= 22 else { return nil }
        let lowest = max(0, data.count - (22 + 65535))
        var i = data.count - 22
        while i >= lowest {
            if u32(data, i) == 0x06054b50 { return i }
            i -= 1
        }
        return nil
    }

    private static func centralDirectory(_ data: Data) throws -> [String: ZipEntry] {
        guard let eocd = endOfCentralDirectory(data) else { throw EPUBError.notZip }
        guard let total = u16(data, eocd + 10),
              let cdSize = u32(data, eocd + 12),
              let cdOffset = u32(data, eocd + 16) else { throw EPUBError.notZip }

        let end = min(Int(cdOffset) + Int(cdSize), data.count)
        var p = Int(cdOffset)
        var result: [String: ZipEntry] = [:]
        var count = 0
        let totalCount = Int(total)

        while p + 46 <= end && count < totalCount {
            guard u32(data, p) == 0x02014b50 else { break }
            guard let method = u16(data, p + 10),
                  let compSize = u32(data, p + 20),
                  let uncompSize = u32(data, p + 24),
                  let nameLen = u16(data, p + 28),
                  let extraLen = u16(data, p + 30),
                  let commentLen = u16(data, p + 32),
                  let localOffset = u32(data, p + 42) else { break }

            let nameStart = p + 46
            let nameEnd = nameStart + Int(nameLen)
            guard nameEnd <= data.count else { break }

            let nameData = data.subdata(in: (data.startIndex + nameStart)..<(data.startIndex + nameEnd))
            let name = String(data: nameData, encoding: .utf8)
                ?? String(data: nameData, encoding: .isoLatin1)
                ?? ""

            if !name.isEmpty {
                result[name] = ZipEntry(name: name,
                                        method: Int(method),
                                        compressedSize: Int(compSize),
                                        uncompressedSize: Int(uncompSize),
                                        localOffset: Int(localOffset))
            }
            p = nameEnd + Int(extraLen) + Int(commentLen)
            count += 1
        }
        return result
    }

    private static func payload(of entry: ZipEntry, in data: Data) throws -> Data {
        let lh = entry.localOffset
        guard lh >= 0, let sig = u32(data, lh), sig == 0x04034b50,
              let nameLen = u16(data, lh + 26),
              let extraLen = u16(data, lh + 28) else { throw EPUBError.notZip }

        let start = lh + 30 + Int(nameLen) + Int(extraLen)
        let size = entry.compressedSize
        guard start >= 0, size >= 0, start + size <= data.count else { throw EPUBError.notZip }

        let raw = data.subdata(in: (data.startIndex + start)..<(data.startIndex + start + size))
        switch entry.method {
        case 0:
            return raw
        case 8:
            return inflate(raw, expectedSize: entry.uncompressedSize)
        default:
            throw EPUBError.unsupportedCompression(entry.method)
        }
    }

    private static func inflate(_ src: Data, expectedSize: Int) -> Data {
        let srcBytes = [UInt8](src)
        guard !srcBytes.isEmpty else { return Data() }

        var capacity = expectedSize
        if capacity <= 0 { capacity = max(64 * 1024, srcBytes.count * 4) }
        capacity = min(max(capacity, 1024), maxUncompressedSize)

        while true {
            var dst = [UInt8](repeating: 0, count: capacity)
            let written = dst.withUnsafeMutableBufferPointer { dstBuf -> Int in
                srcBytes.withUnsafeBufferPointer { srcBuf -> Int in
                    guard let d = dstBuf.baseAddress, let s = srcBuf.baseAddress else { return 0 }
                    return compression_decode_buffer(d, capacity, s, srcBytes.count, nil, COMPRESSION_ZLIB)
                }
            }
            if written <= 0 { return Data() }
            if written < capacity { return Data(dst[0..<written]) }
            if capacity >= maxUncompressedSize { return Data(dst[0..<written]) }
            capacity = min(maxUncompressedSize, capacity * 2)
        }
    }

    // MARK: 位元組讀取（bounds check）

    private static func u16(_ d: Data, _ offset: Int) -> UInt16? {
        guard offset >= 0, d.count >= 2 else { return nil }
        let i = d.startIndex + offset
        guard i >= d.startIndex, i + 1 < d.endIndex else { return nil }
        return UInt16(d[i]) | (UInt16(d[i + 1]) << 8)
    }

    private static func u32(_ d: Data, _ offset: Int) -> UInt32? {
        guard offset >= 0, d.count >= 4 else { return nil }
        let i = d.startIndex + offset
        guard i >= d.startIndex, i + 3 < d.endIndex else { return nil }
        var v: UInt32 = 0
        for k in 0..<4 { v |= UInt32(d[i + k]) << (8 * UInt32(k)) }
        return v
    }

    // MARK: 路徑與查找

    private static func lookup(_ entries: [String: ZipEntry], _ name: String) -> ZipEntry? {
        if let e = entries[name] { return e }
        let decoded = name.removingPercentEncoding ?? name
        if let e = entries[decoded] { return e }

        let target = decoded.lowercased()
        for (key, value) in entries {
            let k = (key.removingPercentEncoding ?? key).lowercased()
            if k == target { return value }
        }
        let trimmed = target.hasPrefix("/") ? String(target.dropFirst()) : target
        for (key, value) in entries {
            let k = (key.removingPercentEncoding ?? key).lowercased()
            if k == trimmed || k.hasSuffix("/" + trimmed) { return value }
        }
        return nil
    }

    private static func resolvePath(_ href: String, baseDir: String) -> String {
        var h = href
        if let hash = h.firstIndex(of: "#") { h = String(h[h.startIndex..<hash]) }
        if let q = h.firstIndex(of: "?") { h = String(h[h.startIndex..<q]) }
        if let d = h.removingPercentEncoding { h = d }
        if h.hasPrefix("/") { h.removeFirst() }

        var comps: [String] = baseDir.isEmpty ? [] : baseDir.split(separator: "/").map(String.init)
        for seg in h.split(separator: "/", omittingEmptySubsequences: false) {
            let s = String(seg)
            if s.isEmpty || s == "." { continue }
            if s == ".." {
                if !comps.isEmpty { comps.removeLast() }
            } else {
                comps.append(s)
            }
        }
        return comps.joined(separator: "/")
    }

    private static func directoryPath(of path: String) -> String {
        guard let i = path.lastIndex(of: "/") else { return "" }
        return String(path[path.startIndex..<i])
    }

    // MARK: container.xml / OPF

    private static func decodeXML(_ d: Data) -> String? {
        if let s = String(data: d, encoding: .utf8) { return s }
        if let s = String(data: d, encoding: .isoLatin1) { return s }
        if let s = String(data: d, encoding: .windowsCP1252) { return s }
        if let s = TextDecode.decode(d)?.text { return s }
        return nil
    }

    private static func rootfilePath(in xml: String) -> String? {
        let pattern = "<rootfile\\b[^>]*full-path\\s*=\\s*(\"[^\"]*\"|'[^']*')"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = xml as NSString
        let full = NSRange(location: 0, length: ns.length)
        guard let m = re.firstMatch(in: xml, options: [], range: full), m.numberOfRanges >= 2 else { return nil }
        var v = ns.substring(with: m.range(at: 1))
        if v.count >= 2 { v = String(v.dropFirst().dropLast()) }
        return v.isEmpty ? nil : v
    }

    private static func attribute(_ tag: String, _ name: String) -> String? {
        let pattern = "\\b" + NSRegularExpression.escapedPattern(for: name) + "\\s*=\\s*(\"[^\"]*\"|'[^']*')"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = tag as NSString
        let full = NSRange(location: 0, length: ns.length)
        guard let m = re.firstMatch(in: tag, options: [], range: full), m.numberOfRanges >= 2 else { return nil }
        var v = ns.substring(with: m.range(at: 1))
        if v.count >= 2 { v = String(v.dropFirst().dropLast()) }
        return v
    }

    private static func parseOPF(_ xml: String) -> (manifest: [String: ManifestItem], spine: [String]) {
        var manifest: [String: ManifestItem] = [:]
        var spine: [String] = []
        let ns = xml as NSString
        let full = NSRange(location: 0, length: ns.length)

        if let re = try? NSRegularExpression(pattern: "<item\\b[^>]*>", options: [.caseInsensitive]) {
            for m in re.matches(in: xml, options: [], range: full) {
                let tag = ns.substring(with: m.range)
                guard let id = attribute(tag, "id"), let href = attribute(tag, "href") else { continue }
                let mediaType = attribute(tag, "media-type") ?? ""
                manifest[id] = ManifestItem(id: id, href: href, mediaType: mediaType)
            }
        }
        if let re = try? NSRegularExpression(pattern: "<itemref\\b[^>]*>", options: [.caseInsensitive]) {
            for m in re.matches(in: xml, options: [], range: full) {
                let tag = ns.substring(with: m.range)
                guard let idref = attribute(tag, "idref") else { continue }
                spine.append(idref)
            }
        }
        return (manifest, spine)
    }

    // MARK: HTML 轉純文字

    private static func htmlToText(_ html: String) -> String {
        var s = html
        s = s.replacingOccurrences(of: "(?s)<!--.*?-->", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?is)<script\\b[^>]*>.*?</script\\s*>", with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?is)<style\\b[^>]*>.*?</style\\s*>", with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?is)<head\\b[^>]*>.*?</head\\s*>", with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(
            of: "(?i)</?(?:p|div|br|h[1-6]|li|tr|td|th|table|thead|tbody|ul|ol|dl|dt|dd|section|article|header|footer|blockquote|pre|hr|figure|figcaption|aside|nav|main)\\b[^>]*>",
            with: "\n",
            options: .regularExpression)
        s = s.replacingOccurrences(of: "(?s)<[^>]*>", with: "", options: .regularExpression)
        s = decodeEntities(s)
        return s
    }

    private static let entityRegex: NSRegularExpression? =
        try? NSRegularExpression(pattern: "&(#[0-9]{1,7}|#[xX][0-9a-fA-F]{1,6}|[a-zA-Z][a-zA-Z0-9]{1,31});")

    private static func decodeEntities(_ s: String) -> String {
        guard s.contains("&"), let re = entityRegex else { return s }
        let ns = s as NSString
        let full = NSRange(location: 0, length: ns.length)
        let matches = re.matches(in: s, options: [], range: full)
        guard !matches.isEmpty else { return s }

        var out = ""
        var last = s.startIndex
        for m in matches {
            guard m.numberOfRanges >= 2,
                  let whole = Range(m.range, in: s),
                  let inner = Range(m.range(at: 1), in: s) else { continue }
            out += String(s[last..<whole.lowerBound])
            let name = String(s[inner])
            if let value = entityValue(name) {
                out += value
            } else {
                out += String(s[whole])
            }
            last = whole.upperBound
        }
        out += String(s[last...])
        return out
    }

    private static func entityValue(_ name: String) -> String? {
        if name.hasPrefix("#") {
            let body = String(name.dropFirst())
            var value: UInt32? = nil
            if body.hasPrefix("x") || body.hasPrefix("X") {
                value = UInt32(body.dropFirst(), radix: 16)
            } else {
                value = UInt32(body, radix: 10)
            }
            guard let v = value, v != 0, !(v >= 0xD800 && v <= 0xDFFF), let scalar = UnicodeScalar(v) else { return nil }
            return String(Character(scalar))
        }
        switch name.lowercased() {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "nbsp": return "\u{00A0}"
        case "mdash": return "—"
        case "ndash": return "–"
        case "hellip": return "…"
        case "ldquo": return "“"
        case "rdquo": return "”"
        case "lsquo": return "‘"
        case "rsquo": return "’"
        case "middot": return "·"
        case "bull": return "•"
        case "copy": return "©"
        case "reg": return "®"
        case "trade": return "™"
        case "times": return "×"
        case "divide": return "÷"
        case "deg": return "°"
        case "laquo": return "«"
        case "raquo": return "»"
        case "sect": return "§"
        case "para": return "¶"
        case "dagger": return "†"
        case "euro": return "€"
        case "pound": return "£"
        case "yen": return "¥"
        case "cent": return "¢"
        case "ensp": return " "
        case "emsp": return " "
        case "thinsp": return " "
        case "shy": return ""
        default: return nil
        }
    }

    private static func cleanText(_ s: String) -> String {
        var lines: [String] = []
        for raw in s.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(raw)
            line = line.replacingOccurrences(of: "\u{00A0}", with: " ")
            line = line.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                if lines.last?.isEmpty == true { continue }
                lines.append("")
            } else {
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
