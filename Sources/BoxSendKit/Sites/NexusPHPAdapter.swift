import Foundation

/// NexusPHP 家族适配器（覆盖 9 个优先站 + 大多数中文站）。
/// 通用逻辑 + SiteOverride 站点差异。
class NexusPHPAdapter: SiteAdapter {
    let site: SiteConfig
    let client: HTTPClient
    let override: SiteOverride?
    /// 上传失败时把页面 HTML 存到这里排查（<dataDir>/debug/）
    let debugDir: String?
    /// 源站没带 TMDB 链接时的反查回调（流水线注入：豆瓣/IMDb -> TMDB 条目链接）。
    /// 只有上传页真的有 TMDB 输入框时才调用，避免白跑一次外网请求。
    var tmdbLookup: ((ReleaseInfo) -> String?)?
    /// 上一次查重在站内认出的那条已有种子的标题（searchExists / 「已存在」响应页两处都会写）
    private(set) var duplicateHitTitle: String?

    init(site: SiteConfig, client: HTTPClient, debugDir: String? = nil) {
        self.site = site
        self.client = client
        self.override = site.overrides
        self.debugDir = debugDir
    }

    func setTMDBLookup(_ lookup: ((ReleaseInfo) -> String?)?) { tmdbLookup = lookup }

    /// 本次上传种子的 info hash（流水线只在「站点已回答已存在、只需找回站内链接」时注入）。
    /// 站点判「该种子已存在」用的就是这个 hash，找回站内那条也以它为准。
    var duplicateHashHint: String?

    func setDuplicateHashHint(_ hash: String?) { duplicateHashHint = hash }

    var uploadPath: String { override?.uploadPath ?? "upload.php" }
    var uploadAction: String {
        let a = override?.uploadActionPath ?? uploadPath
        return a.hasPrefix("/") ? String(a.dropFirst()) : a
    }
    var titleField: String { override?.titleField ?? "title" }
    var descrField: String { override?.descrField ?? "descr" }
    var imdbField: String { override?.imdbField ?? "imdbid" }
    var categoryField: String { override?.categoryField ?? "category" }
    var fileField: String { override?.fileField ?? "file" }
    var listPath: String { "torrents.php" }

    /// 本站「种子详情页」链接的正则。默认经典 NexusPHP 的 details.php?id=，
    /// 站点用 detailLinkPattern 改写（TTG 是 /t/<id>/）。
    /// 站内查重、站点回「已存在」、上传成功跳转三处都靠它定位链接，
    /// 判错会让「已存在」的种子找不回链接，也就推不进下载器。
    var detailHrefPattern: String {
        override?.detailLinkPattern ?? Self.defaultDetailHrefPattern
    }

    /// 「(?<![a-zA-Z_])」是必须的：海胆的「发布成功」页里只有 userdetails.php?id=（本人 UID），
    /// 不排除会把用户主页当成刚发的种子链接，推送时拿它去解析详情，报「无法解析 HAIDAN 标题」
    static let defaultDetailHrefPattern =
        "(?<![a-zA-Z_])details\\.php\\?id=\\d+|/torrents\\.php\\?id=\\d+"

    // MARK: - 详情解析

    func fetchDetail(detailURL: String) throws -> ReleaseInfo {
        var html = try client.fetchHTML(detailURL, referer: site.url)
        // 新版 NexusPHP 主题（LuckPT 等）：details.php 默认只回一张"壳"页（有标题、没有简介容器），
        // 追加 ajax=1 才返回带 kdescr/副标题/MediaInfo 的经典详情页。
        // 壳页里同样有 id="top" 这类锚点，所以不能只看 looksLikeDetailPage，
        // 要看有没有「简介」容器——否则豆瓣/IMDb/产地/截图全带不过去。
        if let alt = Self.detailURLWithAjax(detailURL), Self.shouldRetryWithAjax(html),
           let again = try? client.fetchHTML(alt, referer: site.url),
           Self.looksLikeDetailPage(again), Self.detailRichness(again) > Self.detailRichness(html) {
            html = again
        }
        return try parseDetail(html: html, detailURL: detailURL)
    }

    /// 页面是否为详情页（含任一详情容器）。用于识别新主题站点“返回列表页”的行为。
    static func looksLikeDetailPage(_ html: String) -> Bool {
        for id in ["kdescr", "largedescribe", "hdarea", "top", "kt_d"] {
            if html.contains("id=\"\(id)\"") || html.contains("id='\(id)'") {
                return true
            }
        }
        return false
    }

    /// 详情页里的「简介」容器（各主题写法）。没有这些容器 = 只拿到壳页。
    static let descriptionIDs = ["kdescr", "largedescribe", "descr", "description", "kt_d"]

    static func hasDescriptionBlock(_ html: String) -> Bool {
        for id in descriptionIDs {
            if html.contains("id=\"\(id)\"") || html.contains("id='\(id)'") { return true }
        }
        return false
    }

    /// 要不要再用 ajax=1 取一次：页面不像详情页，或像详情页但没有简介容器（新主题壳页）
    static func shouldRetryWithAjax(_ html: String) -> Bool {
        !Self.looksLikeDetailPage(html) || !Self.hasDescriptionBlock(html)
    }

    /// 页面信息量（比较两个 URL 谁更值）：只有带简介容器的页面才计数
    static func detailRichness(_ html: String) -> Int { Self.hasDescriptionBlock(html) ? html.count : 0 }

    /// 为详情 URL 追加 ajax=1（details.php / torrents.php 且尚无 ajax 参数）
    static func detailURLWithAjax(_ url: String) -> String? {
        guard url.contains("details.php") || url.contains("torrents.php") else { return nil }
        guard !url.contains("ajax=") else { return nil }
        return url + (url.contains("?") ? "&" : "?") + "ajax=1"
    }

    /// 纯解析（供测试与复用）
    func parseDetail(html: String, detailURL: String) throws -> ReleaseInfo {
        let base = URL(string: detailURL) ?? URL(string: site.url)!

        // 标题: 1) <h1 id="top">（LuckPT 等改版 NexusPHP）
        //       2) #hdarea 内第一个链接（经典 NexusPHP）
        //       3) <title> 清洗（"站名 :: 种子详情 \"X\" - Powered by NexusPHP" -> X）
        var name: String?
        if let h1 = HTMLUtil.group(html, "<h1[^>]*id=[\"']top[\"'][^>]*>(.*?)</h1>",
                                   group: 1, options: [.dotMatchesLineSeparators, .caseInsensitive]) {
            var t = h1.replacingOccurrences(of: "&nbsp;", with: " ", options: .caseInsensitive)
            if let cut = t.firstIndex(of: "<") { t = String(t[t.startIndex..<cut]) }
            t = HTMLUtil.stripTags(t).trimmingCharacters(in: .whitespacesAndNewlines)
            t = t.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            if !t.isEmpty { name = t }
        }
        if name == nil {
            name = HTMLUtil.group(html, "<div[^>]*id=[\"']hdarea[\"'][^>]*>.*?<a[^>]*>(.*?)</a>",
                                  group: 1, options: [.dotMatchesLineSeparators, .caseInsensitive])
                .map { HTMLUtil.stripTags($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        if name == nil {
            // 新版式（LuckPT 等）：页面无 h1/#hdarea，标题在 id 匹配的详情锚点内
            // <a title="名称" href="details.php?id=N"><b>名称</b></a>
            if let idStr = HTMLUtil.group(detailURL, "id=(\\d+)", group: 1), let id = Int(idStr), id > 100 {
                for a in HTMLUtil.anchorText(html, hrefPattern: "details\\.php\\?id=\(id)(?![0-9])|/torrents\\.php\\?id=\(id)(?![0-9])") {
                    // 页内锚点（TTG 的 &filelist=1#filelist / &dllist=1#seeders）文案是「[完整列表]」这类 UI 标签，不是标题
                    if a.href.contains("#") { continue }
                    let t = a.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if t.hasPrefix("["), t.hasSuffix("]") { continue }
                    if t.count > 2 { name = t; break }
                }
            }
        }
        if name == nil, let raw = HTMLUtil.group(html, "<title>(.*?)</title>", group: 1, options: [.dotMatchesLineSeparators]) {
            var t = HTMLUtil.stripTags(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            // "站名 :: 种子详情 \"X\"" / TTG 的 "TTG :: 种子 \"X\" 的详情"
            if let m = try? NSRegularExpression(pattern: "(?:种子详情|种子|标题)\\s*[\"“]\\s*(.+?)\\s*[\"”]"),
               let hit = m.firstMatch(in: t, options: [], range: NSRange(t.startIndex..., in: t)) {
                t = String(t[Range(hit.range(at: 1), in: t)!])
            } else {
                t = t.replacingOccurrences(of: "^.*?::\\s*", with: "", options: .regularExpression)
                t = t.replacingOccurrences(of: "^.*?种子详情\\s*", with: "", options: .regularExpression)
                t = t.replacingOccurrences(of: "\\s*的详情\\s*$", with: "", options: .regularExpression)
                t = t.replacingOccurrences(of: "\\s*-\\s*Powered by NexusPHP.*$", with: "", options: .regularExpression)
            }
            t = t.trimmingCharacters(in: CharacterSet(charactersIn: "\"“”' ")).trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { name = t }
        }

        // TTG 的 <h1>/<title> 把「名称 [副标题]」连写成一串（副标题是 | 分隔的一坨）：拆回标题与副标题
        var titleTailSubtitle = ""
        if let t = name, let i = t.firstIndex(of: "["), t.distance(from: t.startIndex, to: i) > 10 {
            let tail = String(t[t.index(after: i)...]).trimmingCharacters(in: CharacterSet(charactersIn: "]】 "))
            if tail.contains("|") || tail.contains("｜") || tail.contains("/") {
                titleTailSubtitle = tail
                name = String(t[..<i]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        // 部分站点（城市）标题只在 <title> 里，且带品牌后缀
        if name != nil, let strip = override?.titleStrip {
            let cleaned = name!.replacingOccurrences(of: strip, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { name = cleaned }
        }

        // 简介: #kdescr / #largedescribe / #kt_d（配对 div，支持嵌套）
        // TTG 的「简述」块是 <div id='kt_d'>，整页没有 kdescr：不认它会导致简介为空，
        // 目标站一律回「你必须填写简介！」
        let descrRaw = HTMLUtil.divContent(html, id: "kdescr")
            ?? HTMLUtil.divContent(html, id: "largedescribe")
            ?? HTMLUtil.divContent(html, id: "kt_d")
            ?? HTMLUtil.group(html, "<div[^>]*id=[\"'](descr|description)[\"'][^>]*>(.*?)</div>", group: 2, options: [.dotMatchesLineSeparators, .caseInsensitive])
            ?? ""

        // MediaInfo / BDInfo：源页 <pre>、引用框、代码块（含 Unique ID / DISC TITLE 特征）。
        // HDSky 这类站把 MediaInfo 写在简介的 <fieldset> 引用块里：单独提出来填目标站的
        // MediaInfo 输入框，并从简介里剔除，免得详情页把同一段贴两遍。
        var mediainfo = ""
        var mediaBlockHTML: String?
        if let block = Self.mediaInfoBlock(in: html) {
            mediainfo = block.text
            if descrRaw.contains(block.html) { mediaBlockHTML = block.html }
        }
        // 最后再剔引用表标题：放在剔除 MediaInfo 之后，否则引用表整块匹配不上、MediaInfo 会贴两遍
        let descr = Self.dropQuoteLabels(mediaBlockHTML.map { descrRaw.replacingOccurrences(of: $0, with: "") } ?? descrRaw)

        // 副标题（译名）与类别：从简介纯文本的 "❁ 译　　名:　X" / "❁ 类　　别:　X" 行提取
        let plain = HTMLUtil.stripTags(descrRaw)
        // 副标题：优先详情页"副标题"行（完整内容），回退简介"译名"行
        var subtitle = Self.detailRowValue(html, label: "副标题") ?? ""
        if subtitle.isEmpty { subtitle = titleTailSubtitle }
        if subtitle.isEmpty { subtitle = Self.lineValue(plain, prefix: "译", suffix: "名") ?? "" }
        var genre = Self.lineValue(plain, prefix: "类", suffix: "别")
            ?? Self.lineValue(plain, prefix: "类", suffix: "型") ?? ""
        // 站点自己的分类行（PTGen 主题写在「基本信息」行里：类型: 电影 媒介: WEB-DL …）。
        // 豆瓣那行「◎类　　别　剧情 / 爱情」是影评分类，拿它判体裁会让电影落到「其他」，
        // 所以站点行优先；豆瓣行照旧留着，题材标签（剧情/喜剧/爱情）要从它取。
        let siteCategory = Self.siteCategoryRow(html) ?? ""
        let region = Self.regionValue(fromPlain: plain) ?? ""
        let sourceTags = Self.sourceTags(fromHTML: html)
        // 源站「媒介」行（Encode / REMUX / WEB-DL…）：站方已经把媒介讲明时，目标站的媒介下拉跟随它
        let sourceMedium = Self.detailRowValue(html, label: "媒介") ?? Self.detailRowValue(html, label: "介质")
            ?? Self.inlineRowValue(html, label: "媒介") ?? Self.inlineRowValue(html, label: "介质")

        // 外链信息
        let imdb = HTMLUtil.firstMatch(descrRaw, "tt\\d{5,13}")
        let douban = HTMLUtil.group(descrRaw, "douban\\.com/subject/(\\d+)")
        var tmdb: String? = nil
        if let re = try? NSRegularExpression(pattern: "themoviedb\\.org/(movie|tv)/(\\d+)", options: .caseInsensitive),
           let m = re.firstMatch(in: descrRaw, options: [], range: NSRange(descrRaw.startIndex..., in: descrRaw)),
           m.numberOfRanges >= 3 {
            let kind = String(descrRaw[Range(m.range(at: 1), in: descrRaw)!])
            let id = String(descrRaw[Range(m.range(at: 2), in: descrRaw)!])
            tmdb = "https://www.themoviedb.org/\(kind)/\(id)"
        }

        // 大小: 名称中的 GiB/MiB/GB/MB 标记（下载 .torrent 后由流水线用 bencode 校正）
        var size: Int64? = nil
        if let n = name, let m = try? NSRegularExpression(pattern: "(\\d+(?:\\.\\d+)?)\\s*(GiB|GB|MiB|MB|TB)", options: .caseInsensitive),
           m.firstMatch(in: n, options: [], range: NSRange(n.startIndex..., in: n)) != nil {
            let num = Double(HTMLUtil.group(n, "(\\d+(?:\\.\\d+)?)\\s*(GiB|GB|MiB|MB|TB)", group: 1) ?? "0") ?? 0
            let unit = (HTMLUtil.group(n, "(GiB|GB|MiB|MB|TB)", group: 1) ?? "").uppercased()
            let factor: Double
            switch unit {
            case "TB": factor = 1024 * 1024 * 1024 * 1024
            case "GIB", "GB": factor = 1024 * 1024 * 1024
            default: factor = 1024 * 1024
            }
            size = Int64(num * factor)
        }

        // .torrent 下载直链：
        // 1) href 同时含 download 与当前详情页 id 的锚点（最可靠，不受版式改版影响）
        // 2) 文本含关键词的 download.php 锚点；3) 纯图标的 download.php 锚点（新版式锚内只有 <img>）
        // 4) 下载表单（HDSky）；5) torrentLinkPattern；兜底：任意含 download.php 的 href
        var torrentURL: String? = nil
        var torrentName = ""
        func cleanURL(_ r: String) -> String {
            HTMLUtil.resolveURL(HTMLUtil.decodeEntities(r), against: base)
        }
        if let idStr = HTMLUtil.group(detailURL, "id=(\\d+)", group: 1), let id = Int(idStr), id > 100 {
            for a in HTMLUtil.anchorText(html, hrefPattern: "download") where a.href.contains("id=\(id)") {
                let t = a.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.lowercased().hasPrefix("http") { continue }   // 文本是 URL 本身（直链展示锚），不是下载入口
                torrentName = t
                torrentURL = cleanURL(a.href)
                break
            }
        }
        if torrentURL == nil {
            for a in HTMLUtil.anchorText(html, hrefPattern: "download\\.php") {
                let t = a.text.lowercased()
                if a.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("http") { continue }
                if t.contains("torrent") || t.contains("种子") || t.contains("下载") {
                    torrentName = a.text
                    torrentURL = cleanURL(a.href)
                    break
                }
            }
        }
        if torrentURL == nil {
            for a in HTMLUtil.anchorText(html, hrefPattern: "download\\.php") where a.text.isEmpty {
                torrentURL = cleanURL(a.href)
                break
            }
        }
        // 锚文本就是 .torrent 文件名的下载入口：TTG 的 /dl/<id>/<随机号> 里没有 download.php，
        // 靠「href 含当前种子 id + 锚文本以 .torrent 结尾」定位（zip 附件的锚文本以 .zip 结尾，不会误取）
        if torrentURL == nil, let idStr = HTMLUtil.group(detailURL, "id=(\\d+)", group: 1) {
            for a in HTMLUtil.anchorText(html, hrefPattern: ".") where a.text.lowercased().hasSuffix(".torrent") {
                guard a.href.contains(idStr), !a.href.lowercased().hasPrefix("javascript:") else { continue }
                torrentName = a.text
                torrentURL = cleanURL(a.href)
                break
            }
        }
        if torrentURL == nil {
            let formRe = try? NSRegularExpression(pattern: "<form[^>]*action=[\"']([^\"']*download\\.php[^\"']*)[\"'][^>]*>(.*?)</form>", options: [.caseInsensitive, .dotMatchesLineSeparators])
            if let m = formRe?.firstMatch(in: html, options: [], range: NSRange(html.startIndex..., in: html)) {
                torrentURL = cleanURL(String(html[Range(m.range(at: 1), in: html)!]))
                let body = String(html[Range(m.range(at: 2), in: html)!])
                if let v = HTMLUtil.group(body, "<input[^>]*value=[\"']([^\"']*)[\"']") {
                    torrentName = HTMLUtil.decodeEntities(v)
                }
            }
        }
        if torrentURL == nil, let pat = override?.torrentLinkPattern,
           let hrefRe = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]) {
            // 站点自定义 .torrent 链接形态（如 Unit3D /torrents/download/123）
            for v in HTMLUtil.allMatches(html, "href=[\"']([^\"']+)[\"']", options: .caseInsensitive) {
                let url = String(v.dropFirst(6).dropLast(1))   // 去掉 href=" 外壳，取真实 URL
                let r = NSRange(url.startIndex..., in: url)
                if hrefRe.firstMatch(in: url, options: [], range: r) != nil {
                    torrentURL = cleanURL(url)
                    break
                }
            }
        }
        if torrentURL == nil {
            // 逐属性取 href 值再匹配（避免跨属性误匹配拼出坏 URL；双引号属性值内出现单引号时不能跨属性吞 HTML）
            for v in HTMLUtil.allMatches(html, "href=[\"']([^\"']+)[\"']", options: .caseInsensitive) where v.contains("download.php") {
                torrentURL = cleanURL(String(v.dropFirst(6).dropLast(1)))
                break
            }
            if torrentURL != nil { torrentName = "\(site.id).torrent" }
        }

        // 禁转标记
        let markers = override?.forbidReseedMarkers ?? ["禁转", "Excl.", "excl"]
        let pageHead = String(html.prefix(3000))
        let isForbid = markers.contains { m in plain.contains(m) || pageHead.lowercased().contains(m.lowercased()) }

        // cookie 失效时详情页会被弹回登录页，报错要说清楚（否则只看到「解析不到标题」）
        if name == nil && NexusPHPAdapter.isLoginPage(html) {
            throw BoxSendError.badInput("会话失效（站点返回登录页），请重新同步 \(site.name) 的 cookie")
        }
        guard let finalName = name, !finalName.isEmpty else {
            throw BoxSendError.badInput("无法解析标题: \(detailURL)")
        }
        guard let finalTorrentURL = torrentURL else {
            // 页面里把站方自己那句话带上：新种在审核、下载限频这类只能从这句话看出来
            let hint = Self.downloadNotice(html)
            throw BoxSendError.badInput("未找到 .torrent 下载链接\(hint.isEmpty ? "" : "（站点提示：\(hint)）"): \(detailURL)")
        }
        if torrentName.isEmpty { torrentName = finalName.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "release.torrent" }

        return ReleaseInfo(
            siteID: site.id,
            detailURL: detailURL,
            name: finalName,
            descr: descr,
            imdb: imdb,
            douban: douban,
            tmdb: tmdb,
            size: size,
            kind: ReleaseKind.infer(from: finalName, genre: genre, siteCategory: siteCategory,
                                    imdb: imdb, douban: douban, tmdb: tmdb),
            torrentName: torrentName.hasSuffix(".torrent") ? torrentName : torrentName + ".torrent",
            torrentURL: finalTorrentURL,
            isForbidReseed: isForbid,
            subtitle: subtitle,
            genre: genre,
            mediainfo: mediainfo,
            region: region,
            sourceName: override?.sourceLabel ?? site.name,
            sourceTags: sourceTags,
            siteCategory: siteCategory,
            sourceMedium: sourceMedium
        )
    }

    /// 提取 "❁ 译　　名:　X" 风格的行值（prefix/suffix 之间容忍全角空格，如 ("译","名") / ("类","别")；
    /// 冒号可选——"◎类　　别　　X"（无冒号）与 "❁ 类　　别: X" 均支持，无冒号时值前需至少一个空格）
    /// 站点自己的分类行文案（"类型: 电影"、"类　　型：紀錄"）。只在文案能认出体裁时返回：
    /// 站点照抄豆瓣影评分类（剧情 / 爱情）时返回 nil，体裁交给豆瓣行与外链判据继续判。
    static func siteCategoryRow(_ html: String) -> String? {
        var candidates: [String] = []
        if let v = detailRowValue(html, label: "类型") { candidates.append(v) }
        // PTGen 主题把分类塞在「基本信息」一行里：<b>类型:</b>&nbsp;电影&nbsp;&nbsp;&nbsp;<b>媒介: </b>…
        let patterns = [
            "<b[^>]*>\\s*类[\\s　]*型[\\s　]*[:：]\\s*</b>\\s*([^<]{1,60})",
            "<(?:span|strong)[^>]*>\\s*类[\\s　]*型\\s*[:：]\\s*</(?:span|strong)>\\s*([^<]{1,60})",
        ]
        for pat in patterns {
            guard let v = HTMLUtil.group(html, pat, group: 1, options: [.caseInsensitive]) else { continue }
            let t = HTMLUtil.stripTags(HTMLUtil.decodeEntities(v))
                .trimmingCharacters(in: CharacterSet(charactersIn: " \u{3000}\u{00A0}：:、,."))
            if !t.isEmpty { candidates.append(t) }
        }
        return candidates.first { ReleaseKind.fromCategoryText($0) != nil }
    }

    static func lineValue(_ text: String, prefix: String, suffix: String) -> String? {
        let pfx = NSRegularExpression.escapedPattern(for: prefix)
        let sfx = NSRegularExpression.escapedPattern(for: suffix)
        let pattern = "(?:^|\\n)[^\\n]*\(pfx)[\\s　]{0,8}\(sfx)(?::[\\s　]{0,4}|[\\s　]{1,4})([^\\n]+)"
        guard let re = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let m = re.firstMatch(in: text, options: [], range: range), m.numberOfRanges > 1 else { return nil }
        let v = text[Range(m.range(at: 1), in: text)!]
            .trimmingCharacters(in: CharacterSet(charactersIn: " \u{3000}：:"))
        return v.isEmpty ? nil : String(v)
    }

    /// 简介纯文本里产地行的写法（豆瓣「制片国家/地区」、NexusPHP「产　　地: 日本」、IMDb「Country: Japan」）
    static let regionLabels = ["制片国家/地区", "制作国家/地区", "出品国家/地区", "国家/地区", "国家地区",
                               "制片国家", "出产国家", "出品地", "产地区", "产地", "来源地", "所属地区",
                               "国家", "地区", "production country", "country of origin", "country"]

    /// 从简介纯文本取产地：先把中文标签内部的空格压掉（"产　　地"），再逐个标签找值。
    /// 只收能归一成已知产地的值，免得把「地区性片源」这类残句当成产地填进下拉。
    static func regionValue(fromPlain plain: String) -> String? {
        let flat = plain.replacingOccurrences(
            of: "(?<=[一-鿿])[ 　]+(?=[一-鿿])", with: "", options: .regularExpression)
        for label in regionLabels {
            let p = NSRegularExpression.escapedPattern(for: label)
            guard let re = try? NSRegularExpression(
                pattern: "(?:^|\\n)[^\\n]{0,12}\(p)[\\s　]{0,4}[:：]?[\\s　]{0,4}([^\\n]{1,60})",
                options: [.caseInsensitive]) else { continue }
            let range = NSRange(flat.startIndex..., in: flat)
            guard let m = re.firstMatch(in: flat, options: [], range: range), m.numberOfRanges > 1 else { continue }
            let v = String(flat[Range(m.range(at: 1), in: flat)!])
                .trimmingCharacters(in: CharacterSet(charactersIn: " \u{3000}：:/、|·（）()"))
            if let want = RegionMatch.canonical(v) { return want }
        }
        return nil
    }

    /// 详情页表格行取值：<tr><td>标签</td><td>值</td></tr>（如 副标题 行，值可能含 | 分隔的完整副标题）
    static func detailRowValue(_ html: String, label: String) -> String? {
        let pattern = "<tr[^>]*>\\s*<td[^>]*>\\s*\(NSRegularExpression.escapedPattern(for: label))\\s*</td>\\s*<td[^>]*>(.*?)</td>"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let m = re.firstMatch(in: html, options: [], range: NSRange(html.startIndex..., in: html)) else { return nil }
        let raw = String(html[Range(m.range(at: 1), in: html)!])
        let t = HTMLUtil.stripTags(HTMLUtil.decodeEntities(raw))
            .replacingOccurrences(of: "[ \\t　 ]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// 内联写法兜底：有的站把「媒介: Encode　编码: H.265」连排进同一个单元格，
    /// <tr><td>媒介</td><td>…</td> 那种结构抓不到，只能在去掉标签的正文里按「媒介:」取词。
    static func inlineRowValue(_ html: String, label: String) -> String? {
        let text = HTMLUtil.stripTags(HTMLUtil.decodeEntities(html))
            .replacingOccurrences(of: "\u{a0}", with: " ")
        let pattern = "\(NSRegularExpression.escapedPattern(for: label))\\s*[:：]\\s*([^\\n]{1,60})"
        guard let raw = HTMLUtil.group(text, pattern) else { return nil }
        var value = raw
        // 值只到同排下一个字段名为止，别把「编码: H.265」这类一起吞进来
        for stop in ["编码", "分辨率", "音频", "制作组", "格式", "标签", "类型", "字幕", "片源",
                     "上映", "地区", "国家", "时长", "名称", "又名", "IMDb", "imdb", "豆瓣"] {
            if let r = value.range(of: stop), r.lowerBound != value.startIndex {
                value = String(value[..<r.lowerBound])
            }
        }
        let t = value.replacingOccurrences(of: "[\\s　]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 30, !t.contains("<"), !t.contains("http") else { return nil }
        return t
    }

    /// 详情页"标签"行的标签列表（NexusPHP 用彩色 <span> 逐个展示，去标签后会连成一片，必须逐节点取）
    static func sourceTags(fromHTML html: String) -> [String] {
        let pattern = "<tr[^>]*>\\s*<td[^>]*>\\s*标签\\s*</td>\\s*<td[^>]*>(.*?)</td>"
        guard let cell = HTMLUtil.group(html, pattern, group: 1,
                                        options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        var out: [String] = []
        func add(_ fragment: String) {
            let t = HTMLUtil.stripTags(HTMLUtil.decodeEntities(fragment))
                .replacingOccurrences(of: "[\\s　]+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, t.count <= 20 else { return }
            for piece in t.components(separatedBy: CharacterSet(charactersIn: " |、,，;；·")) where !piece.isEmpty {
                if !out.contains(piece) { out.append(piece) }
            }
        }
        var matched = false
        for pat in ["<span[^>]*>(.*?)</span>", "<a[^>]*>(.*?)</a>"] {
            for node in HTMLUtil.allMatches(cell, pat, options: [.dotMatchesLineSeparators, .caseInsensitive]) {
                add(node)
                matched = true
            }
        }
        if !matched { add(cell) }
        return out
    }

    /// 简介清洗（HTML 格式目标站用）：
    /// 1. 源站域名链接 -> 纯文本；2. 保留 <img> 的 src 绝对化；3. 去掉脚本/样式/多余空行。
    func cleanDescription(_ html: String, sourceHost: String) -> String {
        var s = html
        s = HTMLUtil.replaceMatches(s, "<(script|style)[^>]*>.*?</\\1>",
                           options: [.dotMatchesLineSeparators, .caseInsensitive]) { _ in "" }
        // 源站内部链接转文本
        let host = (try? URL(string: sourceHost)?.host()) ?? sourceHost
        let hostPat = NSRegularExpression.escapedPattern(for: host.split(separator: ".").joined(separator: "\\.?"))
        let re = try! NSRegularExpression(pattern: "<a\\s[^>]*href=[\"'](?:https?://)?(?:www\\.)?\(hostPat)(?:/[^\"']*)?[\"'][^>]*>(.*?)</a>", options: [.dotMatchesLineSeparators, .caseInsensitive])
        s = HTMLUtil.replaceMatches(s, re.pattern, options: [.dotMatchesLineSeparators, .caseInsensitive]) { m in
            let raw = String(s[Range(m.range(at: 1), in: s)!])
            return HTMLUtil.stripTags(raw)
        }
        // img 绝对化
        let imgRe = try! NSRegularExpression(pattern: "<img\\s[^>]*src=[\"']([^\"']+)[\"']", options: .caseInsensitive)
        s = HTMLUtil.replaceMatches(s, imgRe.pattern, options: .caseInsensitive) { m in
            let orig = String(s[Range(m.range, in: s)!])
            let src = String(s[Range(m.range(at: 1), in: s)!])
            if src.hasPrefix("http") { return orig }
            if let u = URL(string: sourceHost) {
                let abs = u.absoluteString + (src.hasPrefix("/") ? src : "/" + src)
                return orig.replacingOccurrences(of: "src=\"\(src)\"", with: "src=\"\(abs)\"")
            }
            return orig
        }
        // 压缩连续空行
        s = s.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 列表

    func fetchTorrentList() throws -> [ReleaseInfo] {
        let listURL = site.url + listPath
        let html = try client.fetchHTML(listURL, referer: site.url)
        let pattern = override?.detailLinkPattern ?? "(?:details\\.php\\?id=\\d+|/torrents\\.php\\?id=\\d+)"
        var seen = Set<String>()
        var out: [ReleaseInfo] = []
        // anchorText 提取
        let anchors = HTMLUtil.anchorText(html, hrefPattern: pattern)
        for a in anchors {
            let url = HTMLUtil.resolveURL(a.href, against: URL(string: listURL)!)
            guard !seen.contains(url), !a.text.isEmpty else { continue }
            seen.insert(url)
            out.append(ReleaseInfo(siteID: site.id, detailURL: url, name: a.text,
                                   kind: ReleaseKind.infer(from: a.text)))
        }
        return out
    }

    // MARK: - 下载与查重

    /// 下载 .torrent 却拿回 HTML 提示页时，提取页面正文里最像原因的一句话（待审核/未通过/请登录…）
    static func downloadNotice(_ html: String) -> String {
        // 站方也回纯文本提示（hdtime 的「下载过于频繁，请等待 1 秒后再下载。」整页没有标签），
        // 不能因为不像 HTML 就把提示丢掉
        let text = HTMLUtil.stripTags(html)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        for kw in ["审核", "未通过", "驳回", "尚未", "已被屏蔽", "请登录", "无权", "不存在", "已到期",
                   "频繁", "稍后", "失败"] {
            guard let r = text.range(of: kw) else { continue }
            // 只取关键词所在的一句，别把整页正文倒进错误提示
            let anchor = text[..<r.lowerBound].lastIndex(where: { "。！？；;.\n".contains($0) })
            let start = anchor == nil ? text.startIndex : text.index(after: anchor!)
            let stop = text[r.upperBound...].firstIndex(where: { "。！？；;.\n".contains($0) }) ?? text.endIndex
            let snippet = String(text[start..<stop]).trimmingCharacters(in: .whitespaces)
            if !snippet.isEmpty { return String(snippet.prefix(80)) }
        }
        return ""
    }

    func downloadTorrentFile(_ info: ReleaseInfo) throws -> (data: Data, filename: String) {
        let resp = try client.get(info.torrentURL, referer: info.detailURL)
        if resp.status == 404 || resp.status == 403 {
            throw BoxSendError.cookieExpired(site.url)
        }
        if resp.status >= 400 {
            throw BoxSendError.http(status: resp.status, url: info.torrentURL,
                                    body: String(data: resp.data.prefix(200), encoding: .utf8) ?? "")
        }
        // 校验是有效 bencode 且含 info（防止误抓 HTML 页面，如下载链接过期/失效时）
        guard Bencode.infoHash(resp.data) != nil else {
            let notice = Self.downloadNotice(String(data: resp.data, encoding: .utf8) ?? "")
            let head = String(data: resp.data.prefix(80), encoding: .utf8) ?? ""
            throw BoxSendError.badInput("\(notice.isEmpty ? "下载链接返回的不是种子文件（\(resp.data.count) bytes，开头: \(head)），可能 cookie 失效或下载链接错误" : "站点提示：\(notice)")：\(info.torrentURL)")
        }
        return (resp.data, info.torrentName)
    }

    func searchExists(_ info: ReleaseInfo) throws -> String? { try searchExists(info, relaxed: false) }

    /// 上传前可以主动查重：NexusPHP 家族都有通用检索端点（未配 searchURL 时退回 torrents.php?search=）
    var canPrecheckDuplicate: Bool { true }

    /// 站内检索找回已存在种子的详情链接。relaxed = true 时放宽到「按词元包含」判定：
    /// 结果页常把长标题截断（…LPCM 2.0 2Audios..）、或在同名标题里插备注，严格互含判不出来。
    /// 只在站点已经回答「已存在」、只差找回链接时使用；上传前查重仍走严格判定。
    func searchExists(_ info: ReleaseInfo, relaxed: Bool) throws -> String? {
        let tmpl = [override?.searchURL, "torrents.php?search={name}&notnewword=1"]
            .compactMap { $0 }.first { !$0.isEmpty } ?? ""
        guard !tmpl.isEmpty else { return nil }
        // 候选 (查询词, 匹配基准)：全名 -> 去组标签名 -> 前缀截短 -> 副标题（中文名）。
        // 已有种子的组标签/细节/语言可能不同，逐级放宽
        var pairs: [(String, String)] = [(info.name, info.name)]
        if let dash = info.name.lastIndex(of: "-"), dash > info.name.index(info.name.startIndex, offsetBy: 10) {
            pairs.append((String(info.name[..<dash]), info.name))
        }
        // 站点检索多是按词匹配，标题里的点/连字符会把一个词劈成两半：站内把 Blu-ray 写成
        // BluRay 时整名查询一条也查不到（实测猫站 Black Lagoon）。补一条「去标点、只取前几个词」
        // 的查询词，命中与否仍由后面的名称匹配判，不会因为查询变宽就认错种子。
        if let soft = Self.wordQuery(info.name) {
            pairs.append((soft, info.name))
        }
        if info.name.count > 32 {
            pairs.append((String(info.name.prefix(32)), info.name))
        }
        var subtitle = info.subtitle
        for pat in ["[", "【", "（", "("] {
            if let i = subtitle.firstIndex(of: Character(pat)) { subtitle = String(subtitle[..<i]) }
        }
        subtitle = subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if subtitle.count >= 6, subtitle != info.name {
            pairs.append((subtitle, subtitle))
        }
        // 严格查重（上传前）只查前三个候选：整名、去组标签名、去标点词元查询，
        // 命中要求都高，多查只是白等
        if !relaxed { pairs = Array(pairs.prefix(3)) }
        duplicateHitTitle = nil
        var seen = Set<String>()
        // 找回链接时顺带攒下结果页里出现过的种子 id：按名一条都对不上时，
        // 再用它们逐个比 info hash（只在站点已回答「已存在」且注入了 hash 时才做）
        var hashCandidates: [(id: String, title: String)] = []
        func offerCandidate(_ id: String, _ title: String) {
            guard hashCandidates.count < 6, !hashCandidates.contains(where: { $0.id == id }) else { return }
            hashCandidates.append((id, title))
        }
        for (name, target) in pairs where !seen.contains(Self.normalizeSearchName(name)) {
            seen.insert(Self.normalizeSearchName(name))
            var q = tmpl
            q = q.replacingOccurrences(of: "{imdb}", with: info.imdb ?? "")
            q = q.replacingOccurrences(of: "{name}", with: name.urlEncoded)
            // 站点判重的那条可能已被回收/下架（hash 还留在库里，默认结果页看不到）：
            // 找回链接时补上 incldead 一起查，不认这个参数的站会直接忽略
            if relaxed, q.contains("torrents.php"), !q.contains("incldead") {
                q += "&incldead=1"
            }
            let url = (q.hasPrefix("http") ? q : site.url + q)
            let html = try client.fetchHTML(url, referer: site.url)
            if relaxed, duplicateHashHint != nil {
                for a in Self.detailAnchors(html, hrefPattern: detailHrefPattern) {
                    let abs = HTMLUtil.resolveURL(HTMLUtil.decodeEntities(a.href), against: URL(string: url)!)
                    if let cid = Self.torrentIDFromDetail(abs) { offerCandidate(cid, a.text) }
                }
                for cid in Self.resultTorrentIDs(html, limit: 6) { offerCandidate(cid, "") }
            }
            // 搜索页存档（排查查重未命中）
            if let data = html.data(using: .utf8), let dir = debugDir {
                let root = (dir as NSString).appendingPathComponent("debug")
                try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
                let fpath = (root as NSString).appendingPathComponent("search-\(site.id)-\(Int(Date().timeIntervalSince1970)).html")
                try? data.write(to: URL(fileURLWithPath: fpath))
            }
            // 无结果特征（早退；最终判定以名称匹配为准）
            let noResultMarkers = ["No torrents found", "没有种子", "没有相关", "no results", "No torrents"]
            if noResultMarkers.contains(where: { html.contains($0) }) { continue }
            // 结果行 = 详情链接的锚文本（各站搜索结果名称在 <a href="details.php?id=..">名称</a> 内）。
            // 用中文副标题查的时候，结果行写的还是英文发布名：发布名也参与复核
            let matchNames = Self.matchNames(target, releaseName: info.name)
            if let hit = Self.searchNameInResults(html: html, releaseNames: matchNames,
                                                  base: URL(string: url)!,
                                                  hrefPattern: detailHrefPattern, relaxed: relaxed) {
                duplicateHitTitle = hit.text
                return hit.href
            }
            // 页面能按版本块读出发布名的站（海胆的详情页/结果页并列同片多个版本）：块里的标题
            // 就是发布名，直接按名定位，不看结果行那段拼装文案
            if let hit = Self.matchingTorrentID(torrentTitles(on: html), releaseName: info.name),
               let mine = detailURL(forID: hit.id) {
                duplicateHitTitle = hit.title
                return mine
            }
            // 结果行根本不写发布名、也不放详情链接的站（海胆的结果行是「[全集] Blu-ray / H.264 /
            // 1080p …」这种拼装文案，详情链接是 details.php?group_id=…&torrent_id=…）：名称匹配
            // 无从下手，只能拿行内的 download.php?id=N 逐条打开复核——同片多版本并列时排在最前的
            // 常是别人的旧版本（实测海胆把 2020 年的 BDrip 推给了下载器），名称对上一才算找到
            if detailHrefPattern.contains("details"),
               Self.detailAnchors(html, hrefPattern: detailHrefPattern).isEmpty {
                var loose: (url: String, title: String)?
                for only in Self.resultTorrentIDs(html) {
                    let candidate = HTMLUtil.resolveURL("details.php?id=" + only, against: URL(string: url)!)
                    guard let page = try? client.fetchHTML(candidate, referer: site.url),
                          let found = (try? parseDetail(html: page, detailURL: candidate))?.name,
                          Self.matchNames(target, releaseName: info.name)
                              .contains(where: { Self.searchNamesMatch(found, $0, tokenTolerant: true) })
                    else { continue }
                    // 名称严格互含的那条优先（同一条种子站内可能有带备注的旧标题）
                    if Self.matchNames(target, releaseName: info.name).contains(where: { Self.searchNamesMatch(found, $0) }) {
                        duplicateHitTitle = found
                        return candidate
                    }
                    if loose == nil { loose = (candidate, found) }
                }
                if let loose {
                    duplicateHitTitle = loose.title
                    return loose.url
                }
            }
        }
        // 站点已经回答「该种子已存在」，而按名一条都对不上：站内那条的标题常与发布名写法不同
        // （实测 hdhome 把同一份文件写成 LPCM 2.0，按名核对被判成另一版本而丢掉链接），
        // 也可能被改名/下架。这时改按 info hash 认——站点判重用的就是它：把结果页里出现过的
        // 种子逐个下一个 .torrent 比 hash，比上了就是这条。比不上仍返回 nil，不会乱推。
        if relaxed, let hint = duplicateHashHint?.lowercased(), !hint.isEmpty {
            for cand in hashCandidates {
                guard let mine = detailURL(forID: cand.id) else { continue }
                guard torrentHashMatches(mine, id: cand.id, hint: hint) else { continue }
                duplicateHitTitle = cand.title.isEmpty ? nil : cand.title
                return mine
            }
        }
        return nil
    }

    /// 站内这条种子的 .torrent 是不是本次上传的那一份：比 info hash（站点判「已存在」的依据）。
    /// 下载不到、返回的不是种子文件都算比不上，交给原有按名判定兜着。
    private func torrentHashMatches(_ detailURL: String, id: String, hint: String) -> Bool {
        guard let resp = try? client.get(site.url + "download.php?id=" + id, referer: detailURL),
              resp.status == 200, resp.data.count > 20 else { return false }
        return Bencode.infoHash(resp.data)?.lowercased() == hint
    }

    /// 搜索结果页里按名称匹配已存在种子：先按归一化互含，relaxed 时再按词元包含放宽。
    /// 结果行的 title 属性也参与判定（站内常截断锚文本，完整名只在 title 里）。
    static func searchNameInResults(html: String, releaseName: String, base: URL,
                                       hrefPattern: String = "details\\.php\\?id=|/torrents\\.php\\?id=",
                                       relaxed: Bool = false) -> (href: String, text: String)? {
        searchNameInResults(html: html, releaseNames: [releaseName], base: base,
                            hrefPattern: hrefPattern, relaxed: relaxed)
    }

    /// 一个结果页可能要用几个名字认（按中文副标题检索时，结果行写的还是英文发布名）：
    /// 任一名字命中就算找到这条已有种子。
    static func searchNameInResults(html: String, releaseNames: [String], base: URL,
                                       hrefPattern: String = "details\\.php\\?id=|/torrents\\.php\\?id=",
                                       relaxed: Bool = false) -> (href: String, text: String)? {
        let anchors = HTMLUtil.anchorText(html, hrefPattern: hrefPattern, includeTitle: true)
        guard !anchors.isEmpty else { return nil }
        // 结果页常写相对链接（details.php?id=123）：必须补成绝对地址，否则推送下载器时
        // 拿它当 URL 直接 unsupported URL
        func resolved(_ a: (href: String, text: String)) -> (href: String, text: String) {
            (HTMLUtil.resolveURL(HTMLUtil.decodeEntities(a.href), against: base), a.text)
        }
        func firstHit(_ tolerant: Bool) -> (href: String, text: String)? {
            anchors.first { a in
                // 结果行里混着的外站链接（简介摘录、广告位）不算站内那条
                sameSite(resolved(a).href, siteURL: base.absoluteString) &&
                    releaseNames.contains { searchNamesMatch(a.text, $0, tokenTolerant: tolerant) }
            }
        }
        if let hit = firstHit(false) { return resolved(hit) }
        guard relaxed else { return nil }
        if let hit = firstHit(true) { return resolved(hit) }
        return nil
    }

    /// 参与名称复核的名字：查询词本身 + 源站发布名（归一化后同一个就不用列两遍）
    static func matchNames(_ queried: String, releaseName: String) -> [String] {
        normalizeSearchName(queried) == normalizeSearchName(releaseName)
            ? [releaseName] : [queried, releaseName]
    }

    /// 查询词：只取前几个词、去掉所有标点。站点检索多是按词做匹配（整名里一个「Blu-」
    /// 就查不到写成 BluRay 的那条），词元查询命中率高得多；是否算同一种子仍由名称匹配判。
    static func wordQuery(_ name: String, maxWords: Int = 6, minWords: Int = 3,
                          maxLength: Int = 60) -> String? {
        let words = nameTokens(name).filter { $0.count >= 3 }
        guard words.count >= minWords else { return nil }
        let q = words.prefix(maxWords).joined(separator: " ")
        guard q.count >= 10 else { return nil }
        return String(q.prefix(maxLength))
    }

    /// 两个名称是否指同一种子：归一化互含为准，tokenTolerant 时补一条词元包含判定
    static func searchNamesMatch(_ candidate: String, _ releaseName: String,
                                 tokenTolerant: Bool = false) -> Bool {
        let c = normalizeSearchName(candidate), t = normalizeSearchName(releaseName)
        guard c.count >= 8, t.count >= 8 else { return false }
        if c.contains(t) || (t.count >= 15 && t.contains(c)) { return true }
        guard tokenTolerant else { return false }
        return nameTokensContained(releaseName, candidate)
    }

    /// 发布名的每个词元都能在候选名里找到（允许缺 1 个非关键字元）。
    /// 站点常见差异：截断尾部（丢组名）、标题里多插 2Audios 一类备注——都不改变「同一种子」的事实。
    static func nameTokensContained(_ name: String, _ other: String) -> Bool {
        let target = comparableNameTokens(name)
        let cand = Set(comparableNameTokens(other))
        guard target.count >= 4, cand.count >= 4 else { return false }
        let missing = target.filter { !cand.contains($0) }
        return missing.count <= 1 && !missing.contains(where: { isDiscriminatingToken($0) })
    }

    /// 发布名分词：连字符不算分隔符（Blu-ray / WEB-DL / DTS-HD 各站写法不一），
    /// 丢掉长度 <2 的词元（"2.0" 拆出的 "2"、"0" 是噪声）
    static func nameTokens(_ s: String) -> [String] {
        let joined = HTMLUtil.decodeEntities(HTMLUtil.stripTags(s))
            .replacingOccurrences(of: "-", with: "")
        return joined.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 }
    }

    /// 比对用的词元（Lagoon 压成 lagon 就查不到站点了，所以只在比对时压）
    static func comparableNameTokens(_ s: String) -> [String] {
        nameTokens(s).map { foldDoubledLetters($0) }
    }

    /// 站点对同一介质常有两种写法：Blu-ray / Blu Ray / BluRay。去掉分隔符后前两种都是
    /// bluray，最后一种成了 blurray，「关键字元对不上」会把同一种子判成两个版本。
    /// 比对用的串里压掉连续重复的字母（两边同样处理；数字不压，2006、1080p 保持原样）。
    static func foldDoubledLetters(_ s: String) -> String {
        var out = ""
        var prev: Character = "\u{0}"
        for c in s {
            if c == prev, c.isASCII, c.isLetter { continue }
            out.append(c)
            prev = c
        }
        return out
    }

    /// 关键字元：季/集/年份/分辨率/编码音频对不上，说明是两个不同种子，不能算「已存在」
    static let discriminatingTokens: Set<String> = [
        "x264", "x265", "hevc", "h264", "h265", "avc", "vc1", "mpeg2", "av1", "vp9", "vp8",
        "xvid", "divx", "prores", "bluray", "remux", "webdl", "webrip", "hdtv", "bdrip",
        "dvdrip", "dvd", "hdcam", "flac", "lpcm", "pcm", "wav", "aac", "ac3", "eac3", "dts",
        "dtshd", "dtsma", "truehd", "atmos", "mp3", "opus", "hdr10", "dolbyvision", "imax", "3d",
    ]
    static let discriminatingShape = try! NSRegularExpression(
        pattern: "^(?:s\\d{1,2}|e\\d{1,3}|\\d{1,2}x\\d{1,3}|19\\d{2}|20\\d{2}|\\d{3,4}p|4k|uhd|sdr|hdr)$")

    static func isDiscriminatingToken(_ t: String) -> Bool {
        if discriminatingTokens.contains(t) { return true }
        let r = NSRange(t.startIndex..., in: t)
        return discriminatingShape.firstMatch(in: t, options: [], range: r) != nil
    }

    /// 搜索名称归一化：去标签/实体、小写、只留字母数字（CJK 按字母保留）
    static func normalizeSearchName(_ s: String) -> String {
        let t = HTMLUtil.decodeEntities(HTMLUtil.stripTags(s)).lowercased()
        return foldDoubledLetters(String(t.filter { $0.isLetter || $0.isNumber }))
    }

    // MARK: - 上传（转种）

    private func resolvedTitle(_ info: ReleaseInfo) -> String {
        let mode = override?.titleMode ?? "reseed"
        var t = info.name
        if mode == "torrentName" || mode == "torrentNameDotted" {
            t = info.torrentName
            if t.hasSuffix(".torrent") { t = String(t.dropLast(8)) }
        }
        switch mode {
        case "torrentName":
            break   // .torrent 文件名原样（U2 等）
        case "torrentNameDotted":
            // 去 [源站] 前缀与中文标题段，空格换点（cmct 等 dot 风格站）
            t = Self.asciiReleaseName(t)
            t = t.replacingOccurrences(of: "\\s+", with: ".", options: .regularExpression)
        default:
            // 默认：ASCII 发布名，点换空格（保留 2015.1080p / 5.1 等版本号中的点）
            t = Self.prettyReleaseName(Self.asciiReleaseName(t))
        }
        // 站点对 Remux 片源写法的硬性要求全站点通用（春天、青蛙：写 Blu-ray 直接拒收，必须 BluRay），
        // 本站 overrides 里追加的写法并进同一张表整词替换
        t = ReleaseTitle.rewrite(t, extraTokens: override?.remuxTitleTokens)
        // 套：点号有保留写法（"{@}"），直接发点会被站方换成空格
        if let dot = override?.titleDotAs, !dot.isEmpty {
            t = t.replacingOccurrences(of: ".", with: dot)
        }
        return t
    }

    /// 站方把方括号当排版时的副标题拆分（套：「此处不再需要加'['和']'」，另有 highlight 框）：
    /// 括号里的说明（"[内封中字]"）挪去「加粗突出」框，副标题只留片名
    static func splitSubtitleNote(_ subtitle: String) -> (main: String, note: String?) {
        var notes: [String] = []
        var main = subtitle
        for pattern in [#"【([^【】]{1,30})】"#, #"\[([^\[\]]{1,30})\]"#] {
            notes += HTMLUtil.allMatches(main, pattern).compactMap { HTMLUtil.group($0, pattern, group: 1) }
            main = main.replacingOccurrences(of: pattern, with: " ", options: [.regularExpression])
        }
        main = main.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: [.regularExpression])
            .trimmingCharacters(in: .whitespaces)
        let note = notes.map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        guard !note.isEmpty else { return (main, nil) }
        return (main, note.hasPrefix("*") ? note : "*" + note)
    }

    /// 输入框的 maxlength（站方限长的字段超了会被截，先按站方口径裁）
    static func inputMaxlength(_ page: String, name: String) -> Int? {
        let tagPattern = #"<input[^>]*name=["']"# + NSRegularExpression.escapedPattern(for: name) + #"[^>]*>"#
        guard let tag = HTMLUtil.allMatches(page, tagPattern)
            .first(where: { $0.range(of: "maxlength", options: .caseInsensitive) != nil }) else { return nil }
        return HTMLUtil.group(tag, #"maxlength=["']?(\d+)"#, options: [.caseInsensitive]).flatMap(Int.init)
    }

    /// 发布名里是否有独立的 Remux 段（规则见 ReleaseTitle）
    static func hasRemuxToken(_ title: String) -> Bool { ReleaseTitle.hasRemuxToken(title) }

    /// 按显式表整词改写（站点值表是历史快照时兜底用；默认表见 ReleaseTitle.defaultRemuxTokens）
    static func rewriteRemuxTitleTokens(_ title: String, _ table: [String: String]) -> String {
        ReleaseTitle.rewrite(title, tokens: table)
    }

    /// 提取发布名中的 ASCII 段：去开头 [组名] 前缀，再从首个 ASCII 字母/数字起截取。
    /// "[LuckPT].摇曳百合.第三季.Yuru.Yuri.S03.2015.1080p..-LuckAni" -> "Yuru.Yuri.S03.2015.1080p..-LuckAni"
    static func asciiReleaseName(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let bracketRe = try! NSRegularExpression(pattern: "^\\[[^\\]]{1,60}\\][.\\s]*")
        var guardCount = 0
        while guardCount < 3,
              let m = bracketRe.firstMatch(in: s, options: [], range: NSRange(s.startIndex..., in: s)) {
            s = String(s[Range(m.range, in: s)!.upperBound...])
            guardCount += 1
        }
        if let i = s.firstIndex(where: { $0.isASCII && ($0.isLetter || $0.isNumber) }) {
            s = String(s[i...])
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 点号换空格；版本号中的点保留：年份.分辨率（2015.1080p）与短版本号（2.0 / 5.1）
    /// "Yuru.Yuri.S03.2015.1080p.BluRay.Remux.AVC.LPCM.2.0-LuckAni" -> "Yuru Yuri S03 2015.1080p BluRay Remux AVC LPCM 2.0-LuckAni"
    static func prettyReleaseName(_ raw: String) -> String {
        var t = raw.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: "(?<!\\d)(\\d{4})\\.(\\d{3,4}p)", with: "$1\u{0}$2", options: .regularExpression)
        t = t.replacingOccurrences(of: "(?<![A-Za-z])([A-Za-z]{1,3})\\.(\\d{3})(?!\\d)", with: "$1\u{0}$2", options: .regularExpression)
        t = t.replacingOccurrences(of: "(?<!\\w)(\\d{1,2})\\.(\\d)(?!\\d)", with: "$1\u{0}$2", options: .regularExpression)
        t = t.replacingOccurrences(of: "\\.", with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: "\u{0}", with: ".", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 分类命中结果：提交值 + 所属下拉的 data-mode（新版 NexusPHP 质量下拉按 mode 索引）
    struct CategoryHit { let value: String; let mode: String? }

    /// 分类值解析：1) 静态 Int 表 2) 静态字符串表（影 站）3) 动态解析上传页 <select>（新站免配置）
    /// 4) ajax 动态分类（xingtan：type 下拉由 JS 异步生成）
    private func resolveCategory(_ info: ReleaseInfo, page: String) -> CategoryHit? {
        let kind = info.kind?.rawValue ?? "other"
        let profile = QualityTokens.catProfile(from: info.name, kind: info.kind)
        let shape = QualityTokens.releaseShape(from: info.name)
        let groups = HTMLUtil.selectGroups(page, name: categoryField)
        // 静态表：值需落在某个下拉选项里（多个 type 下拉时定位所属组）
        var staticValue: String?
        var matchedMap: [String: String] = [:]   // 命中「本分类/其他」这一档的表，供动画分流取相邻分类
        if let map = override?.categoryMap {
            if let profile, let v = map["\(kind)/\(profile)"] { staticValue = String(v) }
            // 形态键（anime/series、anime/movie）：站点没有动漫版块时按单片/整季分流
            if staticValue == nil, let v = map["\(kind)/\(shape)"] { staticValue = String(v) }
            if staticValue == nil, let v = map[kind] ?? map["other"] {
                staticValue = String(v)
                matchedMap = map.mapValues(String.init)
            }
        }
        if staticValue == nil, let map = override?.categoryStringMap {
            if let profile, let v = map["\(kind)/\(profile)"] { staticValue = v }
            if staticValue == nil, let v = map["\(kind)/\(shape)"] { staticValue = v }
            if staticValue == nil, let v = map[kind] ?? map["other"] {
                staticValue = v
                matchedMap = map
            }
        }
        // 静态表里 anime 只能填成和「其他」同一个值 = 这站没配动漫分区（观众、春天这类）：
        // 动画按形态落进 剧集/电影。单分区站（海棠、tccf：所有分类共用一个值）相邻分类的值
        // 也等于「其他」，条件不成立，仍留在原值。
        if kind == "anime", let otherValue = matchedMap["other"], staticValue == otherValue {
            for alt in Self.substituteKinds(for: kind, shape: shape) {
                if let v = matchedMap[alt], v != otherValue {
                    staticValue = v
                    break
                }
            }
        }
        if let v = staticValue {
            if let g = groups.first(where: { $0.options.contains(where: { $0.value == v }) }) {
                return CategoryHit(value: v, mode: g.mode)
            }
            return CategoryHit(value: v, mode: groups.first?.mode)
        }
        let shapeWords = Self.categoryShapeWords(info)
        // 动态关键词（跨全部 type 下拉）：文案与关键词都归一（小写/去空白/繁转简）后比较；
        // 本分类没命中时退回"其他/Misc"，别让 type 停在占位值 0（服务端报 Invalid category）
        func matchKeywords(_ kws: [String]) -> CategoryHit? {
            for g in groups {
                let opts = g.options.map { (value: $0.value, label: QualityTokens.normLabel($0.label)) }
                for kw in kws {
                    let nkw = QualityTokens.normLabel(kw)
                    guard !nkw.isEmpty else { continue }
                    let cands = opts.filter { $0.label.contains(nkw) }
                    if let hit = Self.bestCategoryOption(cands, keyword: nkw, prefer: shapeWords.prefer,
                                                         avoid: shapeWords.avoid, bonus: shapeWords.bonus) {
                        return CategoryHit(value: hit, mode: g.mode)
                    }
                }
            }
            return nil
        }
        // 动漫站点把剧场版/OVA 单列（蝴蝶 428=剧场OVA）：单片先按这些词找，再回到通用动漫词
        if kind == "anime", shape != "series",
           let hit = matchKeywords(["剧场版", "剧场", "ova", "电影版"]) { return hit }
        if let hit = matchKeywords(Self.kindKeywordsFor(kind, shape: shape)) { return hit }
        // 站点没有动漫分区（观众这类只有电影/剧集/纪录片的站）：动画按本身形态落进剧集/电影，
        // 不退到「其他」——动画是标签，不该决定分区
        if kind == "anime" {
            for alt in Self.substituteKinds(for: kind, shape: shape) {
                if let hit = matchKeywords(Self.kindKeywords.first { $0.0 == alt }?.1 ?? []) { return hit }
            }
        }
        if kind != "other", let hit = matchKeywords(Self.kindKeywords.first { $0.0 == "other" }!.1) {
            return hit
        }
        // 站点既没有本分类也没有「其他」（IT之家、凤凰没有纪录片版块）：按就近体裁退让，
        // 别让 type 停在占位 0（服务端报「你必须选择类型！」「Invalid category」）
        for alt in Self.kindSubstitutes[kind] ?? [] {
            if let hit = matchKeywords(Self.kindKeywords.first { $0.0 == alt }?.1 ?? []) { return hit }
        }
        // ajax 动态分类（页面无 type 下拉时）
        if groups.isEmpty, let modes = override?.ajaxCategoryModes {
            guard let topMode = modes[kind] ?? modes["other"] else { return nil }
            if let direct = override?.ajaxCategorySubMap?[kind] ?? override?.ajaxCategorySubMap?["other"] {
                return CategoryHit(value: String(direct), mode: String(topMode))
            }
            let path = override?.ajaxCategoryPath ?? "ajax.php"
            if let list = fetchAjaxCategories(path: path, mode: topMode) {
                if let kw = override?.ajaxCategoryKeywords?[kind] ?? override?.ajaxCategoryKeywords?["other"],
                   let hit = list.first(where: { $0.name.lowercased().contains(kw.lowercased()) }) {
                    return CategoryHit(value: hit.id, mode: String(topMode))
                }
                if let kws = Self.kindKeywords.first(where: { $0.0 == kind })?.1,
                   let hit = list.first(where: { n in kws.contains { n.name.lowercased().contains($0.lowercased()) } }) {
                    return CategoryHit(value: hit.id, mode: String(topMode))
                }
                if let first = list.first { return CategoryHit(value: first.id, mode: String(topMode)) }
            }
        }
        return nil
    }

    /// 站点把同一体裁再按形态细分（冬樱：动漫电影 / 动漫剧集分集 / 动漫剧集合集；
    /// 蝴蝶：完结动漫 / 连载动漫 / 剧场OVA）时的加分、减分词：单片落进「电影/剧场」，
    /// 连载落进「剧集/分集」，整季完结的偏向「合集/完结」而不是「连载」。
    /// 不能按选项先后碰运气（动画剧场版曾被选成「动漫剧集(分集)」）。
    static func categoryShapeWords(_ info: ReleaseInfo)
        -> (prefer: [String], avoid: [String], bonus: [String]) {
        let filmWords = ["电影", "影片", "剧场", "ova", "movie", "film"]
        let seriesWords = ["剧集", "电视剧", "连载", "分集", "series"]
        // 站点把同一体裁再按分辨率/来源分档（HDArea：Movie UHD-4K、Movies 1080p、
        // Movies WEB-DL…）：按发布实际的分辨率与介质加分，别的档减分。
        // 不减不行——站方常把 4K 档排第一个，1080p 的发布会被它白捡走。
        var shapePrefer: [String] = []
        var shapeAvoid: [String] = []
        let std = QualityTokens.standard(from: info.name) ?? ""
        switch std {
        case "2160p": shapePrefer += ["4k", "uhd", "2160"]
        case "8k": shapePrefer += ["8k", "4k", "uhd"]
        case "1080p", "1080i": shapePrefer += ["1080"]
        case "720p": shapePrefer += ["720"]
        case "sd": shapePrefer += ["sd", "dvd", "480", "576"]
        default: break
        }
        if !["2160p", "8k"].contains(std) { shapeAvoid += ["4k", "uhd", "2160", "8k"] }
        if !QualityTokens.normLabel(info.name).contains("3d") { shapeAvoid += ["3d"] }
        switch QualityTokens.medium(from: info.name, kind: info.kind, mediainfo: info.mediainfo,
                                              sourceMedium: info.sourceMedium) ?? "" {
        case "webdl", "webrip": shapePrefer += ["web", "流媒体"]
        case "hdtv": shapePrefer += ["hdtv", "电视"]
        case "remux": shapePrefer += ["remux"]
        case "bluray", "uhdbd", "uhdbd8k": shapePrefer += ["bluray", "蓝光"]
        case "dvd": shapePrefer += ["dvd"]
        default: break
        }
        guard QualityTokens.releaseShape(from: info.name) == "series" else {
            return (filmWords + shapePrefer, seriesWords + shapeAvoid, [])
        }
        let completed = QualityTokens.isCompletedRelease(info)
        return (seriesWords + ["合集"] + (completed ? ["完结", "完結"] : []) + shapePrefer,
                filmWords + (completed ? ["连载"] : []) + shapeAvoid,
                completed ? ["合集"] : ["分集"])
    }

    /// 站把动画按形态拆成两个分类（藏宝阁 404「动画」= 电影 / 单集，405「动漫」= 整季番剧）：
    /// 首选关键词要跟着发布形态换，否则通用顺序里排第一的「动漫」会把剧场版也抢走。
    static func kindKeywordsFor(_ kind: String, shape: String) -> [String] {
        guard kind == "anime", shape != "series",
              let base = kindKeywords.first(where: { $0.0 == kind })?.1 else {
            return kindKeywords.first { $0.0 == kind }?.1 ?? []
        }
        // 单片先看「动画」，站里没这一项再退回「动漫」及其余同义词
        return ["动画", "动漫"] + base.filter { $0 != "动画" && $0 != "动漫" }
    }

    /// 分类选项打分：关键词越靠前、选项越短，越像"就是这个分类"；
    /// 关键词前有否定词（"电影…(不含动漫)"）直接判负。PTtime 的 Movies 选项曾因此抢走动漫。
    static func bestCategoryOption(_ options: [(value: String, label: String)], keyword: String,
                                   prefer: [String] = [], avoid: [String] = [],
                                   bonus: [String] = []) -> String? {
        var best: (score: Int, value: String)?
        // 选项文案与关键词都过一遍 QualityMatcher.normalize：站方写法太杂
        // （"Blu-ray" / "BluRay" / "WEB-DL" / "UHD 4K"），只去空白的归一会漏掉带连字符的写法
        let needle = QualityMatcher.normalize(keyword)
        let preferWords = prefer.map { QualityMatcher.normalize($0) }.filter { !$0.isEmpty }
        let avoidWords = avoid.map { QualityMatcher.normalize($0) }.filter { !$0.isEmpty }
        let bonusWords = bonus.map { QualityMatcher.normalize($0) }.filter { !$0.isEmpty }
        for (i, o) in options.enumerated() {
            let l = QualityMatcher.normalize(o.label)
            guard let r = l.range(of: needle) else { continue }
            var score = 10 - min(i, 9)
            let pos = l.distance(from: l.startIndex, to: r.lowerBound)
            score += max(0, 8 - pos)
            let before = String(l[..<r.lowerBound])
            if before.contains("不含") || before.contains("除") || before.contains("非") || before.contains("无") {
                score -= 12
            }
            score -= min(l.count / 4, 6)
            if l == needle { score += 6 }
            // 命中越多加分越多：分类把体裁与分辨率/来源都写出来的那项才是正主
            // （HDArea 的 "Movies 1080p" 要盖过排第一的 "Movies Blu-ray"）
            let preferHits = preferWords.filter { l.contains($0) }.count
            if preferHits > 0 { score += 6 + min(preferHits - 1, 3) * 4 }
            if avoidWords.contains(where: { l.contains($0) }) { score -= 8 }
            if bonusWords.contains(where: { l.contains($0) }) { score += 3 }
            if best == nil || score > best!.score { best = (score, o.value) }
        }
        return best?.value
    }

    /// 拉取 ajax 动态分类（xingtan: POST action=getCategories&params[mode]=N&params[keyword]=）
    private func fetchAjaxCategories(path: String, mode: Int) -> [(id: String, name: String)]? {
        let url = site.url + path
        guard let res = try? client.postForm(url, fields: ["action": "getCategories", "params[mode]": String(mode), "params[keyword]": ""], referer: site.url) else { return nil }
        guard let obj = try? JSONSerialization.jsonObject(with: res.data) as? [String: Any],
              (obj["ret"] as? Int) == 0,
              let arr = obj["data"] as? [[String: Any]] else { return nil }
        return arr.compactMap { x in
            guard let id = x["id"] as? String, let name = x["name"] as? String else { return nil }
            return (id, name)
        }
    }

    /// 编码下拉里的 x264/x265 是压制器、不是视频格式：Remux 和转载都带不出编码器信息，
    /// 站点若同时提供「H.264/AVC」「HEVC」这类格式选项就用它（天空的 10=x264 曾因此选错）。
    static func codecFormatOption(_ options: [(value: String, label: String)],
                                  token: String, value: String) -> String? {
        let alias: [String: String] = ["avc": "x264", "hevc": "x265"]
        let formatKeys: [String: [String]] = ["avc": ["h264", "avc"], "hevc": ["h265", "hevc"]]
        guard let enc = alias[token], let keys = formatKeys[token] else { return nil }
        func norm(_ s: String) -> String { QualityMatcher.normalize(s) }
        // 只纠正"当前值确实写着压制器"的表，已经指向格式选项的配置不动
        guard let current = options.first(where: { $0.value == value }), norm(current.label).contains(enc) else {
            return nil
        }
        return options.first { o in
            let l = norm(o.label)
            return l != norm(current.label) && !l.contains(enc) && keys.contains(where: { l.contains($0) })
        }?.value
    }

    /// 「来源」下拉里声明发布归属的选项：官方/原创/自拍只有源站自己能声明，
    /// 转种既不能勾选，也不能在匹配不到介质时拿它们兜底
    static func isSourceOwnershipLabel(_ label: String) -> Bool {
        let n = QualityMatcher.normalize(QualityTokens.toSimplified(label))
        return ["官方", "官种", "原创", "自拍", "复活区", "official", "original",
                "selfshot", "selfrip", "selfprod"].contains(n)
    }

    /// 源介质下拉（tr_source 型：值依赖 medium+standard 组合，如 BD Remux 1080 vs UHD Remux 2160）
    private func applySourceSelect(_ info: ReleaseInfo, _ set: (String, String) -> Void) {
        guard let field = override?.sourceSelectField, let map = override?.sourceMap else { return }
        let medium = QualityTokens.medium(from: info.name, kind: info.kind)
        let standard = QualityTokens.standard(from: info.name)
        if let medium, let standard, let v = map["\(medium)/\(standard)"] { set(field, v); return }
        if let medium, let v = map[medium] { set(field, v) }
    }

    /// 类型 -> 分类选项关键词（顺序 = 优先级；命中任一即返回）
    /// 分类动态匹配的关键词：兼容中英混排与繁体文案（"Record Education/纪录教育"
    /// "Discovery(紀錄教育)""Documentaries"），关键词按优先级排列，先命中先取胜
    static let kindKeywords: [(String, [String])] = [
        ("anime", ["动漫", "动画", "卡通", "anime", "animation", "cartoon"]),
        ("documentary", ["纪录片", "纪录", "记录", "documentar", "discovery", "教育"]),
        ("music", ["音乐", "演唱会", "music", "hq audio", "audio"]),
        ("series", ["剧集", "电视剧", "影剧", "series", "tv"]),
        ("tvshow", ["综艺", "tv show", "show"]),
        ("movie", ["电影", "movie", "film"]),
        ("other", ["其他", "其它", "other", "misc"]),
    ]

    /// 站点没有该分类时的退让顺序：动画先看本身形态（整季→剧集，单片→电影），
    /// 其余体裁沿用固定顺序（纪录片最常见：多数中小站没有独立纪录片版块）
    static func substituteKinds(for kind: String, shape: String) -> [String] {
        guard kind == "anime" else { return kindSubstitutes[kind] ?? [] }
        return shape == "series" ? ["series", "movie", "tvshow"] : ["movie", "series", "tvshow"]
    }

    /// 站点没有该分类、也没有「其他」时的退让顺序（纪录片最常见：多数中小站没有独立纪录片版块）
    static let kindSubstitutes: [String: [String]] = [
        "documentary": ["movie", "series", "tvshow", "music"],
        "movie": ["series", "tvshow"],
        "series": ["tvshow", "movie"],
        "tvshow": ["series", "movie"],
        "anime": ["movie", "series", "tvshow"],
        "music": ["movie", "tvshow"],
        "other": ["movie", "series"],
    ]

    private func applyQualitySelects(_ info: ReleaseInfo, page: String, mode: String?, _ set: (String, String) -> Void) {
        let tokens: [String: String?] = [
            "medium": QualityTokens.medium(from: info.name, kind: info.kind, mediainfo: info.mediainfo,
                                           sourceMedium: info.sourceMedium),
            "codec": QualityTokens.codec(from: info.name, mediainfo: info.mediainfo),
            "audiocodec": QualityTokens.audio(from: info.name, mediainfo: info.mediainfo),
            "standard": QualityTokens.standard(from: info.name),
        ]
        // 动态填充：标准字段名（新版 NexusPHP 为 xxx_sel[mode] 数组式，旧版为裸 xxx_sel）
        func tok(_ k: String) -> String? { tokens[k].flatMap { $0 } }
        let standardToken = tok("standard")
        let mediumToken = tok("medium")
        let ctx = QualityMatcher.Context(
            isUHD: ["2160p", "8k"].contains(standardToken ?? ""),
            isDIY: QualityTokens.isDIYRelease(info),
            // 碟片发布（含 DVD/REMUX）：媒介下拉不许退到「压制/HDTV」
            isDisc: ["bluray", "uhdbd", "uhdbd8k", "remux", "dvd"].contains(mediumToken ?? ""),
            kindKeywords: Self.kindKeywords.first { $0.0 == (info.kind?.rawValue ?? "other") }?.1 ?? [],
            completed: QualityTokens.isCompletedRelease(info))
        // 显式表优先（个别站字段名/值特殊）
        if let selects = override?.qualitySelects {
            for (field, attr) in selects {
                guard let token = tokens[attr].flatMap({ $0 }) else { continue }
                let opts = HTMLUtil.selectGroups(page, name: field).first?.options ?? []
                var mapped: String?
                if let v = override?.qualityValueMaps?[attr]?[token] { mapped = String(v) }
                else if let v = override?.qualityStringMaps?[attr]?[token] { mapped = v }
                // 本站值表里没这个 token（彩虹岛的音频表没有 eac3）：改用动态选项匹配，
                // 按回退链选到次优项（E-AC3 → AC3），别让下拉停在「请选择」
                if mapped == nil, !opts.isEmpty,
                   let v = QualityMatcher.match(token: token, attr: attr, options: opts, ctx: ctx) {
                    mapped = v
                }
                guard let mapped else { continue }
                // 编码值表可能指向压制器（x264/x265）：站点另有格式选项时改用格式选项，
                // 值表是历史快照时也不会再选错
                if attr == "codec",
                   let better = Self.codecFormatOption(opts, token: token, value: mapped) {
                    set(field, better)
                // 值表写死了「Blu-ray」，而本站另有「Blu-ray/DIY」选项、这份发布又是 DIY：
                // 用动态匹配换到 DIY 那项（天空的 medium 表只有 1=Blu-ray）
                } else if attr == "medium", ctx.isDIY, !opts.isEmpty,
                          let v = QualityMatcher.match(token: token, attr: "medium", options: opts, ctx: ctx),
                          opts.first(where: { $0.value == v }).map({ QualityMatcher.normalize($0.label) })?
                              .contains("diy") == true {
                    set(field, v)
                } else {
                    set(field, mapped)
                }
            }
        }
        let dyn: [(base: String, attr: String, token: String?)] = [
            ("medium_sel", "medium", tok("medium")),
            ("codec_sel", "codec", tok("codec")),
            ("standard_sel", "standard", tok("standard")),
            ("audiocodec_sel", "audiocodec", tok("audiocodec")),
            ("source_sel", "medium", tok("medium")),
            // 处理下拉：烧包=处理方式(Remux/原盘/重编码)，麒麟=年份，蟹黄堡=地区
            ("processing_sel", "processing", tok("medium")),
            // 有些站有独立的「地区」下拉（HDVideo 新版主题 region_sel[4]）
            ("region_sel", "region", nil),
        ]
        let explicitFields = Set(override?.qualitySelects?.keys.sorted() ?? [])
        // 子下拉的数组后缀由上传页模板决定（HDVideo 新版主题写作 medium_sel[4]），不一定等于分类 ID：
        // 以页面里实际存在的名字为准，配置里的 mode 只用来决定优先级
        let presentNames = HTMLUtil.allGroups(page, "<select[^>]*name=[\"']([^\"']+)[\"']")
        func names(for base: String) -> [String] {
            var out: [String] = []
            if let m = mode, presentNames.contains("\(base)[\(m)]") { out.append("\(base)[\(m)]") }
            if presentNames.contains(base) { out.append(base) }
            out += presentNames.filter { $0.hasPrefix("\(base)[") && !out.contains($0) }.sorted()
            return out.filter { !explicitFields.contains($0) }
        }
        // Scene / P2P 二选一的来源下拉（吐鲁番）：转种来的都是 P2P 发布，别按 medium 兜底选到 Scene
        var sourceDecided: Set<String> = []
        for name in names(for: "source_sel") {
            guard let g = HTMLUtil.selectGroups(page, name: name).first else { continue }
            var hasScene = false, p2pValue: String?
            for o in g.options where o.value != "0" {
                let n = QualityMatcher.normalize(o.label)
                if n.contains("scene") || n.contains("0day") { hasScene = true }
                if p2pValue == nil, n.contains("p2p") || n.contains("non-scene") { p2pValue = o.value }
            }
            if hasScene, let v = p2pValue {
                set(name, v)
                // 定了就不再让下面按 medium 匹配：吐鲁番的 0DAY/Scene 排第一，
                // 兜底会把刚选好的 P2P/Non-Scene 顶回去（用户明确要求来源不勾 0day）
                sourceDecided.insert(name)
            }
        }
        for d in dyn {
            for name in names(for: d.base) {
                if sourceDecided.contains(name) { continue }
                var groups = HTMLUtil.selectGroups(page, name: name)
                guard !groups.isEmpty else { continue }
                var done = false
                // 不少站的来源/处理/地区下拉其实是地区表（熊猫/优堡/麒麟/咖啡/蟹黄堡/HDVideo）：先按产地取。
                // 简介没写产地时，只在确实是地区表的下拉里用推断值，别把国家名塞进媒介/来源那类下拉。
                let regionBase = ["source_sel", "processing_sel", "region_sel"].contains(d.base)
                let regionTable = regionBase && RegionMatch.looksLikeRegionTable(groups[0].options)
                let wantRegion = info.region.isEmpty
                    ? (regionTable ? RegionMatch.guess(info: info) : nil) ?? ""
                    : info.region
                if regionBase, !wantRegion.isEmpty,
                   let v = RegionMatch.option(forRegion: wantRegion, in: groups[0].options) {
                    set(name, v)
                    done = true
                }
                // 发布归属型来源表（官方/转载/原创…）先按「转载/转种」选：转来的种子
                // 既不是本站官种也不是本站原创，让首项兜底会勾成「官方」（彩虹岛的 1 就是官方）。
                // 介质型来源表（蟹黄堡/青蛙/烧包的 source_sel 实为媒介）不参与，仍按 medium 匹配。
                let ownsSource = groups[0].options.contains { Self.isSourceOwnershipLabel($0.label) }
                if !done, d.base == "source_sel", ownsSource {
                    if !QualityMatcher.hasMediumOption(groups[0].options),
                       let v = QualityMatcher.match(token: "reseed", attr: "source",
                                                    options: groups[0].options) {
                        set(name, v)
                        done = true
                    } else {
                        groups[0].options = groups[0].options
                            .filter { !Self.isSourceOwnershipLabel($0.label) }
                    }
                }
                // 组合式来源（烧包"动漫-完结"/"电影-Remux"）：先限定到本分类的子集
                if !done, d.base == "source_sel", !ctx.kindKeywords.isEmpty {
                    let subset = groups[0].options.filter { o in
                        let n = QualityMatcher.normalize(o.label)
                        return ctx.kindKeywords.contains { n.contains($0) }
                    }
                    if !subset.isEmpty { groups[0].options = subset }
                }
                // 来源表里的 0DAY/Scene：转种来的不是站内 0day 发布，兜底也不许勾它
                if !done, d.base == "source_sel" {
                    let noScene = groups[0].options.filter { o in
                        let n = QualityMatcher.normalize(o.label)
                        return !(n.contains("0day") || n.contains("scene"))
                    }
                    if !noScene.isEmpty { groups[0].options = noScene }
                }
                if !done, let token = d.token,
                   let v = QualityMatcher.match(token: token, attr: d.attr, options: groups[0].options, ctx: ctx) {
                    set(name, v)
                    done = true
                }
                // 个别站 codec 下拉实为年份（ggpt）：按发布名年份匹配
                if !done, d.attr == "codec",
                   let year = QualityTokens.year(from: info.name),
                   let v = QualityMatcher.matchYear(year, options: groups[0].options) {
                    set(name, v)
                    done = true
                }
                // 服务端把地区设成必填（HDVideo「上传失败！请选择地区」）：退到地区表里的「其他地区」
                if !done, regionTable, let v = RegionMatch.otherOption(groups[0].options) {
                    set(name, v)
                    done = true
                }
                if done { break }
            }
        }
        // 制作组/团队下拉：转种带来的发布组不是本站制作组，留在"请选择一项"会被服务端拒，选「其他」。
        // 「个人原创/self」是宣称自己做的，不能拿来兜底（时光的下拉里它就排在 Other 前面）
        if override?.teamOtherFallback != false && override?.teamField == nil {
            for base in ["team_sel", "team"] {
                for name in names(for: base) {
                    guard let g = HTMLUtil.selectGroups(page, name: name).first else { continue }
                    let hit = g.options.first { o in
                        guard o.value != "0" else { return false }
                        return QualityMatcher.isOtherLabel(QualityMatcher.normalize(o.label))
                    }
                    if let hit { set(name, hit.value); break }
                }
            }
        }
    }

    /// 季数/集数文本框（海胆等站对分集资源必填）：从发布名 SxxExx 取。
    /// 站点约定：季数 0 = 不区分季，集数 0 = 全季；多季/合集勾 collages。
    static func seasonEpisodeValues(_ info: ReleaseInfo, page: String) -> [(String, String)] {
        var out: [(String, String)] = []
        func has(_ name: String) -> Bool {
            page.contains("name=\"\(name)\"") || page.contains("name='\(name)'")
        }
        let n = info.name.lowercased()
        var season: Int?
        if has("season"), let g = HTMLUtil.group(n, #"s(\d{1,2})"#), let v = Int(g), v > 0 {
            season = v
            out.append(("season", String(v)))
        }
        if has("episode") {
            if let g = HTMLUtil.group(n, #"[^a-z]e\d{1,3}\s*-\s*e?(\d{1,3})"#) {
                out.append(("episode", g))
            } else if let g = HTMLUtil.group(n, #"[^a-z]e(\d{1,3})(?![a-z])"#), let v = Int(g), v > 0 {
                out.append(("episode", String(v)))
            } else if season != nil {
                out.append(("episode", "0"))   // 整季
            }
        }
        if has("collages"), season != nil,
           HTMLUtil.firstMatch(n, #"s\d{1,2}\s*-\s*s\d{1,2}"#) != nil {
            out.append(("collages", "1"))      // 多季合集
        }
        // 连载类分类（电视剧/综艺/动画/纪录片）的站把季/集当必填（海胆：缺了就拒），
        // 站点约定 0 = 不区分季 / 全季，推不出具体值时补 0 而不是不提交。
        if ["documentary", "series", "tvshow", "anime"].contains(info.kind?.rawValue ?? "") {
            if has("season"), !out.contains(where: { $0.0 == "season" }) { out.append(("season", "0")) }
            if has("episode"), !out.contains(where: { $0.0 == "episode" }) { out.append(("episode", "0")) }
        }
        return out
    }

    /// 必填「风格/题材」复选框组（HDVideo 的 style_sel[4][]）：选项文案就是题材词，
    /// 用源站「类别」行匹配；一个都不命中时退到组内中性选项（剧情 -> 其他），
    /// 否则整单会被「请至少选择一个风格」打回。
    static func styleGroupValues(_ info: ReleaseInfo, page: String) -> [(name: String, value: String)] {
        var groups: [String: [(value: String, label: String)]] = [:]
        var order: [String] = []
        for b in HTMLUtil.checkboxes(page) where b.name.hasSuffix("[]") && !b.label.isEmpty {
            if groups[b.name] == nil { order.append(b.name) }
            groups[b.name, default: []].append((b.value, b.label))
        }
        for name in order {
            guard let opts = groups[name], opts.count >= 3, styleRowLabel(page, group: name) else { continue }
            var picked: [(name: String, value: String)] = []
            for tag in QualityTokens.genreTags(info.genre) + QualityTokens.canonicalTags(info) {
                guard let keys = QualityTokens.tagTextMap.first(where: { $0.tag == tag })?.keywords else { continue }
                if let hit = opts.first(where: { o in
                    !picked.contains(where: { $0.value == o.value })
                        && keys.contains { QualityTokens.normLabel(o.label) == QualityTokens.normLabel($0) }
                }) {
                    picked.append((name, hit.value))
                }
                if picked.count >= 3 { break }
            }
            if picked.isEmpty {
                for kw in ["剧情", "其他", "其它"] {
                    if let hit = opts.first(where: { QualityTokens.normLabel($0.label) == QualityTokens.normLabel(kw) }) {
                        picked.append((name, hit.value))
                        break
                    }
                }
            }
            if !picked.isEmpty { return picked }
        }
        return []
    }

    /// 复选框组所在行的标题是否为「风格/题材」（只看组内首个控件前紧邻的文案，避免命中页面其它说明）
    static func styleRowLabel(_ page: String, group: String) -> Bool {
        guard let at = page.range(of: "name=\"\(group)\"") ?? page.range(of: "name='\(group)'") else {
            return false
        }
        var head = String(page[page.startIndex..<at.lowerBound].suffix(400))
        // 切到最后一个小括号前：组名所在的半截 <input … 不是行标签的一部分
        if let lt = head.lastIndex(of: "<") { head = String(head[..<lt]) }
        let text = HTMLUtil.stripTags(HTMLUtil.decodeEntities(head))
            .replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)
        let tail = String(text.suffix(12))
        return tail.contains("风格") || tail.contains("题材")
    }

    /// 源页 MediaInfo/BDInfo 块：依次尝试 <pre>、引用框 fieldset、code/tech 容器、textarea。
    /// 返回纯文本与命中的原始 HTML（调用方据此从简介里剔除）。
    static func mediaInfoBlock(in html: String) -> (text: String, html: String)? {
        // <pre> 里的连续空格是排版，其它块里的 &nbsp; 缩进要压掉
        // 末项：TTG 的引用表（<table class=main border=1 …><td style='border: 1px black dotted'>），
        // 连同它前面那行 <p class=sub><b>Quote:</b></p> 标题一起匹配，剔除时不留光杆标题
        let patterns = ["<pre[^>]*>.*?</pre>", "<fieldset[^>]*>.*?</fieldset>",
                        "<(?:div|td)[^>]*class=[\"'][^\"']*(?:code|tech|media)[^\"']*\"'[^>]*>.*?</(?:div|td)>",
                        "<textarea[^>]*>.*?</textarea>",
                        "(?:<p[^>]*class=[\"']?sub[\"']?[^>]*>.*?</p>\\s*)?<table[^>]*>\\s*<tr>\\s*<td[^>]*border:[^>]*dotted[^>]*>.*?</td>\\s*</tr>\\s*</table>"]
        for (i, p) in patterns.enumerated() {
            for block in HTMLUtil.allMatches(html, p, options: [.dotMatchesLineSeparators, .caseInsensitive]) {
                var t = blockPlainText(block)
                if i > 0 {
                    t = t.replacingOccurrences(of: "[ \\t]{2,}", with: " ", options: .regularExpression)
                }
                t = t.replacingOccurrences(of: "\r\n", with: "\n", options: [])
                    .replacingOccurrences(of: "\r", with: "\n", options: [])
                    .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                // 非 <pre> 块可能是整段简介：要求它"大部分行都是键值对"才算 MediaInfo
                if isMediaInfoText(t, strict: i > 0) { return (t, block) }
            }
        }
        return nil
    }

    /// 去掉引用表的标题段（TTG 的 <p class=sub><b>Quote:</b></p>）。
    /// 只删内容为空或就是 "Quote:/引用:/代码:" 的段落——别的站点的 <p class=sub> 常装真实内容
    static func dropQuoteLabels(_ html: String) -> String {
        HTMLUtil.replaceMatches(html, "<p[^>]*class=[\"']?sub[\"']?[^>]*>.*?</p>",
                                options: [.caseInsensitive, .dotMatchesLineSeparators]) { m in
            guard let r = Range(m.range, in: html) else { return "" }
            let text = HTMLUtil.stripTags(String(html[r]))
                .replacingOccurrences(of: "\u{00a0}", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty
                || text.range(of: #"^(?:Quote|引用|代码)\s*:?"#,
                              options: [.regularExpression, .caseInsensitive]) != nil { return "" }
            return String(html[r])
        }
    }

    /// 块内 HTML -> 纯文本：<br> 与随后的换行算一个换行（否则源页 "<br />\n" 会变成空行翻倍），
    /// 引用框的 <legend>（"引用"/"代码"）与 TTG 的 "Quote:" 标题段不是内容，直接丢掉
    static func blockPlainText(_ block: String) -> String {
        var t = Self.dropQuoteLabels(block)
        t = t.replacingOccurrences(of: "(?s)<legend[^>]*>.*?</legend>", with: "",
                                   options: [.regularExpression, .caseInsensitive])
        t = HTMLUtil.replaceMatches(t, "<br\\s*/?>[ \\t]*(?:\\r?\\n)?", options: [.caseInsensitive]) { _ in "\n" }
        t = t.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        return HTMLUtil.decodeEntities(t)
    }

    /// MediaInfo/BDInfo 特征判定；strict 模式（简介内的引用块等）额外要求足够多的 "键 : 值" 行，
    /// 避免把整段简介当 MediaInfo 摘走
    static func isMediaInfoText(_ t: String, strict: Bool = false) -> Bool {
        let n = t.lowercased()
        // MediaInfo（Unique ID / Complete name）与 BDInfo（DISC INFO / PLAYLIST REPORT）两套特征
        let marker = ["unique id", "disc title", "disc info", "disc label", "disc size",
                      "complete name", "completename", "playlist report", "bdinfo"]
            .contains { n.contains($0) } || (n.contains("format") && n.contains("duration"))
        guard marker else { return false }
        guard strict else { return true }
        let re = try! NSRegularExpression(pattern: "^\\s*[A-Za-z][A-Za-z0-9 ()/.#_-]{1,40}\\s*[:：]\\s*\\S")
        let lines = t.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let fieldLines = lines.filter {
            re.firstMatch(in: $0, options: [], range: NSRange($0.startIndex..., in: $0)) != nil
        }
        return lines.count >= 8 && fieldLines.count >= 6
    }

    /// 简介中全部图片 URL（文档顺序、去重）：锚包图取 href 原图，其余取 img src
    static func allImageURLs(from descrHTML: String, base: URL) -> [String] {
        imageURLs(from: descrHTML, base: base).map(\.url)
    }

    /// 简介里的图片直链 + 它在 HTML 中的位置（海报判定要看图片排在资料表前还是后）；
    /// 同一张图只留第一处
    static func imageURLs(from descrHTML: String, base: URL) -> [(url: String, offset: Int)] {
        var out: [(url: String, offset: Int)] = []
        var seen = Set<String>()
        let re = try! NSRegularExpression(
            pattern: "<a[^>]*href=[\"']([^\"']+)[\"'][^>]*>\\s*<img[^>]*>|<img[^>]*src=[\"']([^\"']+)[\"']",
            options: [.caseInsensitive])
        for m in re.matches(in: descrHTML, options: [], range: NSRange(descrHTML.startIndex..., in: descrHTML)) {
            let u: String
            if m.numberOfRanges > 1, m.range(at: 1).location != NSNotFound,
               let r = Range(m.range(at: 1), in: descrHTML) {
                u = HTMLUtil.resolveURL(HTMLUtil.decodeEntities(String(descrHTML[r])), against: base)
            } else if m.numberOfRanges > 2, m.range(at: 2).location != NSNotFound,
               let r = Range(m.range(at: 2), in: descrHTML) {
                u = HTMLUtil.resolveURL(HTMLUtil.decodeEntities(String(descrHTML[r])), against: base)
            } else { continue }
            guard Self.isImageURL(u), seen.insert(u).inserted,
                  let r = Range(m.range, in: descrHTML) else { continue }
            out.append((u, descrHTML.distance(from: descrHTML.startIndex, to: r.lowerBound)))
        }
        return out
    }

    /// 海报图：优先取专用海报 div（新版主题 torrent-detail-poster）内 img，其次简介首图
    /// 页面是否是登录页（NexusPHP 会话失效后详情页会 302 到 login 表单）
    static func isLoginPage(_ html: String) -> Bool {
        let head = String(html.prefix(6000)).lowercased()
        if HTMLUtil.group(html, "<title>[^<]*(?:登录|login)") != nil { return true }
        return head.contains("action=[\"']takelogin.php") || head.contains("action='takelogin.php")
    }

    /// pt-gen 生成的豆瓣资料块的特征字：简介里出现其中之一，就认为那里是资料表的开头
    static let doubanInfoMarkers = ["◎", "豆瓣链接", "豆瓣简介", "imdb链接", "imdb 链接",
                                    "douban.com/subject", "themoviedb.org"]

    /// 简介里 pt-gen/豆瓣资料块的起始位置（取最早出现的特征字；没有返回 nil）
    static func doubanInfoBlockStart(in html: String) -> Int? {
        var best: Int?
        for marker in doubanInfoMarkers {
            guard let r = html.range(of: marker, options: .caseInsensitive) else { continue }
            let off = html.distance(from: html.startIndex, to: r.lowerBound)
            if best == nil || off < best! { best = off }
        }
        return best
    }

    /// 封面海报图（可能不止一张：海报 + 背板）：
    /// 1) pt-gen/豆瓣资料块上面的图片一律算封面——pt-gen 排版固定把海报放在资料表之前；
    /// 2) 认不出资料块时，认 class 含 poster/cover 的容器，或链接写着 poster/cover/封面。
    /// 都认不出返回空数组，由调用方决定要不要拿首图兜底。
    static func posterURLs(from descrHTML: String, base: String) -> [String] {
        guard let baseU = URL(string: base) else { return [] }
        let images = imageURLs(from: descrHTML, base: baseU)
        if let marker = doubanInfoBlockStart(in: descrHTML) {
            let above = images.filter { $0.offset < marker }.map(\.url)
            if !above.isEmpty { return above }
        }
        let divRe = try! NSRegularExpression(
            pattern: "<(?:div|figure|td|li)[^>]*class=[\"'][^\"']*(?:poster|cover)[^\"']*[\"'][^>]*>(.*?)</(?:div|figure|td|li)>",
            options: [.caseInsensitive, .dotMatchesLineSeparators])
        if let m = divRe.firstMatch(in: descrHTML, options: [], range: NSRange(descrHTML.startIndex..., in: descrHTML)),
           m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: descrHTML) {
            if let src = HTMLUtil.group(String(descrHTML[r]), "<img[^>]*src=[\"']([^\"']+)[\"']", group: 1,
                                        options: [.caseInsensitive]) {
                let u = HTMLUtil.resolveURL(HTMLUtil.decodeEntities(src), against: baseU)
                if Self.isImageURL(u) { return [u] }
            }
        }
        return images.compactMap { img in
            let n = img.url.lowercased()
            return (n.contains("poster") || n.contains("cover") || n.contains("封面")) ? img.url : nil
        }
    }

    /// 海报图：认得出的优先，认不出按 PT 简介惯例把首图当封面
    static func posterURL(from descrHTML: String, base: String) -> String? {
        if let p = posterURLs(from: descrHTML, base: base).first { return p }
        guard let baseU = URL(string: base) else { return nil }
        return allImageURLs(from: descrHTML, base: baseU).first
    }

    /// 截图直链 = 简介全部图片去掉海报（每行一个提交给截图字段）
    static func screenshotURLs(from descrHTML: String, base: String) -> [String] {
        guard let baseU = URL(string: base) else { return [] }
        let all = allImageURLs(from: descrHTML, base: baseU)
        let posters = Set(posterURLs(from: descrHTML, base: base))
        if !posters.isEmpty { return all.filter { !posters.contains($0) } }
        guard let poster = all.first else { return all }
        return all.filter { $0 != poster }
    }

    /// bbcode 目标站简介 HTML 预清洗：
    /// 1) fieldset 引用框内部首尾的 <br>/空白（源页排版用）去掉；
    /// 2) 海报 div：存在同图独立 <img> 时整块去掉，否则保留 div 内 img；
    /// 3) 有独立截图字段时去掉截图 <img>（海报图保留在简介里）；
    /// 4) 同一海报图只保留第一处
    static func preprocessDescription(_ html: String, base: String, dropScreenshots: Bool) -> String {
        guard URL(string: base) != nil else { return html }
        var s = html
        s = HTMLUtil.replaceMatches(s, "<fieldset[^>]*>(.*?)</fieldset>",
                                    options: [.caseInsensitive, .dotMatchesLineSeparators]) { m in
            guard m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: s) else {
                return String(s[Range(m.range, in: s)!])
            }
            var inner = String(s[r])
            inner = inner.replacingOccurrences(of: "<legend>.*?</legend>", with: "",
                                               options: [.regularExpression, .caseInsensitive])
            inner = inner.replacingOccurrences(of: "^(?:\\s|<br\\s*/?>)+", with: "", options: .regularExpression)
            inner = inner.replacingOccurrences(of: "(?:\\s*<br\\s*/?>)*\\s*$", with: "", options: .regularExpression)
            return "<fieldset>" + inner + "</fieldset>"
        }
        if let poster = posterURL(from: html, base: base) {
            let divRe = try! NSRegularExpression(
                pattern: "<div[^>]*class=[\"'][^\"']*poster[^\"']*[\"'][^>]*>(.*?)</div>",
                options: [.caseInsensitive, .dotMatchesLineSeparators])
            let standaloneRe = try! NSRegularExpression(
                pattern: "<img[^>]*src=[\"']" + NSRegularExpression.escapedPattern(for: poster) + "[\"']",
                options: [.caseInsensitive])
            if let divM = divRe.firstMatch(in: s, options: [], range: NSRange(s.startIndex..., in: s)),
               let range = Range(divM.range, in: s) {
                let before = String(s[..<range.lowerBound])
                let after = String(s[range.upperBound...])
                let beforeR = NSRange(before.startIndex..., in: before)
                let afterR = NSRange(after.startIndex..., in: after)
                if standaloneRe.firstMatch(in: before, options: [], range: beforeR) != nil
                    || standaloneRe.firstMatch(in: after, options: [], range: afterR) != nil {
                    s.removeSubrange(range)   // 独立海报图存在：整块去掉海报 div
                } else if divM.numberOfRanges > 1, let innerR = Range(divM.range(at: 1), in: s) {
                    s.replaceSubrange(range, with: String(s[innerR]))   // 无独立图：保留 div 内 img
                }
            }
            if dropScreenshots {
                for u in screenshotURLs(from: html, base: base) {
                    let pat = "<img[^>]*src=[\"']" + NSRegularExpression.escapedPattern(for: u) + "[\"'][^>]*/?>"
                    s = s.replacingOccurrences(of: pat, with: "", options: .regularExpression)
                }
            }
            // 海报图去重：只保留第一处
            let posterRe = try! NSRegularExpression(
                pattern: "<img[^>]*src=[\"']" + NSRegularExpression.escapedPattern(for: poster) + "[\"'][^>]*/?>",
                options: [.caseInsensitive])
            let ranges = posterRe.matches(in: s, options: [], range: NSRange(s.startIndex..., in: s))
                .compactMap { Range($0.range, in: s) }
            for r in ranges.dropFirst().reversed() { s.removeSubrange(r) }
        }
        return s
    }

    /// cmct / 劳改所等站的「附加信息 / 其它信息」内容，见 SiteRegistry.reseedSourceText
    func reseedSourceText(_ info: ReleaseInfo) -> String { SiteRegistry.reseedSourceText(for: info) }

    /// 源简介里的引用块正文（fieldset / blockquote）转纯文本，供「附加信息」区块使用。
    /// MediaInfo/BDInfo 引用框跳过——那是技术信息，目标站有独立输入框。
    static func sourceQuoteBlocks(_ descrHTML: String) -> [String] {
        var out: [String] = []
        for pattern in ["<fieldset[^>]*>(.*?)</fieldset>", "<blockquote[^>]*>(.*?)</blockquote>"] {
            for inner in HTMLUtil.allGroups(descrHTML, pattern, group: 1,
                                           options: [.caseInsensitive, .dotMatchesLineSeparators]) {
                let text = quoteBlockText(inner)
                if !text.isEmpty, !out.contains(text) { out.append(text) }
            }
        }
        return out
    }

    /// 引用块 HTML -> 纯文本：去 legend/标签、<br> 转换行、压掉空行；MediaInfo 框与简介正文跳过
    static func quoteBlockText(_ html: String) -> String {
        var s = html
        s = s.replacingOccurrences(of: "<legend[\\s\\S]*?</legend>", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "<(?:br|/p|/div|/li|/tr)[^>]*>", with: "\n", options: .regularExpression)
        let text = HTMLUtil.decodeEntities(HTMLUtil.stripTags(s))
            .replacingOccurrences(of: "\u{00a0}", with: " ")
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let joined = lines.joined(separator: "\n")
        guard joined.count >= 8, joined.count <= 2000, !joined.contains("◎译　　名"),
              !isMediainfoQuote(joined) else { return "" }
        return joined
    }

    /// 引用框是否是 MediaInfo/BDInfo（成行的「键 : 值」结构）
    static func isMediainfoQuote(_ text: String) -> Bool {
        let lines = text.components(separatedBy: "\n")
        guard lines.count >= 5 else { return false }
        let kv = lines.filter { $0.range(of: #"^\s*[A-Za-z][A-Za-z0-9 /()]{1,25}:"#, options: .regularExpression) != nil }
        return kv.count >= max(3, lines.count / 2)
    }


    static func isImageURL(_ s: String) -> Bool {
        // 扩展名单独取（deletingPathExtension 会把后缀去掉，拿它比 .jpg 永远不中）
        let ext = ((URL(string: s)?.pathExtension.isEmpty == false
                    ? URL(string: s)!.pathExtension : (s as NSString).pathExtension)).lowercased()
        return ["jpg", "jpeg", "png", "webp", "gif", "avif"].contains(ext)
            || s.lowercased().contains("pic/") || s.lowercased().contains("image")
    }

    /// 简介按目标站格式生成：bbcode（中文站默认）或 html。
    /// embedMediainfo = false 时 MediaInfo 已单独提交（独立文本域），简介不再内嵌
    private func buildDescription(_ info: ReleaseInfo, embedMediainfo: Bool = true) -> String {
        let format = override?.descrFormat ?? "bbcode"
        guard format == "bbcode" else {
            return cleanDescription(info.descr, sourceHost: site.url)
        }
        let html = Self.preprocessDescription(info.descr, base: site.url,
                                              dropScreenshots: override?.screenshotField != nil)
        var out = BBCode.fromHTML(html, base: URL(string: site.url))
        if embedMediainfo {
            out = BBCode.insertMediainfo(out, mediainfo: info.mediainfo,
                                         tag: override?.mediainfoTag ?? "quote",
                                         bdinfoTag: override?.bdinfoTag)
        }
        return out
    }

    private func canonicalTags(_ info: ReleaseInfo) -> [String] { QualityTokens.canonicalTags(info) }

    /// 简介最前面的转种来源：只认「批量转种」页手填的源站引用（可选项），
    /// 再加上个别站点配置要求的纯文本一行（如织梦）。源站是官种不再自动加
    /// 「转载自X，感谢发布者」引用块——转载种是否注明来源由用户决定，
    /// 也避免和源简介自带的引用块叠成两段。
    private func withSourcePrefix(_ text: String, _ info: ReleaseInfo) -> String {
        let line = "转载自\(sourceLabel(info))，感谢发布者。"
        let isHTML = (override?.descrFormat ?? "bbcode") == "html"
        if !info.extraQuoteText.isEmpty {
            if !isHTML, let merged = Self.mergeIntoLeadingQuote(source: info.extraQuoteText, text: text) {
                return merged
            }
            return (isHTML ? info.extraQuoteHTML : info.extraQuoteBBCode) + text
        }
        var out = text
        if override?.descrSourcePrefix == true {
            out = Self.mergeIntoLeadingQuote(source: line, text: text) ?? (line + "\n" + out)
        }
        // 源页没解析出简介（版式特殊/页面异常）时兜一句：目标站几乎都把简介设成必填，
        // 空着会让整批目标站一起回「你必须填写简介！」
        if out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { out = Self.fallbackDescr(info) }
        return out
    }

    /// 源简介最上面就是制作引用（「原盘来自…」「字幕来自…」这类）时，把转种来源并到同一个
    /// 引用块的第一行：织梦按「转载资源请在简介中声明来源」审核，两段并列的引用块会被判成没声明。
    /// MediaInfo/BDInfo 引用块不并（那是技术参数），已经声明过来源的也不重复插。
    static func mergeIntoLeadingQuote(source: String, text: String) -> String? {
        let head = text.drop(while: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" })
        guard let open = head.range(of: "[quote]", options: .caseInsensitive),
              open.lowerBound == head.startIndex,
              let close = head.range(of: "[/quote]", options: .caseInsensitive,
                                     range: open.upperBound..<head.endIndex) else { return nil }
        let inner = String(head[open.upperBound..<close.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !inner.isEmpty, !isMediainfoQuote(inner), !isMediaInfoText(inner) else { return nil }
        let lower = inner.lowercased()
        if ["转载自", "转载", "転載", "来源", "出处", "source:", "courtesy of"]
            .contains(where: { lower.contains($0) }) { return nil }
        let lead = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lead.isEmpty else { return nil }
        let openTag = String(head[open.lowerBound..<open.upperBound])
        let closeTag = String(head[close.lowerBound..<close.upperBound])
        return openTag + "\n" + lead + "\n" + inner + "\n" + closeTag + String(head[close.upperBound...])
    }

    /// 简介兜底文本
    static func fallbackDescr(_ info: ReleaseInfo) -> String {
        let who = info.sourceName.isEmpty ? info.siteID : info.sourceName
        return "转载自\(who)，感谢发布者。\n源站链接：\(info.detailURL)"
    }

    /// 转种来源里的源站名（解析时已按源站 overrides.sourceLabel 归一，如 LuckPT）
    private func sourceLabel(_ info: ReleaseInfo) -> String {
        info.sourceName.isEmpty ? info.siteID : info.sourceName
    }

    /// 上传表单的 action（城市把种子文件 POST 到独立上传域名，必须按页面 action 提交）
    /// 页面里是否有真正的发种表单（能传种子文件的那种；页头捐赠、搜索这类小表单不算）
    static func hasUploadForm(_ page: String) -> Bool {
        let lower = page.lowercased()
        return lower.contains("type=\"file\"") || lower.contains("type='file'")
            || lower.contains("enctype=\"multipart/form-data\"")
            || lower.contains("enctype='multipart/form-data'")
    }

    static func formActionURL(_ page: String) -> String? {
        guard let form = HTMLUtil.group(page, "<form[^>]*enctype=[\"']multipart/form-data[\"'][^>]*>",
                                       group: 0, options: [.caseInsensitive]),
              let action = HTMLUtil.group(form, "action=[\"']([^\"']*)[\"']"),
              action.lowercased().hasPrefix("http") else { return nil }
        return action
    }

    /// 豆瓣字段自动识别：行标签含"豆瓣"的文本框；没有则退回 pt_gen（PT-Gen 框按惯例填豆瓣链接）
    static func autoDoubanField(_ page: String) -> String? {
        let pattern = "<tr[^>]*>\\s*<td[^>]*>[^<]*豆瓣[^<]*</td>\\s*<td[^>]*>(.*?)</td>"
        if let cell = HTMLUtil.group(page, pattern, group: 1,
                                     options: [.caseInsensitive, .dotMatchesLineSeparators]),
           let name = HTMLUtil.group(cell, "<input[^>]*name=[\"']([^\"']+)[\"']") {
            return name
        }
        if HTMLUtil.group(page, "<input[^>]*name=[\"'](pt_gen)[\"']") != nil { return "pt_gen" }
        return nil
    }

    /// 表单里"能填值"的控件名（input/textarea/select；BBCode 工具条里的
    /// type=button/submit/image/reset 不算，学校上传页就有个 name='url' 的加链接按钮）
    static func formControlNames(_ page: String) -> Set<String> {
        var out = Set<String>()
        for tag in HTMLUtil.allMatches(page, #"<(?:input|textarea|select)\b[^>]*>"#, options: [.caseInsensitive]) {
            guard let n = HTMLUtil.group(tag, "name=[\"']([^\"']+)[\"']") else { continue }
            let type = (HTMLUtil.group(tag, "type=[\"']([^\"']+)[\"']") ?? "text").lowercased()
            if ["button", "submit", "image", "reset"].contains(type) { continue }
            out.insert(n)
        }
        return out
    }

    /// 上传表单里是否存在该名字的控件（可填值控件，精确同名）
    static func formHasField(_ page: String, _ name: String) -> Bool {
        formControlNames(page).contains(name)
    }

    /// TMDB 输入框自动识别（名字为 tmdb / tmdb_url / tmdb_id 之一，大小写不敏感）
    static func autoTMDBField(_ page: String) -> String? {
        let names = Set(formControlNames(page).map { $0.lowercased() })
        for want in ["tmdb_url", "tmdburl", "tmdb_id", "tmdbid", "tmdb"] where names.contains(want) {
            return want
        }
        return nil
    }

    /// 自动识别出的豆瓣字段：名字像 ID 的填裸 ID，其余（含 pt_gen）填完整链接
    static func defaultDoubanTemplate(_ field: String) -> String {
        let f = field.lowercased()
        if f == "douban_id" || f == "doubanid" || f.hasSuffix("_id") { return "{douban}" }
        return "https://movie.douban.com/subject/{douban}/"
    }

    /// 动态标签：解析页面复选框，按文案匹配规范标签后提交（新站免逐站配置）。
    /// excluding 传入已由 tagMap / tagCheckboxes / tagSelectFields 处理过的规范标签，避免同一标签重复提交。
    /// 字段名含 tag/chinese/exclusive 的按"文案包含关键词"匹配；其余字段名（如 pterclub 的
    /// zhongzi/jinzhuan 拼音命名）只接受文案与关键词完全一致，避免误勾表单里其它复选框。
    private func dynamicTagValues(_ info: ReleaseInfo, page: String,
                                  excluding: Set<String> = [],
                                  extraTags: [String] = []) -> [(name: String, value: String)] {
        func nameGated(_ n: String) -> Bool {
            let base = n.replacingOccurrences(of: #"[\d]+"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "")
            return base.contains("tag") || base == "chinese" || base == "exclusive"
        }
        func norm(_ s: String) -> String {
            s.lowercased().replacingOccurrences(of: "[\\s　]+", with: "", options: .regularExpression)
        }
        let boxes = HTMLUtil.checkboxes(page).filter { !$0.label.isEmpty }
        var tags = canonicalTags(info)
        for t in extraTags where !tags.contains(t) { tags.append(t) }
        var out: [(name: String, value: String)] = []
        var claimed: Set<String> = []
        for (tag, keywords) in QualityTokens.tagTextMap {
            guard tags.contains(tag), !excluding.contains(tag) else { continue }
            let keys = keywords.map(norm)
            func claimedBox(_ b: (name: String, value: String, label: String)) -> Bool {
                claimed.contains("\(b.name)\u{1}\(b.value)")
            }
            let hit = boxes.first { !claimedBox($0) && keys.contains(norm($0.label)) }
                ?? boxes.first { box in
                    if claimedBox(box) || !nameGated(box.name) { return false }
                    // 并列文案（"原盘或ISO"）语义不唯一，只有完全一致才算命中
                    if box.label.contains("或") { return false }
                    // 「高分国剧」这种带限定词的选项：这份发布自己得满足限定词才敢勾
                    return keys.contains(where: { key in
                        norm(box.label).contains(key)
                            && QualityTokens.qualifiedLabelAllowed(info, keyword: key, label: box.label)
                    })
                }
            guard let h = hit else { continue }
            claimed.insert("\(h.name)\u{1}\(h.value)")
            if !out.contains(where: { $0.name == h.name && $0.value == h.value }) {
                out.append((h.name, h.value))
            }
        }
        return out
    }

    /// 种子名末尾的发布组名（最后一个 "-" 之后），取不到给 Unknown
    static func releaseGroup(_ name: String) -> String {
        guard let dash = name.lastIndex(of: "-") else { return "Unknown" }
        let g = String(name[name.index(after: dash)...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return g.isEmpty || g.count > 40 ? "Unknown" : g
    }

    /// 制作组：种子名最后一个 "-" 后的发布组名匹配 teamPatterns；未收录 -> teamOtherValue
    private func resolveTeam(_ info: ReleaseInfo) -> Int? {
        guard let ov = override, ov.teamField != nil else { return nil }
        return Self.teamValue(releaseName: info.name, patterns: ov.teamPatterns, other: ov.teamOtherValue)
    }

    /// 发布组 -> 本站制作组选项值。先按同名精确匹配，再退到前/后缀（"HDSWEB" 归 HDS 系）；
    /// 不做子串匹配——"LuckAni" 里含 "KAN"，CHDBits 的转种曾被错勾成 KAN 制作组。
    static func teamValue(releaseName: String, patterns: [String: Int]?, other: Int?) -> Int? {
        var group = releaseName
        if let i = group.lastIndex(of: "-") {
            group = String(group[group.index(after: i)...])
        }
        group = group.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !group.isEmpty else { return other }
        let ordered = (patterns ?? [:]).sorted { $0.key.count > $1.key.count }
        if let hit = ordered.first(where: { $0.key.uppercased() == group }) { return hit.value }
        if let hit = ordered.first(where: {
            let k = $0.key.uppercased()
            return k.count >= 3 && (group.hasPrefix(k) || group.hasSuffix(k))
        }) { return hit.value }
        return other
    }

    /// 构建上传表单字段（业务字段覆盖同名 hidden；标签字段同名多次追加在末尾）
    func buildUploadFields(_ info: ReleaseInfo, page: String) -> [HTTPClient.MultipartField] {
        // 抓取所有 hidden 字段（含 passkey/n_id 等站点 token）
        var fields: [HTTPClient.MultipartField] = []
        let hiddenRe = try! NSRegularExpression(
            pattern: "<input[^>]*type=[\"']hidden[\"'][^>]*>",
            options: [.caseInsensitive])
        let range = NSRange(page.startIndex..., in: page)
        for m in hiddenRe.matches(in: page, options: [], range: range) {
            let tag = String(page[Range(m.range, in: page)!])
            guard tag.contains("type=\"hidden\"") || tag.contains("type='hidden'") else { continue }
            guard let name = HTMLUtil.group(tag, "name=[\"']([^\"']+)[\"']", group: 1) else { continue }
            let value = HTMLUtil.group(tag, "value=[\"']([^\"']*)[\"']", group: 1) ?? ""
            fields.append(.init(name, value))
        }
        // 表单内所有 <select> 的默认值（selected 项，无则首项）一并提交，模拟浏览器；
        // 部分站（TTG 等）把 anonymity/nodistr 等下拉设为必填，缺省会直接拒收
        let selectRe = try! NSRegularExpression(
            pattern: "<select[^>]*name=[\"']([^\"']+)[\"'][^>]*>(.*?)</select>",
            options: [.caseInsensitive, .dotMatchesLineSeparators])
        for m in selectRe.matches(in: page, options: [], range: range) {
            let name = String(page[Range(m.range(at: 1), in: page)!])
            if fields.contains(where: { $0.name == name }) { continue }   // hidden/业务字段已设置的优先
            if name.contains("[") { continue }   // mode 型字段（medium_sel[4] 等）由质量下拉逻辑按分类模式处理
            let body = String(page[Range(m.range(at: 2), in: page)!])
            let optRe = try! NSRegularExpression(pattern: "<option[^>]*>", options: [.caseInsensitive])
            var first: String?
            var selected: String?
            for om in optRe.matches(in: body, options: [], range: NSRange(body.startIndex..., in: body)) {
                let tag = String(body[Range(om.range, in: body)!])
                let v = HTMLUtil.group(tag, "value=[\"']([^\"']*)[\"']", group: 1) ?? ""
                if first == nil { first = v }
                if tag.contains("selected") { selected = v; break }
            }
            fields.append(.init(name, selected ?? first ?? ""))
        }
        func setField(_ name: String, _ value: String) {
            fields.removeAll { $0.name == name }
            fields.append(.init(name, value))
        }

        // 业务字段
        setField(titleField, resolvedTitle(info))
        if let f = override?.subtitleField, var sub = info.subtitle.isEmpty ? nil : info.subtitle {
            // 站方自带方括号排版（套：副标题不需要加 [ ]）：括号里的说明挪到「加粗突出」框
            if HTMLUtil.firstMatch(page, "<input[^>]*name=[\"']highlight[\"']", options: [.caseInsensitive]) != nil {
                let (main, note) = Self.splitSubtitleNote(sub)
                sub = main
                if let note { setField("highlight", note) }
            }
            // 站方限长的字段按站方口径裁掉，免得服务端悄悄截断
            if let max = Self.inputMaxlength(page, name: f), sub.count > max {
                sub = String(sub.prefix(max))
            }
            if !sub.isEmpty { setField(f, sub) }
        }
        // 新版 NexusPHP 有独立 MediaInfo 文本域时不内嵌进简介（详情页分开渲染）
        // technical_info / media_info / media_bdinfo（cmct 的 "Media_BDInfo"）
        let taNames = Set(HTMLUtil.textareaNames(page))
        // 字段名大小写不敏感（cmct 为 "Media_BDInfo"）
        let mediaField = ["technical_info", "media_info", "media_bdinfo"].lazy
            .compactMap { want in taNames.first { $0.lowercased() == want } }
            .first
        var mediaHandled = false
        if let mf = mediaField, !info.mediainfo.isEmpty {
            setField(mf, info.mediainfo)
            mediaHandled = true
        }
        // 简介：bbcode 目标站即使 MediaInfo 独立提交也走 bbcode 转换（hddolby 等曾误用 HTML）
        if override?.descrStyle == "reseedSource" {
            setField(descrField, reseedSourceText(info))   // cmct：descr 实为"附加信息"
        } else if mediaHandled {
            setField(descrField, withSourcePrefix(buildDescription(info, embedMediainfo: false), info))
        } else {
            setField(descrField, withSourcePrefix(buildDescription(info), info))
        }
        // 海报 URL（cmct url_poster 等）
        if let pf = override?.posterField, let poster = Self.posterURL(from: info.descr, base: site.url) {
            setField(pf, poster)
        }
        // 截图 URL 文本域（hddolby 等必填，每行一个，不含海报）
        if let sf = override?.screenshotField {
            let urls = Self.screenshotURLs(from: info.descr, base: site.url)
            if !urls.isEmpty { setField(sf, urls.joined(separator: "\n")) }
        }
        // 用户站点配置可能是旧版快照（例如学校存的是 imdbField=url，而上传页只有 imdbid）：
        // 表单里不存在的字段名不采用，先退回内置表配置，再退回自动识别
        let builtin = SiteRegistry.prioritySites.first { $0.id == site.id }?.overrides
        func usable(_ names: String?...) -> String? {
            for n in names.compactMap({ $0 }) where !n.isEmpty {
                if Self.formHasField(page, n) { return n }
            }
            return nil
        }
        if let imdb = info.imdb {
            let cands: [(field: String, tmpl: String)] = [
                (imdbField, override?.imdbValueTemplate ?? "{imdb}"),
                (builtin?.imdbField ?? "", builtin?.imdbValueTemplate ?? "{imdb}"),
            ]
            if let hit = cands.first(where: { !$0.field.isEmpty && Self.formHasField(page, $0.field) }) {
                setField(hit.field, hit.tmpl.replacingOccurrences(of: "{imdb}", with: imdb))
            } else {
                setField(imdbField, (override?.imdbValueTemplate ?? "{imdb}")
                    .replacingOccurrences(of: "{imdb}", with: imdb))
            }
        }
        if let douban = info.douban {
            let field = usable(override?.doubanField, builtin?.doubanField) ?? Self.autoDoubanField(page)
            if let field {
                let tmpl = override?.doubanValueTemplate ?? Self.defaultDoubanTemplate(field)
                setField(field, tmpl.replacingOccurrences(of: "{douban}", with: douban))
            }
        }
        // PT-Gen 链接框（hdvideo 等：豆瓣已填 douban_url，pt_gen 仍是独立必填项）
        if !fields.contains(where: { $0.name == "pt_gen" }),
           HTMLUtil.group(page, "<input[^>]*name=[\"'](pt_gen)[\"']") != nil {
            if let douban = info.douban {
                setField("pt_gen", "https://movie.douban.com/subject/\(douban)/")
            } else if let imdb = info.imdb {
                setField("pt_gen", "https://www.imdb.com/title/\(imdb)/")
            }
        }
        // TMDB：先认表单里有没有输入框（熊猫叫 tmdb、杜比叫 tmdb_url，配置没写也自动认），
        // 源站简介没带链接时再按豆瓣/IMDb 反查——杜比把这项设成必填，空着会被整单打回
        if let field = usable(override?.tmdbField, builtin?.tmdbField) ?? Self.autoTMDBField(page),
           let tmdb = info.tmdb ?? tmdbLookup?(info) {
            let bare = field.lowercased().hasSuffix("id")
            setField(field, bare ? (HTMLUtil.group(tmdb, "/(\\d+)(?:$|[^0-9])") ?? tmdb) : tmdb)
        }
        // 分类（支持质量型键 "<kind>/<profile>"，字符串表与动态解析；多下拉时定位 mode）
        var catMode: String?
        if let hit = resolveCategory(info, page: page) {
            setField(categoryField, hit.value)
            catMode = hit.mode
        }
        // 质量下拉（medium/codec/audiocodec/standard）+ 源介质组合下拉
        applyQualitySelects(info, page: page, mode: catMode, setField)
        for (k, v) in Self.seasonEpisodeValues(info, page: page) { setField(k, v) }
        // 必填「风格」复选框组（HDVideo：请至少选择一个风格）
        for (k, v) in Self.styleGroupValues(info, page: page)
        where !fields.contains(where: { $0.name == k && $0.value == v }) {
            fields.append(.init(k, v))
        }
        applySourceSelect(info, setField)
        // 额外固定字段
        for (k, v) in (override?.extraUploadFields ?? [:]) {
            setField(k, v)
        }
        // 部分站（TTG 等）把匿名发布设为必填：表单存在 anonymity 下拉而提交的值仍是占位 -1（或未提交）时，默认 "no"
        if HTMLUtil.group(page, "<select[^>]*name=[\"']anonymity[\"'][^>]*>", options: [.caseInsensitive]) != nil {
            let cur = fields.first { $0.name == "anonymity" }?.value
            if cur == nil || cur == "-1" { setField("anonymity", "no") }
        }
        // 常见可选字段的默认值（只提交表单里真实存在的字段；部分站对未知/空字段校验更严）
        if page.contains("name=\"nfo\"") || page.contains("name='nfo'") { setField("nfo", "") }
        if page.contains("name=\"anonymous\"") || page.contains("name='anonymous'") { setField("anonymous", "1") }
        // 已显式配置过的规范标签：动态匹配只补这些没覆盖到的（见下方 dynamicTagValues）
        var mappedTags: Set<String> = []
        // 标签（同名多次）
        if let tagField = override?.tagField, let map = override?.tagMap {
            for tag in canonicalTags(info) {
                guard let v = map[tag] else { continue }
                mappedTags.insert(tag)
                if fields.contains(where: { $0.name == tagField && $0.value == v }) { continue }
                fields.append(.init(tagField, v))
            }
        }
        // 独立复选框标签（chdbits 等：cnsub=yes）
        if let box = override?.tagCheckboxes {
            for tag in canonicalTags(info) {
                guard let f = box[tag] else { continue }
                mappedTags.insert(tag)
                setField(f, "yes")
            }
        }
        // 标签型下拉（城市 HDCity tag1ing/tag2ing：选项值就是文案，按规范标签文案填）
        var usedTagOptions: Set<String> = []
        for field in override?.tagSelectFields ?? [] {
            guard let options = HTMLUtil.selectGroups(page, name: field).first?.options, !options.isEmpty else { continue }
            for tag in canonicalTags(info) where !mappedTags.contains(tag) {
                guard let keys = QualityTokens.tagTextMap.first(where: { $0.tag == tag })?.keywords else { continue }
                // 选项形如"喜剧/Comedy"：按分隔段整段比对，避免"Jazz/爵士乐"被关键词 zz 误命中
                if let hit = options.first(where: { o in
                    guard !usedTagOptions.contains(o.value) else { return false }
                    let segs = o.label.split(whereSeparator: { "/、,|，； ".contains($0) })
                        .map { QualityMatcher.normalize(String($0)) }
                    return segs.contains(where: { keys.contains($0) })
                }) {
                    setField(field, hit.value)
                    usedTagOptions.insert(hit.value)
                    mappedTags.insert(tag)
                    break
                }
            }
        }
        // 动态标签：按页面复选框文案匹配（新站免逐站配置）。
        // 配了 tagMap/tagCheckboxes 的站也走一遍，只补配置没覆盖的规范标签——
        // 例如源站「标签」行写了 DIY，而本站 tagMap 里没配 diy，也应该勾上本站的 DIY 复选框。
        // 站点用「连载 / 合集」而不是「完结」表达连载体裁的两态时，按发布形态派生
        var derivedTags: [String] = []
        if override?.serialPackTags == true,
           [.anime, .series, .tvshow].contains(info.kind ?? .other),
           !QualityTokens.isFilmRelease(info) {
            if QualityTokens.isCompletedRelease(info) {
                derivedTags.append("pack")
            } else if QualityTokens.isEpisodicRelease(info) {
                derivedTags.append("serial")
            }
        }
        for (name, value) in dynamicTagValues(info, page: page, excluding: mappedTags,
                                             extraTags: derivedTags)
        where !fields.contains(where: { $0.name == name && $0.value == value }) {
            fields.append(.init(name, value))
        }
        // 制作组后缀（海胆等：文本框，站点按种子名末尾的发布组校验，缺了直接拒收）
        if HTMLUtil.group(page, "<input[^>]*name=[\"'](team_suffix)[\"']") != nil {
            setField("team_suffix", Self.releaseGroup(info.name))
        }
        // 制作组
        if let teamField = override?.teamField, let v = resolveTeam(info) {
            setField(teamField, String(v))
        }
        // 地区（个别站该下拉实为产地）
        if let rf = override?.regionField, !info.region.isEmpty,
           let patterns = override?.regionPatterns {
            var val = override?.regionOtherValue
            for (k, v) in patterns.sorted(by: { $0.key.count > $1.key.count }) where info.region.contains(k) {
                val = v
                break
            }
            if let val { setField(rf, String(val)) }
        }
        return fields
    }

    /// 上传字段预览（CLI info --preview 用）
    func previewUploadFields(_ info: ReleaseInfo) throws -> [(String, String)] {
        let page = try client.fetchHTML(site.url + uploadPath, referer: site.url)
        return buildUploadFields(info, page: page).map { ($0.name, $0.value) }
    }

    /// 上传未成功时提取错误：errorbox -> 常见错误特征 -> 静默重渲染提示
    static func extractUploadError(body: String, status: Int) -> String {
        if let e = HTMLUtil.group(body, "<div[^>]*id=[\"']errorbox[\"'][^>]*>(.*?)</div>", group: 1, options: [.dotMatchesLineSeparators]) {
            let t = HTMLUtil.stripTags(e).trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { return t }
        }
        if let m = HTMLUtil.firstMatch(body, "(?:This torrent already exists|already exists|已存在|已经上传|上传过了|被人上传)[^<]{0,60}") {
            return m
        }
        // 失败页版式：老 NexusPHP 用 <h1>上传失败！</h1><p>原因</p>，新版用 <h2>
        if let e = HTMLUtil.group(body, "<h[12][^>]*>[^<]*(?:上传失败|发布失败|Publish Failed)[^<]*</h[12]>\\s*<p[^>]*>(.*?)</p>",
                                  group: 1, options: [.dotMatchesLineSeparators, .caseInsensitive]) {
            let t = HTMLUtil.stripTags(e).trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { return t }
        }
        if body.contains("<form") && (body.contains("takeupload.php") || body.contains("upload.php")) {
            return "服务器未跳转到详情页（必填字段缺失或校验失败），请核对该站 overrides 配置"
        }
        // 会话中途失效：POST 被弹回登录页（NexusPHP takelogin.php / 自研站 signinhandler）
        let lower = body.lowercased()
        if lower.contains("takelogin.php") || lower.contains("signinhandler")
            || HTMLUtil.group(body, "<form[^>]*action=[\"'][^\"']*login[\"']") != nil {
            return "HTTP \(status) 会话失效（返回登录页），请重新导入该站 cookie"
        }
        return "HTTP \(status) 未识别的返回"
    }

    /// 提交字段清单存 debug 目录（站点报「请填写必填项目」时用来核对缺哪一项）
    private func dumpUploadFields(_ fields: [HTTPClient.MultipartField],
                                  files: [(name: String, filename: String, data: Data, mime: String)]) {
        guard let root = debugDir else { return }
        let dir = (root as NSString).appendingPathComponent("debug")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var lines = files.map { "FILE \($0.name)=\($0.filename) (\($0.data.count) bytes)" }
        // 字段值完整保存（换行转义为 \n 以保持一行一字段），站点报「请填写必填项目」时对着它核对
        func flat(_ v: String) -> String { v.replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\n", with: "\\n") }
        lines += fields.map { "FIELD \($0.name)=\(flat($0.value))" }
        let path = (dir as NSString).appendingPathComponent("fields-\(site.id)-\(Int(Date().timeIntervalSince1970)).txt")
        try? lines.joined(separator: "\n").data(using: .utf8)?.write(to: URL(fileURLWithPath: path))
    }

    private func dumpDebugHTML(_ body: String) -> String? {
        guard let root = debugDir else { return nil }
        let dir = (root as NSString).appendingPathComponent("debug")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let path = (dir as NSString).appendingPathComponent("upload-\(site.id)-\(Int(Date().timeIntervalSince1970)).html")
        if let data = body.data(using: .utf8), (try? data.write(to: URL(fileURLWithPath: path))) != nil {
            return path
        }
        return nil
    }

    func upload(_ info: ReleaseInfo, torrentData: Data, filename: String) throws -> UploadOutcome {
        // 肉丝这类站只有 API 上传（上传页是 SPA），表单提交会被网关拒成 405，先给明确原因
        if override?.usesAPIKey == true {
            throw BoxSendError.badInput("\(site.name) 走 API Key 发种，表单上传未适配（当前仅支持 API Key 检测）")
        }
        var uploadURL = site.url + uploadAction
        // 表单页优先取 uploadPath（upload.php）；部分站（TTG 等）action 页纯处理不渲染表单，
        // 若表单页里没有 <form> 则回退抓 action 页
        let formPage = try client.fetchHTML(site.url + uploadPath, referer: site.url)
        var page: String
        if formPage.lowercased().contains("<form") {
            page = formPage
        } else {
            page = try client.fetchHTML(uploadURL, referer: site.url)
        }
        // 异地登录会把发布页跳去两步验证（杜比 take2fa.php），发种表单压根没渲染：
        // 硬提交半套字段只会得到「请填写必填项目」，这里说清该做什么
        if Self.twoFactorGate(page), !Self.hasUploadForm(page) {
            throw BoxSendError.badInput("\(site.name) 发布页被两步验证拦住（要输验证码）："
                                        + "请先在浏览器登录该站完成一次两步验证，再重新转种")
        }
        // 表单页抓空/抓到错误页（烧包整站 500 时就是这样）：直接给原因，别让 POST 报"未识别的返回"
        guard !page.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              page.lowercased().contains("<form") else {
            throw BoxSendError.badInput("\(site.name) 上传页没有表单（页面为空或站点报错），请先检测该站 cookie")
        }
        // 站点拒绝发种时不给表单（实测龙：审核被驳回的种子数达上限），只在同页写明原因。
        // 以前会把页头上无关的小表单当发种表单提交，最后只回一句没头没尾的「请填写必填项目」。
        if override?.uploadTwoStep != true, !Self.hasUploadForm(page),
           let notice = Self.uploadBlockedNotice(page) {
            throw BoxSendError.badInput("\(site.name) 上传页没有发种表单（站点拒绝发种）：\(notice)")
        }
        // 表单 action 可以是站外绝对地址（城市：种子文件 POST 到独立上传域名）
        var action = Self.formActionURL(page) ?? uploadURL
        var fields = buildUploadFields(info, page: page)
        var files: [(name: String, filename: String, data: Data, mime: String)] =
            [(name: fileField, filename: filename, data: torrentData, mime: "application/x-bittorrent")]

        // 两步上传（城市）：第一步只投递种子文件与页面 token，站点回跳到元信息表单页
        if override?.uploadTwoStep == true {
            // 不跟随跳转：302 目标是站点自己的域，直接跟过去会丢掉本站 cookie（城市把种子传到独立域名）
            let first = try client.performWithoutRedirect(client.multipartRequest(
                url: action, fields: fields, files: files, referer: site.url + uploadPath))
            let step2URL = HTMLUtil.resolveURL(first.headers["location"] ?? "",
                                               against: URL(string: action)!)
            let step2 = try client.fetchHTML(step2URL, referer: site.url + uploadPath)
            guard step2.lowercased().contains("<form") else {
                throw BoxSendError.badInput("\(site.id) 两步上传没拿到第二步表单（跳转 \(step2URL)）")
            }
            uploadURL = step2URL
            action = Self.formActionURL(step2) ?? step2URL
            page = step2
            fields = buildUploadFields(info, page: step2)
            files = []      // 第二步只提交元信息，种子已在第一步入库
        }

        dumpUploadFields(fields, files: files)
        // 站点偶发把整份 multipart 请求体判成「必填项目缺失」（PHP 侧收到空 $_POST：页面仍是已登录态、
        // 耗时几毫秒）——实测吐鲁番在连续提交时最容易出现，同样的字节重投就能正常入库。
        // 连投最多 3 次、每次间隔 2 秒（重投命中「已存在」也算成功，不会重复发种）。
        let maxAttempts = 3
        for attempt in 1...maxAttempts {
        let uploadStartedAt = Date()
        let resp = try client.postMultipart(
            action,
            fields: fields,
            files: files,
            referer: uploadURL
        )

        let finalURL = resp.finalURL.lowercased()
        let body = String(data: resp.data, encoding: .utf8) ?? ""
        // 「种子已存在」必须排在成功特征之前判：重名/重传时站点常直接跳回已有种子的详情页，
        // 先判成功特征会把「已存在」误报成「转种成功」。要求页面同时是失败/重复提示版式，
        // 免得成功页里偶发出现「已存在」字样时反过来误判。
        if Self.hasExistMarker(body), Self.looksLikeRejectedPage(body),
           let dup = Self.duplicateOutcome(body: body, uploadURL: uploadURL,
                                           detailPattern: detailHrefPattern,
                                           releaseName: info.name,
                                           torrentTitles: torrentTitles(on: body)) {
            return verifiedDuplicate(dup, info: info, body: body)
        }
        // 成功特征: 跳到新种子详情页 / 发布成功提示
        if let m = HTMLUtil.firstMatch(finalURL, Self.defaultDetailHrefPattern + "|" + detailHrefPattern),
           !m.isEmpty {
            let u = URL(string: uploadURL)!
            return newSeedOutcome(detailURL: HTMLUtil.resolveURL(m, against: u), torrentData: torrentData,
                                  info: info, uploadedAt: uploadStartedAt)
        }
        // 站点自定义成功跳转（城市：/t-<id>），按 overrides.successIDPattern 取 id 组详情链接
        if let pat = override?.successIDPattern,
           let id = HTMLUtil.group(resp.finalURL, pat, group: 1) {
            return newSeedOutcome(detailURL: site.url + "details.php?id=" + id, torrentData: torrentData,
                                  info: info, uploadedAt: uploadStartedAt)
        }
        if resp.status == 200, body.contains("new torrent") || body.contains("发布成功") || body.contains("Torrent added") {
            // 站点只说「发布成功」、没跳详情页（实测海胆）：响应页里若只有唯一一条详情链接，
            // 就是刚发的那条种子，拿它去推下载器；否则交给流水线回站内检索
            if let sole = Self.soleDetailURL(body: body, base: URL(string: uploadURL)!,
                                             hrefPattern: detailHrefPattern) {
                return newSeedOutcome(detailURL: sole, torrentData: torrentData, info: info,
                                      uploadedAt: uploadStartedAt)
            }
            // 海胆这类站的详情页里没有指向自己的 details 链接，种子 id 只写在
            // download.php?id=N / edit.php?id=N 上：不认它就找不回新种子，推送只能作罢
            if let id = Self.pageTorrentID(body), let mine = detailURL(forID: id),
               pageReportsThisRelease(mine, info) {
                // 这条得真是本次这个发布才认（海胆的发布成功页会带同页别的种子的链接）
                return newSeedOutcome(detailURL: mine, torrentData: torrentData, info: info,
                                      uploadedAt: uploadStartedAt)
            }
            var msg = "发布成功"
            if let p = dumpDebugHTML(body) { msg += "（响应页已存 \(p)）" }
            return UploadOutcome(success: true, message: msg, detailURL: nil)
        }
        // 失败: 提取错误信息 + 保存页面
        var errMsg = Self.extractUploadError(body: body, status: resp.status)
        if resp.finalURL != action { errMsg += "（跳转 \(resp.finalURL)）" }
        if Self.looksLikeLostPOST(errMsg) && attempt < maxAttempts && !Self.hasExistMarker(body) {
            Thread.sleep(forTimeInterval: 2)   // 同一份字段与种子重投；站点回「已存在」也算成功
            continue
        }
        if let p = dumpDebugHTML(body) {
            errMsg += "（页面已存 \(p)）"
        }
        // 表单页一并存档（失败时用于核对字段是否齐全）
        if let data = page.data(using: .utf8), let dir = debugDir {
            let root = (dir as NSString).appendingPathComponent("debug")
            try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
            let fpath = (root as NSString).appendingPathComponent("form-\(site.id)-\(Int(Date().timeIntervalSince1970)).html")
            try? data.write(to: URL(fileURLWithPath: fpath))
        }
        let msg = HTMLUtil.stripTags(errMsg)
        // 兜底：站点提示同名/同 hash 种子已存在（TTG 说「种子已经上传！」，多数站说「该种子已存在！」）
        // 视为成功但不算本次转种；连原始 body 一起查，防错误提取失败时漏判
        if Self.hasExistMarker(msg) || Self.hasExistMarker(body),
           let dup = Self.duplicateOutcome(body: body, uploadURL: uploadURL,
                                           detailPattern: detailHrefPattern,
                                           releaseName: info.name,
                                           torrentTitles: torrentTitles(on: body)) {
            return verifiedDuplicate(dup, info: info, body: body)
        }
        return UploadOutcome(success: false, message: msg, detailURL: nil)
        }
        preconditionFailure("unreachable")
    }

    /// 「发布成功」响应页里唯一的详情页链接：只有一条时它就是刚发的种子；
    /// 出现多条（推荐位、相关种子）时不猜，交给调用方回站内检索。
    static func soleDetailURL(body: String, base: URL, hrefPattern: String) -> String? {
        let hrefs = HTMLUtil.anchorText(body, hrefPattern: hrefPattern).map {
            HTMLUtil.resolveURL($0.href, against: base)
        }
        guard !hrefs.isEmpty else { return nil }
        // 同一条种子的链接可能写法不同（带不带 &hit=1）：按种子 id 归一后再判唯一
        let keys = Set(hrefs.map { u in
            HTMLUtil.group(u, "[?&#]id=(\\d+)", group: 1).map { "id:\($0)" } ?? u
        })
        guard keys.count == 1 else { return nil }
        return hrefs.min(by: { $0.count < $1.count })
    }

    /// 站点跳到详情页不等于发了新种：站内已有同名种子时它也可能跳回那条详情页
    /// （实测优堡/麒麟/蟹黄堡对同名不同 hash 的旧就这么回）。回查详情页的 Info Hash，
    /// 与本次上传的种子对不上就按「已存在」报，链接仍给这条已有种子，供推送下载器。
    private func newSeedOutcome(detailURL: String, torrentData: Data, info: ReleaseInfo,
                                uploadedAt: Date? = nil) -> UploadOutcome {
        guard let raw = try? client.fetchHTML(detailURL, referer: site.url) else {
            return UploadOutcome(success: true, message: "发布成功", detailURL: detailURL)
        }
        // 一页并列多个版本的站（海胆）只看本条那一段，否则读到排在最前面的别的版本，
        // 发布者与发布时间都是别人的
        let page = scopedPage(raw, torrentID: Self.torrentIDFromDetail(detailURL))
        // hash 对不上不等于这条种子不是我们刚发的：站点会重写种子文件（改 announce / private 标记，
        // 实测高清视界重算出的 hash 就和上传的文件不同），只比 hash 会把刚发出去的新种判成「已存在」。
        // 改用发布者与发布时间判归属；两项都判不了时按发布成功报。
        switch Self.pageOwnership(page, torrentID: Self.torrentIDFromDetail(detailURL),
                                  ourHash: Bencode.infoHash(torrentData), now: Date(),
                                  uploadedAt: uploadedAt) {
        case .theirs:
            // 站点把我们带到的那条可能与本次毫不相干（响应页里刮来的链接、同页别的版本）：
            // 名字对不上就别把这条推给下载器，丢掉链接交给流水线按名回站内重查
            if let found = releaseName(on: page), found.count >= 8,
               Self.conflictingVersion(info.name, found) {
                return UploadOutcome(success: true,
                                     message: "发布成功（响应页给的链接指向「\(found)」，与本次无关，已丢弃）",
                                     detailURL: nil, alreadyExists: true)
            }
            return UploadOutcome(success: true, message: "站内同名种子不是本次发布的（发布者或发布时间对不上）",
                                 detailURL: detailURL, alreadyExists: true)
        case .ours, .unknown:
            var msg = "发布成功"
            if let note = autoFreeOneDay(page: page, detailURL: detailURL) { msg += "，\(note)" }
            return UploadOutcome(success: true, message: msg, detailURL: detailURL)
        }
    }

    /// 站内「帖子免费1天」（猫站）：新种发成功后按详情页那条带签名的链接点一下。
    /// 免费要扣猫粮，促销还剩一整天就不重复扣；站点给新帖的几小时促销照旧续到一天。
    private func autoFreeOneDay(page: String, detailURL: String) -> String? {
        guard override?.autoFreeAfterUpload == true, let marker = override?.freeOnceMarker else { return nil }
        guard let id = Self.torrentIDFromDetail(detailURL) else { return "自动免费跳过：拿不到种子 id" }
        if let hours = Self.promoRemainingHours(page), hours >= Self.freeOnceFullDayHours {
            return "已在免费中（剩余 \(Int(hours)) 小时），未重复扣猫粮"
        }
        guard let href = Self.freeOnceLink(page: page, marker: marker, torrentID: id),
              let base = URL(string: detailURL) else {
            return "自动免费跳过：详情页没有免费入口（不是自己发的帖子或已过期）"
        }
        guard let resp = try? client.get(HTMLUtil.resolveURL(href, against: base),
                                        referer: detailURL) else {
            return "自动免费失败：请求没通"
        }
        return Self.freeOnceResult(body: String(data: resp.data, encoding: .utf8) ?? "",
                                   status: resp.status)
    }

    /// 「免费1天」扣费额度小、时长固定，站点给新帖的促销够一天就没必要再扣一次
    static let freeOnceFullDayHours = 23.0

    /// 详情页里那条带签名的免费链接（猫站形如 details.php?art=freeoneday&id=895830&nonce=…&sign=…，
    /// nonce/sign 每次渲染都变，只能现抓现用）
    static func freeOnceLink(page: String, marker: String, torrentID: String) -> String? {
        let esc = NSRegularExpression.escapedPattern(for: marker)
        for (_, url) in HTMLUtil.firstMatches(page, "href=([\"'])([^\"']*\(esc)[^\"']*)\\1",
                                             options: [.caseInsensitive]) where url.contains("id=\(torrentID)") {
            return url
        }
        return nil
    }

    /// 点完之后的回执：成功是「祝贺你，你已把该帖子免费1天。」，失败给一行红字
    static func freeOnceResult(body: String, status: Int) -> String {
        if body.contains("你已把该帖子免费") || body.contains("祝贺你") { return "已自动免费一天" }
        if let red = HTMLUtil.group(body, "color=[\"']?red[\"']?[^>]*>([^<]{2,200})", group: 1,
                                    options: [.caseInsensitive])?
            .trimmingCharacters(in: .whitespacesAndNewlines), !red.isEmpty {
            return "自动免费失败：\(HTMLUtil.decodeEntities(red))"
        }
        return status == 200 ? "已提交免费请求（站点未给明确回执）" : "自动免费失败：HTTP \(status)"
    }

    /// 详情页当前促销的剩余小时数（标题旁「剩余时间：<span title="2026-10-09 19:41:08">」）；
    /// 站点与本机同时区，直接按本地时间比
    static func promoRemainingHours(_ html: String, now: Date = Date()) -> Double? {
        guard let raw = HTMLUtil.group(html,
                "剩余时间[\\s\\S]{0,160}?title=\"?(\\d{4}-\\d{2}-\\d{2}[ T]\\d{2}:\\d{2}:\\d{2})\"?",
                group: 1, options: []) else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        guard let date = f.date(from: raw.replacingOccurrences(of: "T", with: " ")) else { return nil }
        return date.timeIntervalSince(now) / 3600
    }

    typealias PageOwnership = TorrentOwnership

    /// 重跑时判这条种子归谁。不比 info hash：跨站转种 info 段一样、hash 也一样，
    /// 说明不了归属。只看发布者是不是本账号，以及这条种子上有没有我自己的编辑入口。
    func torrentOwnership(detailURL: String, uploadedAt: Date?) -> TorrentOwnership {
        guard let raw = try? client.fetchHTML(detailURL, referer: site.url) else { return .unknown }
        let id = Self.torrentIDFromDetail(detailURL)
        return Self.reseedOwnership(scopedPage(raw, torrentID: id), torrentID: id,
                                    uploadedAt: uploadedAt)
    }

    /// 一页并列多版时，解析与归属判定只看本条种子那一段；默认整页
    func scopedPage(_ html: String, torrentID: String?) -> String { html }

    /// 页面上这条种子的发布名；解析不出就返回 nil（调用方按「判不了」处理，不瞎判）
    private func releaseName(on page: String) -> String? {
        let name = ((try? parseDetail(html: page, detailURL: site.url))?.name ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// 响应页给的种子链接是不是本次这个发布：认不出名字时不拦（维持旧行为），
    /// 明显是另一个发布就丢掉，回站内按名重查
    private func pageReportsThisRelease(_ detailURL: String, _ info: ReleaseInfo) -> Bool {
        guard let raw = try? client.fetchHTML(detailURL, referer: site.url) else { return true }
        guard let found = releaseName(on: scopedPage(raw, torrentID: Self.torrentIDFromDetail(detailURL)))
        else { return true }
        return !Self.conflictingVersion(info.name, found)
    }

    /// 详情页这条种子归谁：先比发布者与本账号；看不出就看这条种子上有没有我自己的编辑入口；
    /// 还看不出就看发布时间 —— 站里那条比本地记下「转种成功」还早一天半以上，绝不可能是我们发的
    /// （猫站这类允许匿名发布，发布者一行写「匿名」，只能靠时间判）。
    /// 36 小时余量是把站点时区差和发种前后翻页的延迟也算进去。
    static func reseedOwnership(_ html: String, torrentID: String?,
                                uploadedAt: Date? = nil) -> TorrentOwnership {
        if let me = currentUserID(html), let uploader = uploaderID(html) {
            return me == uploader ? .ours : .theirs
        }
        if let id = torrentID,
           html.contains("edit.php?id=" + id) || html.contains("editphp.php?id=" + id) {
            return .ours        // 编辑/删除入口只对发布者（和管理员）可见
        }
        if let created = pageCreatedAt(html), let at = uploadedAt,
           at.timeIntervalSince(created) > 36 * 3600 {
            return .theirs
        }
        return .unknown
    }

    /// 详情页这条种子是不是本次上传新建的
    static func pageOwnership(_ html: String, torrentID: String?, ourHash: String?,
                              now: Date = Date(), uploadedAt: Date? = nil) -> PageOwnership {
        if let mine = ourHash?.lowercased(), let theirs = pageInfoHash(html), mine == theirs {
            return .ours
        }
        if let me = currentUserID(html), let uploader = uploaderID(html) {
            if me == uploader { return .ours }
            // 猫站允许匿名/代发，且有时详情页的发布者标识与当前会话不一致。
            // 上传刚完成时以上传时间为准，避免把刚发的帖子误判为他人种子，导致跳过自动免费。
            if let created = pageCreatedAt(html), let uploadedAt,
               abs(uploadedAt.timeIntervalSince(created)) <= 30 * 60 {
                return .unknown
            }
            return .theirs
        }
        if let created = pageCreatedAt(html), now.timeIntervalSince(created) > 30 * 60 {
            return .theirs      // 半小时前就在站里的种子，不可能是刚才那次上传建的
        }
        if let tid = torrentID,
           html.contains("edit.php?id=" + tid) || html.contains("editphp.php?id=" + tid) {
            return .ours        // 编辑/删除入口只对发布者（和管理员）可见
        }
        return .unknown
    }

    /// 详情页 URL 里的种子 id
    static func torrentIDFromDetail(_ url: String) -> String? {
        if let id = HTMLUtil.group(url, "[?&]id=(\\d+)", group: 1, options: []) { return id }
        return HTMLUtil.group(url, "/(\\d{2,})(?:[/?#]|$)", group: 1, options: [])
    }

    /// 当前登录用户的 id（页头「欢迎回来 …userdetails.php?id=NN…」）
    static func currentUserID(_ html: String) -> String? {
        HTMLUtil.group(html, "(?:欢迎回来|welcome back)[\\s\\S]{0,400}?user(?:details)?\\.php\\?id=(\\d+)", group: 1)
    }

    /// 种子发布者 id（详情页「… 由 <用户链接> 发布于 …」行）
    static func uploaderID(_ html: String) -> String? {
        HTMLUtil.group(html, "由(?:\\s|&nbsp;|<[^>]{1,300}>)*<a[^<]{0,300}?user(?:details)?\\.php\\?id=(\\d+)", group: 1,
                       options: [])
    }

    /// 详情页上的种子发布时间（NexusPHP：「发布于<span title="2026-10-08 08:53:33">」）
    static func pageCreatedAt(_ html: String) -> Date? {
        guard let raw = HTMLUtil.group(
            html,
            "(?:发布于|添加时间|上传时间|上传于|uploaded)[\\s\\S]{0,80}?"
                + "(\\d{4}-\\d{2}-\\d{2}[ T]\\d{2}:\\d{2}(?::\\d{2})?)", group: 1) else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        for fmt in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd'T'HH:mm:ss"] {
            f.dateFormat = fmt
            if let d = f.date(from: raw) { return d }
        }
        return nil
    }

    /// 站点不让发种时不给表单，只在同页写明原因（龙：审核被驳回的种子数达上限，不允许发布）
    /// 发布页被两步验证页替换（页面里只剩跳 take2fa.php 的脚本或「两步验证」提示）
    static func twoFactorGate(_ html: String) -> Bool {
        if html.range(of: "take2fa\\.php|two-factor|2fa\\.php", options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        let text = HTMLUtil.decodeEntities(HTMLUtil.stripTags(html))
        return text.contains("两步验证") || text.contains("兩步驗證")
    }

    static func uploadBlockedNotice(_ html: String) -> String? {
        let re = try? NSRegularExpression(
            pattern: "<t[dh][^>]*class=[\"']?(?:text|std|msgalert[^\"'\\s]*)[\"']?[^>]*>(.*?)</t[dh]>",
            options: [.caseInsensitive, .dotMatchesLineSeparators])
        for m in re?.matches(in: html, options: [], range: NSRange(html.startIndex..., in: html)) ?? [] {
            guard let r = Range(m.range(at: 1), in: html) else { continue }
            let text = HTMLUtil.stripTags(String(html[r]))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.count >= 6, text.count < 300 else { continue }
            if ["不允许", "无权", "上限", "被拒绝", "禁止", "等级不足", "积分不足"].contains(where: text.contains) {
                return text
            }
        }
        return nil
    }

    /// 详情页上的种子 info_hash（「Hash码: …」/「Info Hash: …」），取不到返回 nil
    static func pageInfoHash(_ html: String) -> String? {
        let text = HTMLUtil.decodeEntities(HTMLUtil.stripTags(html))
        return HTMLUtil.group(text, "(?i)hash[^0-9a-f]{0,12}([0-9a-f]{40})", group: 1)?.lowercased()
    }

    /// 页面是否是站点明确的失败/重复提示（而不是新种子详情页里的杂讯）
    static func looksLikeRejectedPage(_ body: String) -> Bool {
        let lower = body.lowercased()
        return body.contains("上传失败") || body.contains("发布失败") || body.contains("已经上传")
            || body.contains("已经存在") || body.contains("请勿重复") || body.contains("重复发布")
            || body.contains("id=\"errorbox\"") || lower.contains("already exist")
            || lower.contains("already upload") || lower.contains("duplicate")
    }

    /// 检索结果页只有一条种子时返回它的 id：结果行不写发布名的站（海胆）只能这样认
    static func singleResultTorrentID(_ html: String) -> String? {
        let ids = resultTorrentIDs(html, limit: 2)
        return ids.count == 1 ? ids.first : nil
    }

    /// 检索结果页里出现的种子 id（按页面出现顺序，最多 3 条）：结果行不写发布名的站
    /// 只能靠这些 id 逐条打开复核，限制条数免得给站点添负担
    static func resultTorrentIDs(_ html: String, limit: Int = 3) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for id in HTMLUtil.allGroups(html, #"download\.php\?id=(\d+)"#, group: 1) {
            guard !seen.contains(id) else { continue }
            seen.insert(id)
            out.append(id)
            if out.count >= limit { break }
        }
        return out
    }

    /// 结果行里的详情链接（userdetails 那种用户主页链接不算）：一行都没有，
    /// 说明本站结果页不写详情链接，只能退到按种子 id 逐条复核
    static func detailAnchors(_ html: String, hrefPattern: String) -> [(href: String, text: String)] {
        HTMLUtil.anchorText(html, hrefPattern: hrefPattern, includeTitle: true)
            .filter { !$0.href.contains("userdetails") && !$0.text.isEmpty }
    }

    /// 响应页讲的是哪条种子：NexusPHP 详情页不放指向自己的 details 链接，
    /// 种子 id 只写在它自己的下载/编辑链接上（实测海胆、织梦）。按可靠性依次取。
    static func pageTorrentID(_ body: String) -> String? {
        for pat in [#"download\.php\?id=(\d+)"#,
                    #"torrent_info\.php\?id=(\d+)"#,
                    #"edit\.php\?id=(\d+)"#] {
            if let id = HTMLUtil.group(body, pat, group: 1), !id.isEmpty { return id }
        }
        return nil
    }

    /// 按种子 id 拼本站详情链接；本站详情链接不是 details.php?id= 这种形状时
    /// （TTG 是 /t/<id>/）返回 nil，交给原有逻辑处理
    private func detailURL(forID id: String) -> String? {
        guard detailHrefPattern.contains("details") else { return nil }
        return HTMLUtil.resolveURL("details.php?id=" + id, against: URL(string: site.url)!)
    }

    /// 这个链接是不是本站的：找回「已存在」那条种子时只认本站链接。
    /// 站方的失败页会把简介原样回显一遍，而简介里常写着源站/其它站的种子详情页
    /// （实测高清极光把简介里的 U2 种子页当成站内那条已有的，推送时拿本站适配器去解析
    /// u2.dmhy.org，报「无法解析 HAIDAN 标题」，那条种子就永远推不进下载器）。
    /// 相对链接（details.php?id=1）本来就是本站的，直接放行。
    static func sameSite(_ href: String, siteURL: String) -> Bool {
        guard let u = URL(string: href), let h = u.host, u.scheme?.isEmpty == false else { return true }
        guard let base = URL(string: siteURL), let bh = base.host else { return true }
        func norm(_ s: String) -> String {
            let l = s.lowercased()
            return l.hasPrefix("www.") ? String(l.dropFirst(4)) : l
        }
        return norm(h) == norm(bh)
    }

    /// 「已存在」提示页 -> 成功结果（尽力带上已有种子的详情链接，供后续推送下载器）。
    /// detailPattern = 本站详情链接正则（TTG 是 /t/<id>/，默认 details.php?id=）。
    static func duplicateOutcome(body: String, uploadURL: String,
                                 detailPattern: String = "(?:details|torrents)\\.php\\?id=\\d+",
                                 releaseName: String = "",
                                 torrentTitles: [String: String] = [:]) -> UploadOutcome? {
        let link = "(?:" + detailPattern + ")"
        // 注释块里常整段躺着横幅广告（实测猫站在页首注释着一条指向 Banner 图的 /details.php?id=2257）
        let page = HTMLUtil.stripComments(body)
        var existingURL: String?
        var existingTitle: String?
        func take(_ a: (href: String, text: String)?) {
            guard existingURL == nil, let a else { return }
            let resolved = HTMLUtil.resolveURL(HTMLUtil.decodeEntities(a.href),
                                               against: URL(string: uploadURL)!)
            guard Self.sameSite(resolved, siteURL: uploadURL) else { return }
            existingTitle = a.text.isEmpty ? nil : a.text
            existingURL = resolved
        }
        // 1) 站点写在「已存在」提示块里的那条种子（猫站是 <table class="torrent-exists-tbl">，
        //    一行 Torrent Name 直接给出站内那条的链接）：这就是站点认定的那条重复种子
        take(Self.bestDetailAnchor(in: Self.existingTorrentBlock(page) ?? "",
                                   link: link, releaseName: releaseName))
        // 2) 提示页把已有种子展开成它自己的下载链接：织梦那次下载链接指向真种子 382434，
        //    而页面上唯一的 details 链接是同剧另一版本 115285 WEB-DL。页面并列多个 id 时
        //    不能取排在最前那条（实测海胆推成了同片另一版本 28902）
        if existingURL == nil, detailPattern.contains("details"),
           let id = Self.duplicatePageTorrentID(page, releaseName: releaseName, titles: torrentTitles) {
            existingURL = HTMLUtil.resolveURL("details.php?id=" + id, against: URL(string: uploadURL)!)
        }
        // 3) 提示语之后那段里的详情链接，再退到整页：只认有锚文本的链接
        //    （横幅广告也写成 details.php?id=…，但它里面只有 <img>，没有文字）
        take(Self.bestDetailAnchor(in: Self.existingNoticeWindow(page) ?? page,
                                   link: link, releaseName: releaseName))
        if existingURL == nil, let m = HTMLUtil.group(page, "href=[\"']([^\"']*?" + link + "[^\"']*)[\"']"),
           !m.contains("userdetails"),
           Self.sameSite(HTMLUtil.resolveURL(HTMLUtil.decodeEntities(m),
                                             against: URL(string: uploadURL)!),
                         siteURL: uploadURL) {
            existingURL = HTMLUtil.resolveURL(HTMLUtil.decodeEntities(m), against: URL(string: uploadURL)!)
        }
        if existingURL == nil,
           let m = HTMLUtil.group(page, "(https?://[^\\s<>\"]+?" + link + "[^\\s<>\"]*)", group: 1),
           !m.contains("userdetails"), Self.sameSite(m, siteURL: uploadURL) {
            existingURL = m
        }
        if existingURL == nil,
           let m = HTMLUtil.group(page, "(?<![>\"\'=\\w])" + link + "(?:&[^\\s<>\"]*)?", group: 1),
           !m.contains("userdetails") {
            existingURL = HTMLUtil.resolveURL(m, against: URL(string: uploadURL)!)
        }
        var message = "站点回「种子已存在」，本次未新发种"
        if let t = existingTitle, !t.isEmpty { message += "（站内已有：\(t)）" }
        return UploadOutcome(success: true, message: message, detailURL: existingURL, alreadyExists: true)
    }

    /// 站点写明「已存在」那条种子的容器：class/id 里带 exist（实测猫站 torrent-exists-tbl）。
    /// 命中后截一段窗口，只用来限定挑链接的范围，不解析标签结构。
    static func existingTorrentBlock(_ html: String) -> String? {
        guard let r = html.range(
                of: #"<(?:table|div|td|p|span|font)\b[^>]*(?:class|id)="[^"]*exist[^"]*""#,
                options: [.regularExpression, .caseInsensitive]) else { return nil }
        return Self.textWindow(after: r.upperBound, in: html, length: 4000)
    }

    /// 没有这种容器时退回提示语之后的一小段：多数站把已有种子展开在提示语下面
    static func existingNoticeWindow(_ html: String) -> String? {
        for marker in ["该种子已存在", "种子已存在", "已经存在", "已经上传", "被人上传", "already exists"]
        where html.range(of: marker, options: .caseInsensitive) != nil {
            let r = html.range(of: marker, options: .caseInsensitive)!
            return Self.textWindow(after: r.upperBound, in: html, length: 2500)
        }
        return nil
    }

    private static func textWindow(after i: String.Index, in html: String, length: Int) -> String {
        let to = html.index(i, offsetBy: length, limitedBy: html.endIndex) ?? html.endIndex
        return String(html[i..<to])
    }

    /// 一段 HTML 里挑最像「那条种子」的详情链接：先要锚文本与本次发布名对得上的，
    /// 再退而取锚文本最长的（种子标题远长于「下一页」「猜你喜欢」这类导航文字）。
    static func bestDetailAnchor(in html: String, link: String,
                                 releaseName: String) -> (href: String, text: String)? {
        guard !html.isEmpty else { return nil }
        let anchors = HTMLUtil.anchorText(html, hrefPattern: link, includeTitle: true)
            .filter { !$0.href.contains("userdetails") && !$0.text.isEmpty }
        guard !anchors.isEmpty else { return nil }
        if !releaseName.isEmpty,
           let m = anchors.first(where: { searchNamesMatch($0.text, releaseName, tokenTolerant: true) }) {
            return m
        }
        return anchors.max { $0.text.count < $1.text.count }
    }

    /// 「已存在」页刮到的详情链接要验一遍：那页常并列同剧不同版本的种子。实测织梦
    /// （LuckPT 43834 小长门有希的消失 BD Remux）页面第一条是 115285 WEB-DL，
    /// 站内真正已有的那条是 382434 BD Remux——拿错就会把别的种子的 tracker 推给下载器。
    /// 版本对不上就把链接丢掉（流水线会回站内按名重查），实在查不到只报「没检索到」，不瞎推。
    func verifiedDuplicate(_ dup: UploadOutcome, info: ReleaseInfo, body: String) -> UploadOutcome {
        // 只要判成「已存在」就存档：链接抓错时只有这一页能说明站方到底回了什么
        let dump = dumpDebugHTML(body)
        guard let link = dup.detailURL, !link.isEmpty else {
            // 认不出已有种子是哪条：存下响应页（这类页各站长得不一样，没存档只能猜）
            var message = dup.message
            if let dump { message += "，响应页已存 \(dump)" }
            return UploadOutcome(success: true, message: message, detailURL: nil, alreadyExists: true)
        }
        guard let page = try? client.fetchHTML(link, referer: site.url) else { return dup }
        // 页面解析不出种子名（改版、要登录）时维持原判，别把对的链接也扔掉
        let found = ((try? parseDetail(html: page, detailURL: link))?.name ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if found.count >= 8 { duplicateHitTitle = found }
        guard found.count >= 8, Self.conflictingVersion(info.name, found) else { return dup }
        // 版本对不上不等于这条不算：站方常把同片几个版本并列在一页里，按发布名在同一页找回本次这条
        if let back = Self.matchingTorrentID(torrentTitles(on: page), releaseName: info.name),
           let mine = detailURL(forID: back.id) {
            duplicateHitTitle = back.title
            return UploadOutcome(success: true,
                                 message: "站点回「种子已存在」，本次未新发种（页面给的链接指向「\(found)」，"
                                        + "已按本次发布名改认 \(back.id)）",
                                 detailURL: mine, alreadyExists: true)
        }
        var message = "站点回「种子已存在」，本次未新发种（页面给的链接指向「\(found)」，与本次版本不同）"
        if let dump { message += "，响应页已存 \(dump)" }
        return UploadOutcome(success: true, message: message, detailURL: nil, alreadyExists: true)
    }

    /// 页面里「种子 id -> 该条种子的发布名」。默认空（多数站一页只讲一条种子）；
    /// 站方把同片多版本并列在一页的（海胆）由子类逐块解析
    func torrentTitles(on page: String) -> [String: String] { [:] }

    /// 站点给的 id->发布名 表里挑与本次发布对得上的那条（同页其它版本不算）
    static func matchingTorrentID(_ titles: [String: String], releaseName: String)
            -> (id: String, title: String)? {
        let usable = titles.filter { $0.value.count >= 8 }
        // 同片多版本可能有两三条都对得上（旧的多了个 2Audios 备注）：先要严格互含的那条
        if let exact = usable.first(where: { searchNamesMatch($0.value, releaseName) }) {
            return (exact.key, exact.value)
        }
        guard let loose = usable.first(where: { searchNamesMatch($0.value, releaseName, tokenTolerant: true) })
        else { return nil }
        return (loose.key, loose.value)
    }

    /// 页面上出现的所有种子 id（与 `pageTorrentID` 同一批线索）
    static func pageTorrentIDs(_ body: String) -> Set<String> {
        var ids: Set<String> = []
        for pat in [#"download\.php\?id=(\d+)"#, #"torrent_info\.php\?id=(\d+)"#] {
            ids.formUnion(HTMLUtil.allGroups(body, pat, group: 1))
        }
        return ids
    }

    /// 「已存在」响应页里本次这条种子的 id：页面只有一条种子时就是它；并列多条
    /// （同片多版本，实测海胆把 2020 年的 BDrip 排在最前）时只认发布名对得上的那条，
    /// 认不出返回 nil，留给调用方回站内按名重查
    static func duplicatePageTorrentID(_ page: String, releaseName: String,
                                       titles: [String: String] = [:]) -> String? {
        let ids = pageTorrentIDs(page)
        guard !ids.isEmpty else { return nil }
        if ids.count == 1 { return ids.first }
        return matchingTorrentID(titles, releaseName: releaseName)?.id
    }

    /// 两个发布名是否明显指向不同版本：两边都声明了介质 / 分辨率 / 编码 / 音频中的某一项，
    /// 值却对不上。有一边认不出就不下结论——宁可用站点给的链接，也不要把对的链接误判成错的。
    static func conflictingVersion(_ ours: String, _ theirs: String) -> Bool {
        let signals: [(String?, String?)] = [
            (QualityTokens.medium(from: ours, kind: nil), QualityTokens.medium(from: theirs, kind: nil)),
            (QualityTokens.standard(from: ours), QualityTokens.standard(from: theirs)),
            (QualityTokens.codec(fromName: ours), QualityTokens.codec(fromName: theirs)),
            (QualityTokens.audio(from: ours), QualityTokens.audio(from: theirs)),
            (discForm(ours), discForm(theirs)),
        ]
        return signals.contains { a, b in
            guard let a, let b else { return false }
            return a != b
        }
    }

    /// 名字里声明的介质形态：原盘/Remux 算 raw，BDRip/WebRip/HDTV 这类算 pressed。
    /// medium() 里 BDRip 仍归碟片系（各站选项按碟片归类），这一档只给版本冲突判定用：
    /// 「1080p Blu-ray AVC」与「BDRip 1080」是两条不同种子，别把别人的推给下载器
    static func discForm(_ name: String) -> String? {
        let n = name.lowercased()
        if ["bdrip", "brrip", "bd-rip", "webrip", "web-rip", "web dl", "web-dl", "hdtv",
            "dvdrip"].contains(where: { n.contains($0) }) { return "pressed" }
        if ["remux", "bdmv", "bluray", "blu-ray", "bdiso", "blu-ray iso"].contains(where: { n.contains($0) }) {
            return "raw"
        }
        return nil
    }

    /// 站点回「必填项目缺失」这类整份 POST 疑似未送达的签名
    static func looksLikeLostPOST(_ text: String) -> Bool {
        ["请填写必填项目", "请填写必填", "必填项目", "未收到种子文件"].contains { text.contains($0) }
    }

    /// 站点提示同名/同 hash 种子已存在（TTG 说「种子已经上传！」，多数站说「该种子已存在」）
    static func hasExistMarker(_ t: String) -> Bool {
        t.contains("已存在") || t.contains("已经存在") || t.contains("已经上传")
            || t.contains("上传过了") || t.contains("被人上传")
            || t.lowercased().contains("already exists") || t.lowercased().contains("already uploaded")
    }
}
