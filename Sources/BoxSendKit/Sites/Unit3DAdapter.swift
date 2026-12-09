import Foundation

/// Unit3D 家族 API 适配器（当前服务 M-Team 馒头）。
///
/// 馒头现网是 Spring 网关（api.m-team.cc）：一律 POST + `x-api-key` 头鉴权，
/// 响应 {code, message, data}，成功码是字符串 "0"（message=SUCCESS）；
/// 无效 Key -> {"code":1,"message":"key無效"}，缺凭证 -> {"code":401,...}。
/// 查询参数 `?api_key=` 已不被接受（一律 code=401），旧写法因此拿不到任何数据。
/// - 详情: POST /api/torrent/detail     （multipart: id）
/// - 种子: POST /api/torrent/genDlToken （multipart: id -> data 为一次性下载地址）
/// - 查重: POST /api/torrent/search     （json: pageNumber/pageSize/keyword）
/// - 发种: POST /api/torrent/createOredit  （multipart：file + 各字段；动画分类需 bangumi）
/// - Bangumi: POST /api/media/bangumi/search（multipart: keyword，站方代理的番组计划检索）
/// 注意：站方有频控（code=4「請求過於頻繁」），写入接口命中后会自动等待重试一次。
class Unit3DAdapter: SiteAdapter {
    let site: SiteConfig
    let client: HTTPClient
    let override: SiteOverride?
    let debugDir: String?

    init(site: SiteConfig, client: HTTPClient, debugDir: String? = nil) {
        self.site = site
        self.client = client
        self.override = site.overrides
        self.debugDir = debugDir
    }

    // MARK: - API 基础

    private var apiBase: String {
        (override?.apiBase ?? site.url).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
    private var apiKey: String {
        site.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
    /// 站方要求带 Origin（缺了会被 CORS 网关拒），x-api-key 为唯一鉴权方式
    private var apiHeaders: [String: String] {
        ["x-api-key": apiKey, "Accept": "application/json", "Origin": site.url]
    }
    private func guardKey() throws {
        guard !apiKey.isEmpty else {
            throw BoxSendError.badInput("\(site.name) 需配置 API Key（站点页「API Key」输入框，个人主页 -> 设置 -> API 中获取）")
        }
    }

    /// multipart 表单 POST：detail / genDlToken / createOredit 只吃 form-data，JSON 会返回「參數錯誤」
    @discardableResult
    private func apiFormRaw(_ path: String, _ fields: [HTTPClient.MultipartField],
                            files: [(name: String, filename: String, data: Data, mime: String)] = [],
                            referer: String? = nil) throws -> HTTPClient.Response {
        try guardKey()
        return try client.postMultipart(apiBase + path, fields: fields, files: files,
                                        referer: referer ?? site.url, extraHeaders: apiHeaders)
    }

    private func apiForm(_ path: String, _ fields: [String: String]) throws -> Any {
        let resp = try apiFormRaw(path, fields.map { HTTPClient.MultipartField($0.key, $0.value) })
        return try Self.unwrap(resp, url: apiBase + path, siteURL: site.url)
    }

    /// 站方频控（code=4「請求過於頻繁」）：等一会儿再试一次，别让批量任务白失败
    private func withThrottleRetry(_ body: () throws -> HTTPClient.Response) throws -> HTTPClient.Response {
        let first = try body()
        guard Self.isThrottled(first) else { return first }
        Thread.sleep(forTimeInterval: 5)
        return try body()
    }

    static func isThrottled(_ resp: HTTPClient.Response) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: resp.data) as? [String: Any],
              let msg = obj["message"] as? String else { return false }
        return msg.contains("過於頻繁") || msg.contains("过于频繁")
    }

    /// JSON POST
    private func apiJSON(_ path: String, _ object: [String: Any]) throws -> Any {
        try guardKey()
        let resp = try client.postJSON(apiBase + path, object: object, referer: site.url, extraHeaders: apiHeaders)
        return try Self.unwrap(resp, url: apiBase + path, siteURL: site.url)
    }

    private static func unwrap(_ resp: HTTPClient.Response, url: String, siteURL: String) throws -> Any {
        guard let obj = try? JSONSerialization.jsonObject(with: resp.data) as? [String: Any] else {
            throw BoxSendError.http(status: resp.status, url: url,
                                    body: String(data: resp.data.prefix(200), encoding: .utf8) ?? "")
        }
        let code = CookieCheck.apiCode(obj) ?? resp.status
        let msg = (obj["message"] as? String) ?? ""
        // 只把「鉴权类」失败判成 API Key 失效：401/403、"key無效"、网关的"無效的請求"；
        // 业务报错（如"Bangumi 條目無效"）不能算在 Key 头上，否则会把用户引到错误的排查方向
        let keyIssue = resp.status == 401 || resp.status == 403 || code == 401 || code == 403
            || msg.contains("key無效") || msg.contains("key无效")
            || msg == "無效的請求" || msg == "无效的请求"
        if keyIssue { throw BoxSendError.apiKeyInvalid(siteURL) }
        guard code == 0 || msg.uppercased() == "SUCCESS" else {
            throw BoxSendError.http(status: code, url: url, body: msg.isEmpty ? "HTTP \(resp.status)" : msg)
        }
        return obj["data"] ?? NSNull()
    }

    /// 从详情页链接/下载地址取种子 id（/detail/123、/torrents/123、?id=123）
    static func torrentID(_ url: String) -> String? {
        for pat in ["/detail/(\\d+)", "/torrents/(\\d+)", "[?&]id=(\\d+)"] {
            if let v = HTMLUtil.group(url, pat, options: []) { return v }
        }
        return nil
    }

    /// 站方结构化字段（imdb/豆瓣为完整链接）中提取 id
    private static func idFromLink(_ link: Any?, _ pattern: String) -> String? {
        guard let link = link as? String, !link.isEmpty else { return nil }
        return HTMLUtil.group(link, pattern)
    }

    private static func rowID(_ row: [String: Any]) -> String? {
        if let s = row["id"] as? String, !s.isEmpty { return s }
        if let i = row["id"] as? Int { return String(i) }
        if let d = row["id"] as? Double { return String(Int(d)) }
        return nil
    }

    // MARK: - 详情解析

    func fetchDetail(detailURL: String) throws -> ReleaseInfo {
        guard let id = Self.torrentID(detailURL), Int(id) != nil else {
            throw BoxSendError.badInput("无法解析 \(site.name) 详情链接: \(detailURL)")
        }
        let data = try apiForm("/api/torrent/detail", ["id": id])
        guard let t = data as? [String: Any] else {
            throw BoxSendError.badInput("torrent/detail 无数据（种子不存在或已删除？id=\(id)）")
        }
        let name = (t["name"] as? String) ?? ""
        let smallDescr = (t["smallDescr"] as? String) ?? ""
        let descr = (t["descr"] as? String) ?? ""
        let mediaInfo = (t["mediainfo"] as? String) ?? ""
        var size: Int64? = nil
        if let s = t["size"] as? Int64 { size = s }
        else if let s = t["size"] as? Double { size = Int64(s) }
        else if let s = t["size"] as? String, let v = Int64(s) { size = v }
        // imdb / 豆瓣优先用站方结构化字段，回落到名称与正文
        let imdb = Self.idFromLink(t["imdb"], "(tt\\d{5,13})")
            ?? HTMLUtil.firstMatch(name + " " + descr, "tt\\d{5,13}")
        let douban = Self.idFromLink(t["douban"], "subject/(\\d+)")
            ?? HTMLUtil.group(descr, "douban\\.com/subject/(\\d+)")
        let catID = (t["category"] as? Int) ?? Int((t["category"] as? String) ?? "")
        // 站方分类优先；分类认不出时按名称 + 外链判体裁（别让电影落到「其他」）
        let kind = Self.categoryKind(catID)
            ?? ReleaseKind.infer(from: name, imdb: imdb, douban: douban)
        // 站方标签（labelsNew: ["中字"]）比正文猜词可靠；副标题优先站方 smallDescr
        let labels = ((t["labelsNew"] as? [String]) ?? []).filter { !$0.isEmpty }
        let subtitleText = !smallDescr.isEmpty ? smallDescr
            : (labels.isEmpty ? Self.subtitle(from: descr) : labels.joined(separator: " "))
        var info = ReleaseInfo(
            siteID: site.id, detailURL: detailURL, name: name, descr: descr,
            imdb: imdb, douban: douban, size: size, kind: kind,
            torrentName: name + ".torrent",
            // 下载地址一次性有效，占位记录 id，下载时现取 genDlToken
            torrentURL: apiBase + "/api/torrent/genDlToken?id=" + id,
            isForbidReseed: false, subtitle: subtitleText,
            genre: "", mediainfo: mediaInfo, region: "",
            bangumi: (t["bangumi"] as? String) ?? "")
        if ["禁转", "禁止转载", "JZ"].contains(where: { name.contains($0) || descr.contains($0) }) {
            info.isForbidReseed = true
        }
        return info
    }

    // MARK: - 下载

    func downloadTorrentFile(_ info: ReleaseInfo) throws -> (data: Data, filename: String) {
        try guardKey()
        guard let id = Self.torrentID(info.detailURL) ?? Self.torrentID(info.torrentURL) else {
            throw BoxSendError.badInput("无法解析 \(site.name) 种子 id：\(info.detailURL)")
        }
        guard let link = try apiForm("/api/torrent/genDlToken", ["id": id]) as? String,
              link.hasPrefix("http") else {
            throw BoxSendError.badInput("\(site.name) genDlToken 未返回下载地址（种子可能已被删除）")
        }
        let resp = try client.get(link, referer: info.detailURL)
        if resp.status == 401 || resp.status == 403 { throw BoxSendError.apiKeyInvalid(site.url) }
        if resp.status >= 400 {
            throw BoxSendError.http(status: resp.status, url: link,
                                    body: String(data: resp.data.prefix(200), encoding: .utf8) ?? "")
        }
        guard Bencode.infoHash(resp.data) != nil else {
            let head = String(data: resp.data.prefix(80), encoding: .utf8) ?? ""
            throw BoxSendError.badInput(".torrent 不是有效 bencode（\(resp.data.count) bytes，开头: \(head)），API Key 或种子可能失效")
        }
        return (resp.data, info.torrentName)
    }

    // MARK: - 查重

    func searchExists(_ info: ReleaseInfo) throws -> String? {
        try guardKey()
        // 名称搜索（imdb/豆瓣在馒头不一定录入，名称更可靠）
        // 整名检索对长标题常一条也不返（实测馒头），再补「去标点、取前几个词」的查询词
        var queries: [[String: Any]] = [["keyword": info.name]]
        if let soft = NexusPHPAdapter.wordQuery(info.name), soft != info.name {
            queries.append(["keyword": soft])
        }
        for q in queries {
            var body = q
            body["pageNumber"] = 1
            body["pageSize"] = 50
            guard let data = try? apiJSON("/api/torrent/search", body) else { continue }
            dumpDebug(data, tag: "search")
            if let hit = searchHit(data, releaseName: info.name) { return hit }
        }
        return nil
    }

    /// 检索响应里的行是否就是本次这条发布：命中即给出详情链接
    private func searchHit(_ data: Any, releaseName: String) -> String? {
        guard let page = data as? [String: Any], let rows = page["data"] as? [[String: Any]] else { return nil }
        for row in rows {
            guard let n = row["name"] as? String, let id = Self.rowID(row), !id.isEmpty else { continue }
            if NexusPHPAdapter.searchNamesMatch(n, releaseName, tokenTolerant: true) {
                return site.url + "detail/" + id
            }
        }
        return nil
    }

    /// 接口响应存档（查重没命中时，只有这份能说明站方到底返回了什么）
    private func dumpDebug(_ obj: Any, tag: String) {
        guard let dir = debugDir,
              let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted]) else { return }
        let root = (dir as NSString).appendingPathComponent("debug")
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        let path = (root as NSString).appendingPathComponent("\(tag)-\(site.id)-\(Int(Date().timeIntervalSince1970)).json")
        try? d.write(to: URL(fileURLWithPath: path))
    }

    // MARK: - 上传（转种）

    func upload(_ info: ReleaseInfo, torrentData: Data, filename: String) throws -> UploadOutcome {
        // 站方连包内文件名一起查：不合规矩就在发请求之前停下，别传一半被拒
        try Self.guardTorrentNames(torrentData, siteName: site.name)
        let fields = try uploadFields(info)
        let torrentName = Self.uploadFilename(info.name.isEmpty ? filename : info.name)
        let path = "/api/torrent/createOredit"
        let resp: HTTPClient.Response
        do {
            resp = try withThrottleRetry {
                try self.apiFormRaw(path, fields,
                                    files: [(name: "file", filename: torrentName,
                                             data: torrentData, mime: "application/x-bittorrent")],
                                    referer: site.url + "upload")
            }
        }
        // 站方对同 infohash 的兜底查重：算成功，但交给流水线按「已存在」处理
        if let msg = Self.apiMessage(resp), msg.contains("已存在") {
            return UploadOutcome(success: true, message: "站点提示已存在（\(msg)）",
                                 detailURL: try? searchExists(info), alreadyExists: true)
        }
        let data = try Self.unwrap(resp, url: apiBase + path, siteURL: site.url)
        let id = (data as? [String: Any]).flatMap { Self.rowID($0) } ?? ""
        return UploadOutcome(success: true, message: "发布成功",
                             detailURL: id.isEmpty ? nil : site.url + "detail/" + id)
    }

    func previewUploadFields(_ info: ReleaseInfo) throws -> [(String, String)] {
        var out: [(String, String)] = [("file", Self.uploadFilename(info.name))]
        out += try uploadFields(info).map { ($0.name, $0.value) }
        return out
    }

    /// 发种字段：站方必填 file/name/descr/category，动画分类另需 bangumi
    func uploadFields(_ info: ReleaseInfo) throws -> [HTTPClient.MultipartField] {
        try guardKey()
        let cat = Self.uploadCategory(for: info)
        var fields: [HTTPClient.MultipartField] = [
            .init("category", String(cat)),
            .init("name", Self.uploadTitle(info)),
            .init("descr", uploadDescr(info)),
            .init("scope", "NORMAL"),
            .init("anonymous", "false"),
        ]
        if !info.subtitle.isEmpty { fields.append(.init("smallDescr", String(info.subtitle.prefix(250)))) }
        if !info.mediainfo.isEmpty { fields.append(.init("mediainfo", info.mediainfo)) }
        fields += qualityFields(info)
        if let imdb = info.imdb { fields.append(.init("imdb", Self.imdbLink(imdb))) }
        if let douban = info.douban { fields.append(.init("douban", Self.doubanLink(douban))) }
        let labels = Self.labels(for: info)
        if !labels.isEmpty { fields.append(.init("labelsNew", labels.joined(separator: ","))) }
        if Self.animeCategories.contains(cat) {
            guard let link = resolveBangumi(info) else {
                throw BoxSendError.badInput("\(site.name) 动画分类必须填 Bangumi 条目链接：按标题"
                    + "\(Bangumi.searchKeywords(from: info).prefix(2).joined(separator: "、"))"
                    + "检索番组计划无匹配条目，请到发种页手动填写")
            }
            fields.append(.init("bangumi", link))
        }
        return fields
    }

    /// 站方 media/bangumi/search 检索（发种页同一个数据源），失败不阻断发种
    func resolveBangumi(_ info: ReleaseInfo) -> String? {
        Bangumi.resolve(info) { keyword in
            guard let data = try? self.apiForm("/api/media/bangumi/search", ["keyword": keyword]),
                  let rows = data as? [[String: Any]] else { return [] }
            return rows.compactMap { Bangumi.Candidate(row: $0) }
        }?.link
    }

    // MARK: - 列表（尽力而为：搜索接口取最新）

    func fetchTorrentList() throws -> [ReleaseInfo] {
        try guardKey()
        let data = try apiJSON("/api/torrent/search", ["pageNumber": 1, "pageSize": 30])
        guard let page = data as? [String: Any], let rows = page["data"] as? [[String: Any]] else { return [] }
        var out: [ReleaseInfo] = []
        for row in rows {
            guard let n = row["name"] as? String, let tid = Self.rowID(row) else { continue }
            out.append(ReleaseInfo(siteID: site.id, detailURL: site.url + "detail/" + tid,
                                   name: n, kind: ReleaseKind.infer(from: n)))
        }
        return out
    }

    // MARK: - 分类映射（馒头站方分类编号；未收录的 id 交回名称推断）

    static func categoryKind(_ id: Int?) -> ReleaseKind? {
        guard let id else { return nil }
        switch id {
        case 401, 419, 420, 421, 439: return .movie             // 电影各档
        case 402, 403, 435, 438: return .series                  // 影剧/综艺
        case 404: return .documentary                            // 纪录
        case 405, 453: return .anime                             // 动画（453 为站方新增动画分类）
        case 406, 434, 442: return .music                        // 演唱/无损音乐/有声书
        case 407: return .sports                                 // 运动
        case 409: return .other                                  // Misc
        default: return nil
        }
    }

    /// 站方动画分类（发种页只有这两类要求 Bangumi 链接）
    static let animeCategories: Set<Int> = [405, 453]

    /// 发种分类：电影/影剧/动画再按介质与分辨率分档
    /// （419 电影/HD、421 电影/BluRay、439 电影/Remux、420 电影/DVDiSo、401 电影/SD；
    ///  影剧对应 402/438/435/403；动画分 405 与 453 动画/BluRay）
    static func uploadCategory(for info: ReleaseInfo) -> Int {
        let medium = QualityTokens.medium(from: info.name, kind: info.kind, mediainfo: info.mediainfo,
                                              sourceMedium: info.sourceMedium) ?? ""
        let std = QualityTokens.standard(from: info.name) ?? ""
        let n = info.name.uppercased()
        // 碟片形态看发布名而不是 medium token：x264/x265 压制的蓝盘 token 是「压制」，
        // 站方仍把它放进 BluRay 档（站方自己的 1080p BluRay AVC 影剧就在 438）
        let isRemux = n.contains("REMUX")
        let isDisc = isRemux || ["BLURAY", "BLU-RAY", "BDMV", "BDRIP", "BRRIP", "UHD", "BDISO"]
            .contains { n.contains($0) }
        switch info.kind ?? .other {
        case .movie:
            if isRemux { return 439 }
            if isDisc { return 421 }
            if medium == "dvd" { return n.contains("ISO") ? 420 : 401 }
            if std == "sd" { return 401 }
            return 419
        case .series, .tvshow:
            if isDisc { return 438 }
            if medium == "dvd" { return n.contains("ISO") ? 435 : 403 }
            if std == "sd" { return 403 }
            return 402
        case .anime:
            return isDisc ? 453 : 405
        default:
            return categoryID(for: info.kind)
        }
    }

    // MARK: - 质量型下拉（视频编码 / 音频编码 / 分辨率 / 媒介 / 来源）

    /// 站方字典接口（属性 -> POST 路径）。id 由站方维护（AV1、VP8/9 都是 2024 年才加的），
    /// 写死会随站点更新失效，所以每个属性拉一次并缓存，交给 QualityMatcher 动态匹配。
    private static let listPaths: [String: String] = [
        "medium": "/api/torrent/mediumList",
        "standard": "/api/torrent/standardList",
        "codec": "/api/torrent/videoCodecList",
        "audiocodec": "/api/torrent/audioCodecList",
        "source": "/api/torrent/sourceList",
    ]

    /// 字典接口拉不到时的兜底 id（2026-10 与站方字典核对）
    static let fallbackOptionIDs: [String: [String: Int]] = [
        "medium": ["bluray": 1, "uhdbd": 1, "uhdbd8k": 1, "remux": 3, "encode": 7, "minibd": 4,
                   "hdtv": 5, "dvd": 6, "cd": 8, "webdl": 10, "webrip": 10, "track": 9,
                   "uhd": 7, "uhd8k": 7],
        "standard": ["1080p": 1, "1080i": 2, "720p": 3, "sd": 5, "2160p": 6, "8k": 7, "1440p": 1],
        "codec": ["avc": 1, "hevc": 16, "vc1": 2, "mpeg2": 4, "xvid": 3, "av1": 19, "vp9": 21],
        "audiocodec": ["flac": 1, "ape": 2, "dts": 3, "mp3": 4, "mp2": 4, "ogg": 5, "aac": 6,
                       "other": 7, "ac3": 8, "truehd": 9, "truehd atmos": 10, "dtsma": 11,
                       "eac3": 12, "eac3 atmos": 13, "pcm": 14, "lpcm": 14, "wav": 15,
                       "dtsbr": 11, "dtsc": 3, "dtsx": 3, "m4a": 6, "opus": 5],
    ]

    /// 来源字典（Bluray=1 / DVD=3 / Remux=4 / HDTV-TV=5 / Other=6 / Web-DL=8 / CD=10）
    static let fallbackSourceIDs: [String: Int] = [
        "bluray": 1, "uhdbd": 1, "uhdbd8k": 1, "dvd": 3, "remux": 4, "hdtv": 5,
        "other": 6, "webdl": 8, "webrip": 8, "cd": 10, "track": 10, "encode": 6,
        "uhd": 6, "uhd8k": 6,
    ]

    private static var listsCache: [String: [(value: String, label: String)]] = [:]
    private static let listsLock = NSLock()

    /// 清空字典缓存（测试用；站方改了选项表时也可以靠重启进程生效）
    static func resetOptionCache() {
        listsLock.lock()
        defer { listsLock.unlock() }
        listsCache = [:]
    }

    /// 站方某属性的选项表；拉不到返回空表（调用方用兜底 id）
    private func qualityOptions(_ attr: String) -> [(value: String, label: String)] {
        Self.listsLock.lock()
        defer { Self.listsLock.unlock() }
        if let hit = Self.listsCache[attr] { return hit }
        guard let path = Self.listPaths[attr],
              let rows = (try? apiJSON(path, [:])) as? [[String: Any]] else { return [] }
        let opts = rows.compactMap { row -> (value: String, label: String)? in
            guard let id = Self.rowID(row) else { return nil }
            let label = (row["name"] as? String) ?? (row["nameChs"] as? String)
                ?? (row["nameEng"] as? String) ?? ""
            return label.isEmpty ? nil : (id, label)
        }
        if !opts.isEmpty { Self.listsCache[attr] = opts }
        return opts
    }

    /// 视频编码 / 音频编码 / 分辨率 / 媒介 / 来源：站方字典动态匹配，字典缺失时用兜底 id
    private func qualityFields(_ info: ReleaseInfo) -> [HTTPClient.MultipartField] {
        let medium = QualityTokens.medium(from: info.name, kind: info.kind, mediainfo: info.mediainfo,
                                              sourceMedium: info.sourceMedium)
        let std = QualityTokens.standard(from: info.name)
        let ctx = QualityMatcher.Context(
            isUHD: ["2160p", "8k"].contains(std ?? ""),
            isDIY: QualityTokens.isDIYRelease(info),
            isDisc: ["bluray", "uhdbd", "uhdbd8k", "remux", "dvd"].contains(medium ?? ""))
        var out: [HTTPClient.MultipartField] = []
        func pick(field: String, attr: String, token: String?) {
            guard let token else { return }
            guard let v = QualityMatcher.match(token: token, attr: attr,
                                               options: qualityOptions(attr), ctx: ctx)
                ?? Self.fallbackOptionIDs[attr]?[token].map(String.init) else { return }
            out.append(.init(field, v))
        }
        pick(field: "medium", attr: "medium", token: medium)
        pick(field: "standard", attr: "standard", token: std)
        pick(field: "videoCodec", attr: "codec", token:
            QualityTokens.codec(from: info.name, mediainfo: info.mediainfo))
        pick(field: "audioCodec", attr: "audiocodec", token: QualityTokens.audio(from: info.name, mediainfo: info.mediainfo))
        if let src = Self.sourceValue(forMedium: medium, options: qualityOptions("source")) {
            out.append(.init("source", src))
        }
        return out
    }

    /// 来源按媒介取（站方来源表：Bluray / Remux / Web-DL / HDTV-TV / DVD / CD / Other）
    static func sourceValue(forMedium medium: String?,
                            options: [(value: String, label: String)]) -> String? {
        let keys: [String: [String]] = [
            "bluray": ["bluray"], "uhdbd": ["bluray"], "uhdbd8k": ["bluray"],
            "remux": ["remux"], "webdl": ["webdl", "web"], "webrip": ["webdl", "web"],
            "hdtv": ["hdtv"], "dvd": ["dvd"], "cd": ["cd"], "track": ["cd"],
        ]
        for kw in keys[medium ?? ""] ?? ["other"] {
            if let hit = options.first(where: {
                $0.value != "0" && QualityMatcher.normalize($0.label).contains(kw)
            }) { return hit.value }
        }
        if let other = options.first(where: {
            QualityMatcher.isOtherLabel(QualityMatcher.normalize($0.label))
        }) { return other.value }
        return Self.fallbackSourceIDs[medium ?? "other"].map(String.init) ?? "6"
    }

    /// 站方标签（标签为自由文本，只提交能确定的规范标签）
    static func labels(for info: ReleaseInfo) -> [String] {
        let tags = QualityTokens.canonicalTags(info)
        var out: [String] = []
        if tags.contains("chinese_sub") { out.append("中字") }
        if tags.contains("forbid") { out.append("禁转") }
        if tags.contains("limited") { out.append("限转") }
        if tags.contains("diy") { out.append("DIY") }
        return out
    }

    /// 主标题：源站详情页主标题（点分文件名换成空格，站方不允许下划线）
    static func uploadTitle(_ info: ReleaseInfo) -> String {
        ReleaseTitle.rewrite(info.name)
            .replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func imdbLink(_ s: String) -> String {
        s.hasPrefix("http") ? s : "https://www.imdb.com/title/\(s)/"
    }

    static func doubanLink(_ s: String) -> String {
        s.hasPrefix("http") ? s : "https://movie.douban.com/subject/\(s)/"
    }

    /// 发种文件名：与种子的 info.name 对齐，只留站方接受的字符（站方连中文名都不要）
    static func uploadFilename(_ base: String) -> String {
        let cleaned = SiteFileName.asciiName(base)
        return (cleaned.count >= 4 ? cleaned : "boxsend") + ".torrent"
    }

    // MARK: - 上传前：种子内部文件名的站方规矩

    /// 站方按 Windows 那套禁令校验包内文件名：中文合法，`<>:"/\|?*` 与控制字符不合法。
    /// 源站那条「南家三姐妹 再来一碗.Minami-ke: Okawari…mkv」带冒号，整单被打回
    /// 「種子檔案含有非法檔名」。
    /// **不自动改名**：改了包内文件名，info hash 就变，下载器手里那批文件对不上号，
    /// 加进去会显示丢文件、整份重下（实测如此）。宁可报错，让人自己决定改不改。
    /// 返回不合法的条目名（按出现顺序去重，UTF-8 解码后给人看）
    static func illegalTorrentNames(_ data: Data) -> [String] {
        guard let root = BValue.decode(data), case .dict(let infoPairs) = root.dict("info") else {
            return []
        }
        var out: [String] = []
        func offer(_ b: Data) {
            guard !SiteFileName.illegalChars(b).isEmpty else { return }
            let shown = String(decoding: b, as: UTF8.self)
            if !out.contains(shown) { out.append(shown) }
        }
        // path 是字符串列表；unpaired 编码里一段是 [utf8, 原字节] 两个串
        func segs(_ v: BValue) {
            guard case .list(let xs) = v else { return }
            for seg in xs {
                if let inner = seg.listValues { inner.compactMap { $0.bytesValue }.forEach(offer) }
                else if let b = seg.bytesValue { offer(b) }
            }
        }
        for (k, v) in infoPairs {
            switch String(decoding: k, as: UTF8.self) {
            case "name", "name.utf-8":
                if let b = v.bytesValue { offer(b) }
            case "files":
                if case .list(let xs) = v { for e in xs { if let p = e.dict("path") { segs(p) } } }
            default: break
            }
        }
        return out
    }

    /// 包内文件名不合站方规矩就别传：说清是哪几个名字、卡在哪个字符、手动发种能改成什么
    private static func guardTorrentNames(_ data: Data, siteName: String) throws {
        let bad = illegalTorrentNames(data)
        guard let first = bad.first else { return }
        let chars = SiteFileName.illegalChars(Data(first.utf8)).map(String.init)
            .joined(separator: " ")
        var msg = "\(siteName) 不接受种子内的文件名「\(abbrev(first))」：含站方禁止字符 \(chars)。"
        if let fixed = SiteFileName.legalComponent(Data(first.utf8)) {
            msg += "手动发种时可改成「\(abbrev(String(decoding: fixed, as: UTF8.self)))」。"
        }
        if bad.count > 1 { msg += "同类还有 \(bad.count - 1) 处。" }
        msg += "不代改：改名会换 info hash，下载器认不出手里那批文件、要整份重下。"
        throw BoxSendError.badInput(msg)
    }

    /// 名字太长会挤爆站点卡片：中间省略，留最能认出来的两头
    private static func abbrev(_ s: String, _ keep: Int = 60) -> String {
        guard s.count > keep else { return s }
        return "\(s.prefix(keep / 2))…\(s.suffix(keep / 2 - 1))"
    }

    /// 简介：站方存的是 BBCode（站台上每条种子的 descr 都是 `[img]`/`[url=]`/`[quote]`/`[color]`，
    /// 没有一条带 HTML 标签），发 HTML 过去由站方转 BBCode，而那一转是有损的：
    /// 带 `onload`/`onerror`/`data-zoomable` 的 `<img>` 会整枚被丢掉（海报和三张截图一起没）、
    /// `<a>` 被压成纯文本（链接没了，查询串里的 `&` 还变成 `&amp;` 或 `@`）、
    /// `&nbsp;` 原样留在正文里。所以这里自己转，站方照单存。
    /// 站点 override 写明 `descrFormat: "html"` 时才发 HTML（Unit3D 分支站里有真吃 HTML 的）。
    func uploadDescr(_ info: ReleaseInfo) -> String {
        let who = info.sourceName.isEmpty ? info.siteID : info.sourceName
        if override?.descrFormat == "html" {
            let html = Self.buildDescr(info.descr, sourceHost: info.detailURL)
            if !html.isEmpty { return info.extraQuoteHTML + html }
            return info.extraQuoteHTML + "转载自\(who)，感谢发布者。"
        }
        guard let base = URL(string: info.detailURL) ?? URL(string: site.url) else {
            let html = Self.buildDescr(info.descr, sourceHost: info.detailURL)
            return html.isEmpty ? info.extraQuoteHTML + NexusPHPAdapter.fallbackDescr(info)
                                : info.extraQuoteHTML + html
        }
        // 与中文站家族同一套预处理：海报 div 与正文里那张独立海报图去重、清掉 <legend> 标签名
        let pre = NexusPHPAdapter.preprocessDescription(info.descr, base: info.detailURL,
                                                        dropScreenshots: false)
        var body = BBCode.fromHTML(pre, base: base)
        // 同一张图在源页出现两次（海报 div + 正文）时 BBCode 里也只剩一条
        body = Self.dedupImgLines(body)
        if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return info.extraQuoteBBCode + NexusPHPAdapter.fallbackDescr(info)
        }
        if !info.extraQuoteText.isEmpty,
           let merged = NexusPHPAdapter.mergeIntoLeadingQuote(source: info.extraQuoteText, text: body) {
            return merged
        }
        return info.extraQuoteBBCode + body
    }

    /// 去掉重复的 `[img]URL[/img]` 行：源页常把海报同时放在主题海报块和正文里，
    /// 转成 BBCode 就是两条一模一样的图片行，站台上会连着显示两张。保留第一处。
    static func dedupImgLines(_ bbcode: String) -> String {
        var seen = Set<String>()
        var out: [String] = []
        for line in bbcode.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.hasPrefix("[img]"), t.lowercased().hasSuffix("[/img]"), t.count > "[img][/img]".count {
                if !seen.insert(t.lowercased()).inserted { continue }
            }
            out.append(line)
        }
        return out.joined(separator: "\n")
    }

    static func apiMessage(_ resp: HTTPClient.Response) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: resp.data) as? [String: Any] else { return nil }
        return obj["message"] as? String
    }

    static func categoryID(for kind: ReleaseKind?) -> Int {
        switch kind {
        case .movie: return 421
        case .series: return 402
        case .anime: return 405
        case .documentary: return 404
        case .music: return 434
        case .tvshow: return 402
        case .sports: return 407
        case .other, nil: return 409
        }
    }

    /// 副标题：简介中"字幕/中字"行（尽力而为）
    static func subtitle(from descr: String) -> String {
        let text = HTMLUtil.stripTags(descr)
        for line in text.split(separator: "\n") {
            let l = line.trimmingCharacters(in: .whitespaces)
            if l.contains("中字") || l.contains("简中") || l.contains("繁中") || l.contains("中英")
                || l.contains("日字") || l.contains("韩字") || l.contains("字幕") {
                return String(l.prefix(40))
            }
        }
        return ""
    }

    /// 简介清洗：去脚本/样式、源站链接转文本、图片绝对化、压缩空行（Unit3D 用 HTML 简介）
    static func buildDescr(_ html: String, sourceHost: String) -> String {
        var s = html
        s = HTMLUtil.replaceMatches(s, "<(script|style)[^>]*>.*?</\\1>",
                           options: [.dotMatchesLineSeparators, .caseInsensitive]) { _ in "" }
        if let host = try? URL(string: sourceHost)?.host() {
            // 逐段转义再拼。整串过一次 escapedPattern 会把手写的 "\." 里的反斜杠
            // 再转义一遍，正则变成要求正文里真有个反斜杠，这条规则一条都命中不了。
            let hostPat = host.split(separator: ".")
                .map { NSRegularExpression.escapedPattern(for: String($0)) }
                .joined(separator: "[.]?")
            let re = try! NSRegularExpression(pattern: "<a\\s[^>]*href=[\"'](?:https?://)?(?:www\\.)?\(hostPat)(?:/[^\"']*)?[\"'][^>]*>(.*?)</a>", options: [.dotMatchesLineSeparators, .caseInsensitive])
            s = HTMLUtil.replaceMatches(s, re.pattern, options: [.dotMatchesLineSeparators, .caseInsensitive]) { m in
                HTMLUtil.stripTags(String(s[Range(m.range(at: 1), in: s)!]))
            }
        }
        if let base = URL(string: sourceHost) {
            let imgRe = try! NSRegularExpression(pattern: "<img\\s[^>]*src=[\"']([^\"']+)[\"']", options: .caseInsensitive)
            s = HTMLUtil.replaceMatches(s, imgRe.pattern, options: .caseInsensitive) { m in
                let orig = String(s[Range(m.range, in: s)!])
                let src = String(s[Range(m.range(at: 1), in: s)!])
                guard !src.hasPrefix("http") else { return orig }
                let abs = base.absoluteString + (src.hasPrefix("/") ? src : "/" + src)
                return orig.replacingOccurrences(of: "src=\"\(src)\"", with: "src=\"\(abs)\"")
            }
        }
        s = s.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
