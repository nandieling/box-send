import Foundation

/// HTML -> NexusPHP BBCode 简介转换（中文站家族）。
/// 覆盖源站简介常见结构：引用框（fieldset/legend + color/size）、图片、链接、MediaInfo。
enum BBCode {

    /// 转换入口。base = 源站 URL（相对链接绝对化）。
    static func fromHTML(_ html: String, base: URL? = nil) -> String {
        var s = html
        // 源页 HTML 常含 CRLF/CR 换行；\r 会打断 \n 连续段使上限正则失效，先统一为 \n
        s = s.replacingOccurrences(of: "\r\n", with: "\n", options: [])
        s = s.replacingOccurrences(of: "\r", with: "\n", options: [])
        // 去脚本/样式块与注释
        s = HTMLUtil.replaceMatches(s, "<(script|style)[^>]*>.*?</\\1>",
                                    options: [.caseInsensitive, .dotMatchesLineSeparators]) { _ in "" }
        s = HTMLUtil.replaceMatches(s, "<!--.*?-->",
                                    options: [.dotMatchesLineSeparators]) { _ in "" }

        let tagRe = try! NSRegularExpression(pattern: "<[^>]+>", options: [.caseInsensitive])
        let nsRange = NSRange(s.startIndex..., in: s)
        let matches = tagRe.matches(in: s, options: [], range: nsRange)

        struct Frame { let kind: String; let value: String }
        var stack: [Frame] = []
        var quoteDepth = 0
        var preDepth = 0
        // 源页排版换行的清理：标签边界已产生换行时，文本段首尾含 \n 的空白串会叠加出空行（浏览器里只是空格）
        let leadWS = try! NSRegularExpression(pattern: "^[ \t\u{3000}\u{00A0}]*\\n+[ \t]*")
        let tailWS = try! NSRegularExpression(pattern: "[ \\t\u{3000}\u{00A0}\\n]*\\n[ \\t\u{3000}\u{00A0}]*$")
        func emitText(_ raw: String) -> String {
            guard preDepth == 0 else { return raw }   // <pre> 内的换行有意义，原样保留
            var seg = raw
            if let m = leadWS.firstMatch(in: seg, options: [], range: NSRange(seg.startIndex..., in: seg)) {
                seg = String(seg[Range(m.range, in: seg)!.upperBound...])
            }
            if let m = tailWS.firstMatch(in: seg, options: [], range: NSRange(seg.startIndex..., in: seg)) {
                seg = String(seg[..<Range(m.range, in: seg)!.lowerBound])
            }
            return seg
        }
        var skip: (tag: String, depth: Int)? = nil
        var out = ""

        func absURL(_ ref: String) -> String {
            // 属性值里的实体要先解：源站 href/src 常写成 …id=38744&amp;hit=1，
            // 原样带进 [url]/[img] 会被目标站再转义一次，正文里就成了 &amp;hit=1
            let t = HTMLUtil.decodeEntities(ref.trimmingCharacters(in: .whitespacesAndNewlines))
            if t.lowercased().hasPrefix("http://") || t.lowercased().hasPrefix("https://") { return t }
            if t.hasPrefix("//") { return "https:" + t }
            if let base { return HTMLUtil.resolveURL(t, against: base) }
            return t
        }
        func attr(_ tag: String, _ name: String) -> String? {
            if let m = try? NSRegularExpression(pattern: "\(name)\\s*=\\s*[\"']([^\"']*)[\"']", options: .caseInsensitive) {
                let r = NSRange(tag.startIndex..., in: tag)
                if let hit = m.firstMatch(in: tag, options: [], range: r) {
                    return String(tag[Range(hit.range(at: 1), in: tag)!])
                }
            }
            return nil
        }
        func push(_ kind: String, _ value: String, _ code: String) {
            out += code
            stack.append(Frame(kind: kind, value: value))
        }
        func pop(_ kind: String, _ code: String) {
            // 找到最近的同类帧并关闭（容忍乱序嵌套）
            guard let idx = stack.lastIndex(where: { $0.kind == kind }) else { return }
            for _ in (idx + 1)..<stack.count {
                out += closeCode(stack[stack.count - 1].kind)
                stack.removeLast()
            }
            out += code
            stack.removeLast()
        }
        func closeCode(_ kind: String) -> String {
            switch kind {
            case "url": return "[/url]"
            case "color": return "[/color]"
            case "size": return "[/size]"
            default: return ""
            }
        }

        var cursor = s.startIndex
        for m in matches {
            guard let range = Range(m.range, in: s) else { continue }
            // 文本段（skip 模式下不输出）
            if cursor < range.lowerBound, skip == nil {
                out += emitText(HTMLUtil.decodeEntities(String(s[cursor..<range.lowerBound])))
            }
            cursor = range.upperBound
            let raw = String(s[range])
            var inner = String(raw.dropFirst().dropLast())
            let closing = inner.hasPrefix("/")
            if closing { inner = String(inner.dropFirst()) }
            inner = inner.trimmingCharacters(in: .whitespaces)
            // 标签名 = 首个 token
            let tagName = String(inner.prefix(while: { !$0.isWhitespace })).lowercased()
            // 去掉尾部斜杠（<br/>）
            var body = inner
            if body.hasSuffix("/") { body = String(body.dropLast()) }

            // skip 模式（script/style/legend）
            if let sk = skip {
                if tagName == sk.tag {
                    if !closing { skip = (sk.tag, sk.depth + 1) }
                    else {
                        skip = (sk.tag, sk.depth - 1)
                        if skip?.depth == 0 { skip = nil }
                    }
                }
                continue
            }

            if tagName == "script" || tagName == "style" {
                skip = (tagName, 1)
                continue
            }
            switch tagName {
            case "br":
                out += "\n"
            case "img":
                if let src = attr(body, "src") {
                    out += "[img]\(absURL(src))[/img]"
                }
            case "a":
                if !closing, let href = attr(body, "href") {
                    push("url", href, "[url=\(absURL(href))]")
                } else if closing {
                    pop("url", "[/url]")
                }
            case "fieldset":
                if !closing {
                    out += "[quote]\n"
                    quoteDepth += 1
                } else {
                    out += "\n[/quote]"
                    quoteDepth = max(0, quoteDepth - 1)
                }
            case "legend":
                if !closing { skip = ("legend", 1) }
            case "span":
                if !closing, let style = attr(body, "style"),
                   let cm = try? NSRegularExpression(pattern: "color\\s*:\\s*([A-Za-z]+)", options: .caseInsensitive) {
                    let r = NSRange(style.startIndex..., in: style)
                    if let hit = cm.firstMatch(in: style, options: [], range: r) {
                        let css = style[Range(hit.range(at: 1), in: style)!].lowercased()
                        let mapped: [String: String] = [
                            "darkred": "darkred", "red": "red", "blue": "blue", "darkblue": "darkblue",
                            "green": "green", "darkgreen": "darkgreen", "orange": "orange", "purple": "purple",
                            "pink": "pink", "gray": "gray", "grey": "gray", "brown": "brown", "cyan": "cyan",
                            "navy": "navy", "maroon": "maroon", "olive": "olive", "teal": "teal",
                        ]
                        if let c = mapped[css] { push("color", c, "[color=\(c)]") }
                    }
                } else if closing {
                    pop("color", "[/color]")
                }
            case "font":
                if !closing {
                    var emitted = false
                    if let sz = attr(body, "size"), let n = Int(sz), (1...7).contains(n) {
                        push("size", sz, "[size=\(n)]")
                        emitted = true
                    } else if let color = attr(body, "color"), !color.isEmpty {
                        let c = color.lowercased()
                        push("color", c, "[color=\(c)]")
                        emitted = true
                    }
                    if !emitted { /* 无 bcode 属性，忽略 */ }
                } else {
                    if stack.last?.kind == "size" { pop("size", "[/size]") }
                    else if stack.last?.kind == "color" { pop("color", "[/color]") }
                }
            case "div", "p", "table", "tbody", "tr", "ul", "ol", "li", "hr", "pre", "blockquote":
                if !closing {
                    if tagName == "pre" { preDepth += 1 }
                    out += "\n"
                } else if tagName != "pre" {
                    out += "\n"
                } else {
                    preDepth = max(0, preDepth - 1)
                }
            default:
                break // b/i/em/u/sup/td/th/center/summary/details 等：仅去标签
            }
        }
        if cursor < s.endIndex, skip == nil {
            out += emitText(HTMLUtil.decodeEntities(String(s[cursor...])))
        }
        // 收尾未关闭的帧
        while let f = stack.popLast() { out += closeCode(f.kind) }

        // 规范化空白
        out = out.replacingOccurrences(of: " {2,}", with: " ", options: .regularExpression)
        out = out.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
        // 开标签连续：[quote] 后紧跟其他开标签时内联合并（[quote][color=darkred][size=4]）；
        // 跟正文时保留单换行（[quote]\n正文）
        out = out.replacingOccurrences(of: "(\\[quote\\])\\n(\\[(?:color=\\w+|size=\\d+|quote))",
                                       with: "$1$2", options: .regularExpression)
        out = out.replacingOccurrences(of: "(\\[quote\\])\\n{2,}(\\[(?:color=\\w+|size=\\d+|quote))",
                                       with: "$1$2", options: .regularExpression)
        out = out.replacingOccurrences(of: "(\\[quote\\])\\n{2,}", with: "$1\n", options: .regularExpression)
        out = out.replacingOccurrences(of: "(\\[(?:color=\\w+|size=\\d+)\\])\\n{2,}", with: "$1", options: .regularExpression)
        // [/quote] 与紧随的图片（海报/截图）之间不留空行
        out = out.replacingOccurrences(of: "(\\[/quote\\])\\n{2,}(\\[img\\])", with: "$1\n$2", options: .regularExpression)
        // 闭标签序列合并：[/size]\n[/color]\n[/quote] -> 连续
        var prev = ""
        while prev != out {
            prev = out
            out = out.replacingOccurrences(of: "(\\[/[a-z]+\\])\n(\\[/[a-z]+\\])", with: "$1$2", options: .regularExpression)
        }
        // 闭标签序列前的空行 -> 单换行
        out = out.replacingOccurrences(of: "\n{2,}(\\[/[a-z]+\\])", with: "\n$1", options: .regularExpression)
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 把 MediaInfo 插入到末尾截图 [img] 区块之前；无截图则追加到末尾。
    /// tag = 引用标签：多数中文站用 quote，观众要写成 [mediainfo]（站点按 MediaInfo 排版渲染）。
    static func insertMediainfo(_ bbcode: String, mediainfo: String, tag: String = "quote",
                                bdinfoTag: String? = nil) -> String {
        let mi = mediainfo.trimmingCharacters(in: Self.trimSet)
        guard !mi.isEmpty else { return bbcode }
        let configuredTag = isBDInfo(mi) ? (bdinfoTag ?? tag) : tag
        let name = configuredTag.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = name.isEmpty ? "quote" : name
        // 参数化标签（如 [hide=mediainfo]）的闭合部分只使用标签名。
        let closeName = t.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? t
        let block = "[\(t)]\n\(mi)\n[/\(closeName)]"
        let lines = bbcode.components(separatedBy: "\n")
        var insertAt: Int? = nil
        for (i, line) in lines.enumerated().reversed() {
            let t = line.trimmingCharacters(in: Self.trimSet)
            if !t.isEmpty && !t.hasPrefix("[img]") {
                insertAt = i + 1
                break
            }
        }
        if let at = insertAt, at < lines.count {
            var newLines = lines
            // 插入点若本来就是空行，不再额外追加，避免产生连续 2 个空行
            let pad: [String] = lines[at].trimmingCharacters(in: Self.trimSet).isEmpty ? [] : [""]
            newLines.insert(contentsOf: ["", block] + pad, at: at)
            return newLines.joined(separator: "\n")
        }
        return bbcode + "\n\n" + block
    }

    /// BDInfo 与 MediaInfo 共用 ReleaseInfo.mediainfo 字段，按正文标记选用对应的 BBCode 标签。
    private static func isBDInfo(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("disc info") || lower.contains("playlist report")
            || lower.contains("bdinfo")
    }

    /// 判空行用的空白集：常规空白之外，纳入全角空格 U+3000 与 NBSP（中文站简介常见）。
    private static let trimSet: CharacterSet = {
        var s = CharacterSet.whitespacesAndNewlines
        s.insert(charactersIn: "\u{3000}\u{00A0}")
        return s
    }()
}
