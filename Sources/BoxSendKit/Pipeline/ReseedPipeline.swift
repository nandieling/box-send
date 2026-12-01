import Foundation

/// 转种 + 推下载器 流水线
/// 源站详情 -> 解析 -> (禁转检查) -> 逐目标站查重/上传 -> 推下载器(按源站限速)
public final class ReseedPipeline {
    let config: AppConfig
    let cookies: CookieStore
    let client: HTTPClient
    let state: StateStore
    let downloader: Downloader

    public init(config: AppConfig, cookies: CookieStore, state: StateStore, downloader: Downloader) {
        // 显式列入 targetSites 的站视为启用（内置表新站默认 enabled=false，
        // 避免"勾选了目标却因未启用被跳过"）
        var c = config
        c.sourceSites = c.sourceSites.map { site in
            var site = site
            if c.targetSites.contains(site.id) && !site.enabled { site.enabled = true }
            return site
        }
        self.config = c
        self.cookies = cookies
        self.client = HTTPClient(cookies: cookies, userAgent: config.userAgent)
        self.state = state
        self.downloader = downloader
    }

    /// 目标站种子详情页链接补全：旧版 state 里存过相对链接（details.php?id=1），
    /// 直接当 URL 用会 unsupported URL，按站点主页补成绝对地址
    func absoluteTargetURL(_ siteID: String, _ url: String) -> String {
        guard !url.lowercased().hasPrefix("http"), let base = config.site(siteID)?.url,
              let u = URL(string: base) else { return url }
        return HTMLUtil.resolveURL(url, against: u)
    }

    /// 存过的站内链接还是不是这个站的：早期版本会把「已存在」响应页里回显的**外站**链接
    /// （简介里写的源站/其它站种子页）当成站内那条存下来，之后每次重跑都拿本站适配器
    /// 去解析那个外站页面，推送永远失败（实测高清极光存过 u2.dmhy.org 的种子页）。
    /// 认不出的一律放行，别把对的链接误丢掉。
    static func linkBelongsToSite(_ url: String, siteURL: String?) -> Bool {
        guard let u = URL(string: url), let h = u.host, u.scheme?.isEmpty == false,
              let base = siteURL, let bh = URL(string: base)?.host else { return true }
        func norm(_ s: String) -> String {
            let l = s.lowercased()
            return l.hasPrefix("www.") ? String(l.dropFirst(4)) : l
        }
        return norm(h) == norm(bh)
    }

    /// 源站种子推下载器（按源站限速）。失败只记事件不抛出：转种与推下载器互不依赖，
    /// 下载器连不上时也应该把种先发到目标站。
    /// 这一行讲的是「源站种子」，文案统一用获取（源站种子获取中… / 源站种子已获取），
    /// 和目标站卡片上的推送区分开，免得看着像目标站已经推完。
    /// 上传给目标站的 .torrent 文件名：非 ASCII（中文片名）去掉，多余标点收成点，
    /// 擦得没剩几个字就改用提交给目标站的主标题。站点校验只认 ASCII，
    /// 文件名与主标题对不上反而更容易被判「无效」
    static func uploadFilename(_ source: String, title: String) -> String {
        SiteFileName.uploadName(source, title: title)
    }

    private func pushSourceTorrent(torrentData: Data, filename: String, upLimit: Int64,
                                   release: ReleaseInfo, opts: Options, report: inout Report) {
        if state.isPushed(key: release.dedupKey) {
            report.pushed = true
            report.pushID = "already pushed"
            state.note("push: 已推送过，跳过: \(release.summary)")
            opts.onSourcePush?(SiteStatus(siteID: release.siteID, text: "源站种子已获取", phase: .done,
                                          detail: "此前已获取过"))
            return
        }
        opts.onSourcePush?(SiteStatus(siteID: release.siteID, text: "源站种子获取中…", phase: .working))
        do {
            let result = try downloader.addTorrent(
                data: torrentData, filename: filename,
                savePath: config.reseedDownloader.savePath,
                category: config.reseedDownloader.category,
                skipChecking: config.reseedDownloader.skipChecking,
                upLimit: upLimit
            )
            report.pushed = true
            report.pushID = result.id
            state.markPushed(key: release.dedupKey, id: result.id)
            var note = "push OK \(release.summary) upLimit=\(upLimit)"
            if !result.note.isEmpty { note += " [\(result.note)]" }
            state.note(note)
            opts.onSourcePush?(SiteStatus(siteID: release.siteID, text: "源站种子已获取", phase: .done,
                                          detail: result.note))
        } catch {
            state.note("push FAIL \(release.summary): \(error.localizedDescription)")
            report.pushes.append((release.siteID, false, "源站种子获取失败：\(error.localizedDescription)"))
            opts.onSourcePush?(SiteStatus(siteID: release.siteID, text: "源站种子获取失败", phase: .failed,
                                          detail: error.localizedDescription))
        }
    }

    /// 逐目标站推送该站自己的 .torrent（转完一站就推一站，不等整组）
    /// 各站 .torrent 的 tracker 不同、info hash 通常也不同，在 qB 中是独立种子；
    /// 按目标站限速（分组/站点 upLimit），避免某一站上传过快被封。
    private func pushTargetSite(siteID: String, detailURL: String, seedPreexisting: Bool,
                                stateKey: String, debugDir: String, opts: Options, report: inout Report) {
        let pushKey = "\(siteID)#\(detailURL)"
        opts.onSitePush?(SiteStatus(siteID: siteID, text: "推送中…", phase: .working, url: detailURL))
        // 本次没新发种的站提示「推送已有种子」，让用户分清推的是刚发的还是站内现成的
        let pushedText = seedPreexisting ? "推送已有种子" : "已推送"
        if state.isPushed(key: pushKey) {
            report.pushes.append((siteID, true, "已推送过，跳过"))
            // 此前失败时可能留下过待补推送记录：已经推进过了就划掉
            state.clearPushPending(site: siteID, key: stateKey)
            opts.onSitePush?(SiteStatus(siteID: siteID, text: pushedText, phase: .done,
                                        detail: "此前已推送过", url: detailURL))
            return
        }
        guard let ts = config.site(siteID) else {
            report.pushes.append((siteID, false, "未配置的站点 id"))
            return
        }
        // 刚发完就推送时，站方页面可能还没把下载入口放出来（实测 hdtime：发种成功 2 秒后去取，
        // 详情页还没有 download.php，隔一会儿再取就有了）；站点自己的提示（审核中、
        // 下载过于频繁）也是这类暂时情况。这类失败等一段再试，别整批报「推送失败」
        let delays = seedPreexisting ? preexistingPushRetryWaits : pushRetryWaits
        var attempt = 0
        while true {
            do {
                let tAdapter = adapterFactory(ts, client, debugDir)
                let tInfo = try tAdapter.fetchDetail(detailURL: detailURL)
                let (tData, tName) = try tAdapter.downloadTorrentFile(tInfo)
                let limit = config.effectiveUpLimit(siteID: siteID)
                let result = try downloader.addTorrent(
                    data: tData, filename: tName,
                    savePath: config.reseedDownloader.savePath,
                    category: config.reseedDownloader.category,
                    skipChecking: config.reseedDownloader.skipChecking,
                    upLimit: limit
                )
                state.markPushed(key: pushKey, id: result.id)
                state.clearPushPending(site: siteID, key: stateKey)
                var msg = "upLimit=\(limit == 0 ? "unlimited" : "\(limit) B/s")"
                if !result.note.isEmpty { msg += " [\(result.note)]" }
                report.pushes.append((siteID, true, msg))
                state.note("push[\(siteID)] OK \(tInfo.name) upLimit=\(limit)\(result.note.isEmpty ? "" : " [\(result.note)]")")
                // 下载器给的附加说明必须显示出来：种子 hash 与源站相同时 qB 只回"已存在"，
                // 补没补上本站 tracker 全在这句话里，只写"已推送"会把没生效的推送看成成功
                opts.onSitePush?(SiteStatus(siteID: siteID, text: pushedText, phase: .done,
                                            detail: result.note.isEmpty ? tInfo.name
                                                                        : "\(tInfo.name)\n\(result.note)",
                                            url: detailURL))
                return
            } catch {
                let text = error.localizedDescription
                if attempt < delays.count, Self.transientPushIssue(text) {
                    state.note("push[\(siteID)] 站内还没就绪（\(text)），\(Int(delays[attempt])) 秒后重试")
                    Thread.sleep(forTimeInterval: delays[attempt])
                    attempt += 1
                    continue
                }
                let shown = Self.transientPushIssue(text)
                    ? "\(text)——站内可能仍在审核，稍后重跑本条即可补推送" : text
                report.pushes.append((siteID, false, shown))
                state.note("push[\(siteID)] FAIL \(detailURL): \(text)")
                // 没推进下载器要留痕并说出来：这一站在界面上常被看成「已存在 / 已转种」，
                // 不记不报就成了「软件说转好了，下载器里却没有」
                state.markPushPending(site: siteID, key: stateKey, why: text, url: detailURL)
                let w = "推送没成功：\(text)" + (Self.transientPushIssue(text)
                    ? "（站内可能仍在审核，重跑本条会自动再推）" : "（重跑本条可重试）")
                report.warnings.append((siteID, w))
                opts.onSiteWarning?(siteID, w)
                opts.onSitePush?(SiteStatus(siteID: siteID, text: "推送失败", phase: .failed,
                                              detail: shown, url: detailURL))
                return
            }
        }
    }

    /// 重试间隔：只在「本次刚发种、站内暂时取不到 .torrent」时用（合计多等 75 秒封顶）
    var pushRetryWaits: [TimeInterval] = [15, 60]

    /// 站内已有种子（本次没新发种）的推送重试间隔。这类推送以前一次不成就算了，
    /// 而站方「下载过于频繁」「种子还在审核」都是几十秒就过去的暂时情况：
    /// 一放弃就等于这条永远没进下载器（要等用户手动重跑），所以这里保留一次短重试。
    var preexistingPushRetryWaits: [TimeInterval] = [20]

    /// 值不值得再试一次：站方还没把下载入口放出来、种子还在审核、下载太频繁这类暂时情况
    static func transientPushIssue(_ text: String) -> Bool {
        if ["会话失效", "cookie", "无权", "不存在", "未通过", "驳回"].contains(where: { text.contains($0) }) {
            return false
        }
        if text.contains("未找到 .torrent 下载链接") { return true }
        return ["审核", "尚未", "频繁", "稍后", "请等待"].contains { text.contains($0) }
    }

    /// 「已存在」卡片要写清站内那条是哪一种子：站点提示里已带标题就不再重复一遍
    private func existingDetail(_ message: String, adapter: any SiteAdapter, url: String) -> String {
        var lines = [message]
        if let t = adapter.duplicateHitTitle, !t.isEmpty, !message.contains(t) {
            lines.append("站内已有：\(t)")
        }
        lines.append("已有种子：\(url)")
        return lines.joined(separator: "\n")
    }

    /// 站点适配器工厂（默认走内置注册表；单测注入假适配器以核对逐站执行顺序）
    var adapterFactory: (SiteConfig, HTTPClient, String) -> any SiteAdapter = { site, client, debugDir in
        SiteRegistry.adapter(for: site, client: client, debugDir: debugDir)
    }

    /// 限时执行一段同步工作：站点或图床卡住时不能把整轮转种拖到天荒地老
    /// （实测肉丝下载源站截图能卡几分钟）。超时后放弃等待并按失败报，
    /// 后台那次请求自己跑完，站点那边可能仍然发种成功。
    private func bounded<T>(_ seconds: TimeInterval, _ what: String,
                            _ work: @escaping () throws -> T) throws -> T {
        if seconds <= 0 { return try work() }
        let box = BoundedResult<T>()
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            box.set(Result { try work() })
            sem.signal()
        }
        guard sem.wait(timeout: .now() + seconds) == .success, let result = box.get() else {
            throw BoxSendError.badInput("\(what)超时（超过 \(Int(seconds)) 秒未返回）")
        }
        return try result.get()
    }

    /// 跨线程放结果的小盒子（超时后主流程可能先读，也可能后台先写）
    private final class BoundedResult<T> {
        private var stored: Result<T, Error>?
        private let lock = NSLock()
        func set(_ value: Result<T, Error>) {
            lock.lock(); defer { lock.unlock() }
            stored = value
        }
        func get() -> Result<T, Error>? {
            lock.lock(); defer { lock.unlock() }
            return stored
        }
    }

    /// 逐站实时状态（运行页卡片两行提示用）：短文案 + 阶段 + 详情。
    /// 文案固定为几种（转种中… / 转种成功 / 种子已存在，跳过 / 转种失败），
    /// 完整原因放 detail，交给悬浮提示与卡片下方说明行，卡片上不会被截断。
    public struct SiteStatus: Equatable {
        public enum Phase: Equatable {
            case working       // 进行中
            case done          // 本次真的发了新种 / 推送成功
            case exists        // 站内已有该种子（别人先发），跳过上传，只推送站内种子
            case failed        // 网络、站点校验等失败
        }
        public var siteID: String
        public var text: String
        public var phase: Phase
        public var detail: String
        /// 站内那条种子的详情页（已推送到下载器 / 站内已有时才有）：界面据此给一个跳转按钮
        public var url: String

        public init(siteID: String, text: String, phase: Phase, detail: String = "",
                    url: String = "") {
            self.siteID = siteID
            self.text = text
            self.phase = phase
            self.detail = detail
            self.url = url
        }
    }
    public struct Options {
        public var skipReseed = false
        public var skipPush = false
        public var targets: [String]?    // nil = 用 config.targetSites
        /// 「批量转种」页的源站引用（可选）：非空时加在各目标站简介最上面并用引用包裹
        public var sourceQuote: String = ""
        /// 逐站转种结果事件（GUI 卡片状态用）
        public var onSiteEvent: ((SiteStatus) -> Void)?
        /// 目标站自己的 .torrent 推送事件（转种成功后逐站推送）
        public var onSitePush: ((SiteStatus) -> Void)?
        /// 源站种子推送到下载器的事件
        public var onSourcePush: ((SiteStatus) -> Void)?
        /// 单个目标站一次转种（查重 + 上传）的时长上限；站点或图床卡住时不拖垮整轮
        public var siteTimeout: TimeInterval = 300
        /// 转种成功但需要人工注意的提示（siteID / 提示文案），例如附加信息留空
        public var onSiteWarning: ((String, String) -> Void)?

        public init(skipReseed: Bool = false, skipPush: Bool = false, targets: [String]? = nil,
                    siteTimeout: TimeInterval = 300,
                    onSiteEvent: ((SiteStatus) -> Void)? = nil,
                    onSitePush: ((SiteStatus) -> Void)? = nil,
                    onSourcePush: ((SiteStatus) -> Void)? = nil,
                    onSiteWarning: ((String, String) -> Void)? = nil) {
            self.skipReseed = skipReseed
            self.skipPush = skipPush
            self.targets = targets
            self.siteTimeout = siteTimeout
            self.onSiteEvent = onSiteEvent
            self.onSitePush = onSitePush
            self.onSourcePush = onSourcePush
            self.onSiteWarning = onSiteWarning
        }
    }

    public struct Report: CustomStringConvertible {
        public var release: ReleaseInfo
        public var torrentBytes: Int
        public var torrentData: Data
        public var outcomes: [(site: String, ok: Bool, message: String)]
        public var pushed: Bool
        public var pushID: String?
        public var upLimit: Int64
        public var pushes: [(site: String, ok: Bool, message: String)]
        public var sizeSkipped: Bool
        public var sizeGuardWarning: String?
        /// 转种成功但需要人工注意的提示（如附加信息留空）
        public var warnings: [(site: String, message: String)] = []

        public var description: String {
            var lines: [String] = ["[\(release.summary)] torrent \(torrentBytes) bytes"]
            if sizeSkipped {
                lines.append("  size: SKIP \(sizeGuardWarning ?? "")")
                return lines.joined(separator: "\n")
            }
            if let w = sizeGuardWarning {
                lines.append("  size: WARN \(w)")
            }
            for o in outcomes {
                lines.append("  reseed \(o.site): \(o.ok ? "OK" : "FAIL") \(o.message)")
            }
            for w in warnings {
                lines.append("  reseed \(w.site): 提示 \(w.message)")
            }
            lines.append("  push: \(pushed ? "OK (\(pushID ?? "")) upLimit=\(upLimit == 0 ? "unlimited" : "\(upLimit) B/s")" : "skipped")")
            for p in pushes {
                lines.append("  push[\(p.site)]: \(p.ok ? "OK" : "FAIL") \(p.message)")
            }
            if outcomes.contains(where: { !$0.ok }) {
                lines.append("  提示: 重跑同一条链接可重试失败站点（已成功的站点自动跳过）")
            }
            return lines.joined(separator: "\n")
        }
    }

    public func run(detailURL: String, sourceSiteID: String?, opts: Options) throws -> Report {
        // 多进程（App/CLI）共用 state.json：运行前重新加载磁盘快照，避免旧内存状态覆盖另一进程的转种记录
        state.reload()
        // 1. 定位源站
        let site: SiteConfig
        if let id = sourceSiteID, let s = config.site(id) {
            site = s
        } else {
            guard let s = config.site(forURL: detailURL) else {
                throw BoxSendError.badInput("未找到源站配置: \(detailURL)（--site 指定，或先在「站点分组」添加该站）")
            }
            site = s
        }
        let debugDir = (config.dataDir as NSString).expandingTildeInPath
        let adapter = adapterFactory(site, client, debugDir)
        // TMDB 反查（设置里配置了才建）：目标站上传页有 TMDB 输入框、又没从源站带出链接时才发请求
        let tmdb = TMDBResolver.make(client: client, config: config.tmdb)

        // 2. 解析详情
        var release = try adapter.fetchDetail(detailURL: detailURL)
        // 源站详情没直接给出条目号时，从简介正文里找 Bangumi 链接（馒头动画发种要用）
        if release.bangumi.isEmpty, let id = Bangumi.subjectID(inHTML: release.descr) {
            release.bangumi = Bangumi.link(subjectID: id)
        }
        // 「批量转种」页勾选的源站引用：由各适配器按目标站简介格式包裹后置顶
        release.extraQuote = opts.sourceQuote.trimmingCharacters(in: .whitespacesAndNewlines)
        var report = Report(release: release, torrentBytes: 0, torrentData: Data(), outcomes: [], pushed: false, pushID: nil, upLimit: 0, pushes: [], sizeSkipped: false, sizeGuardWarning: nil, warnings: [])

        // 3. 下载 .torrent，用 bencode 校正大小；发布名保持源站详情页主标题
        //（.torrent 的 info.name 常带站方前缀/点分文件名，不宜作为目标站主标题）
        let (torrentData, filename) = try adapter.downloadTorrentFile(release)
        // 上传给目标站的文件名单独洗一遍：NexusPHP 家族那条校验只认 ASCII 字母数字加少量标点，
        // 而站方常把中文片名写进 .torrent 文件名（实测 LuckPT「[LuckPT].南家三姐妹 再来一碗.…」），
        // 照原样传上去就是「无效的文件名」，一站都传不上去
        let uploadName = Self.uploadFilename(filename, title: release.name)
        if uploadName != filename {
            state.note("torrent 文件名改为上传用：\(filename) → \(uploadName)")
        }
        report.torrentBytes = torrentData.count
        report.torrentData = torrentData
        release.size = Bencode.totalLength(torrentData) ?? release.size
        report.release = release
        state.note("release: \(release.summary) torrent \(filename)")
        // 源站信息完整性检查：简介/豆瓣/IMDb 都没取到时必须提醒，
        // 否则用户只会看到目标站简介里孤零零一段转载引用，不知道是源站没抓全
        if let w = release.sourceCompletenessWarning {
            state.note("release WARN \(site.id): \(w)")
            report.warnings.append((site.id, w))
            opts.onSiteWarning?(site.id, w)
        }

        // 3.5 大小检测：种子大小 vs VPS 剩余空间（含安全边际）
        if case .over(let msg) = SizeGuard.evaluate(sizeBytes: release.size ?? 0,
                                                    freeGB: config.reseedDownloader.vpsFreeGB,
                                                    marginGB: config.reseedDownloader.sizeGuardMarginGB) {
            if config.reseedDownloader.sizeGuardMode == .skip {
                report.sizeSkipped = true
                report.sizeGuardWarning = msg
                state.note("sizeGuard SKIP \(release.summary): \(msg)")
                return report
            }
            report.sizeGuardWarning = msg
            state.note("sizeGuard WARN \(release.summary): \(msg)")
        }

        // 3.6 源站种子先推下载器：这样源站种子尽早开始做种，
        //     目标站则是转完一个立刻推那一站的种子（见第 4 步），不再等整组跑完
        let upLimit = config.effectiveUpLimit(siteID: release.siteID)
        report.upLimit = upLimit
        if !opts.skipPush {
            pushSourceTorrent(torrentData: torrentData, filename: filename, upLimit: upLimit,
                              release: release, opts: opts, report: &report)
        }

        // 4. 逐目标站转种：每站转完当场把该站自己的 .torrent 推给下载器，再进下一站
        let targets = opts.targets ?? config.targetSites
        if !opts.skipReseed {
            if release.isForbidReseed {
                state.note("forbid-reseed marker hit, skip reseed: \(release.summary)")
            } else {
                for tid in targets {
                    guard let ts = config.site(tid) else {
                        report.outcomes.append((tid, false, "未配置的站点 id"))
                        opts.onSiteEvent?(SiteStatus(siteID: tid, text: "转种失败", phase: .failed,
                                                     detail: "未配置的站点 id"))
                        continue
                    }
                    guard ts.enabled else {
                        report.outcomes.append((tid, false, "已禁用"))
                        continue
                    }
                    opts.onSiteEvent?(SiteStatus(siteID: tid, text: "转种中…", phase: .working))
                    let tAdapter = adapterFactory(ts, client, debugDir)
                    if state.isUploaded(site: tid, key: release.dedupKey) {
                        // 本地那条记录只说「此前发过」，没说站内那条是谁发的。重跑时回站内看一眼：
                        // 别人先发的要显示「站内已有该种子」并把那条推给下载器，别一律报「转种成功」
                        let wasExisting = state.isExisting(site: tid, key: release.dedupKey)
                        var found = state.targetURL(site: tid, key: release.dedupKey)
                            .map { absoluteTargetURL(tid, $0) }
                        if let stored = found, !Self.linkBelongsToSite(stored, siteURL: ts.url) {
                            let stale = state.targetURL(site: tid, key: release.dedupKey) ?? stored
                            state.note("reseed \(tid): 存过的种子链接 \(stale) 不是本站的，丢掉重找")
                            found = nil
                        }
                        if found == nil {
                            // 那次没找回站内链接（或压根没发成）：按名回站内查，先严格再放宽
                            // 站点判「已存在」按 info hash，找回链接也按 hash 认一次（见 setDuplicateHashHint）
                            tAdapter.setDuplicateHashHint(Bencode.infoHash(torrentData))
                            found = ((try? bounded(min(60, opts.siteTimeout / 3), "站内查重") {
                                        try tAdapter.searchExists(release)
                                      }) ?? nil)
                                ?? (try? bounded(min(60, opts.siteTimeout / 3), "站内回查") {
                                        try tAdapter.searchExists(release, relaxed: true)
                                      }) ?? nil
                            if let u = found {
                                let uAbs = absoluteTargetURL(tid, u)
                                state.markTargetURL(site: tid, key: release.dedupKey, url: uAbs)
                                found = uAbs
                                state.note("reseed RECOVER \(tid): 补查到站内已有种子 \(uAbs)")
                            }
                        }
                        // 站内这条归谁：认不出（框架不提供/页面读不出）时沿用此前的判定
                        var duplicate = wasExisting
                        if let u = found {
                            switch tAdapter.torrentOwnership(
                                    detailURL: u,
                                    uploadedAt: state.uploadedAt(site: tid, key: release.dedupKey)) {
                            case .ours:
                                duplicate = false
                                state.unmarkExisting(site: tid, key: release.dedupKey)
                            case .theirs: duplicate = true
                            case .unknown: break
                            }
                        }
                        if let u = found, duplicate {
                            state.markExisting(site: tid, key: release.dedupKey)
                            let title = tAdapter.duplicateHitTitle
                            report.outcomes.append((tid, true, "站内已有该种子：\(u)"))
                            opts.onSiteEvent?(SiteStatus(siteID: tid, text: "站内已有该种子", phase: .exists,
                                                         detail: [wasExisting ? "此前已确认站内有这条种子"
                                                                              : "站内这条不是我发的（别人先发）",
                                                                  title, u].compactMap { $0 }
                                                            .filter { !$0.isEmpty }.joined(separator: "\n"),
                                                         url: u))
                            pushTargetSite(siteID: tid, detailURL: u, seedPreexisting: true,
                                           stateKey: release.dedupKey, debugDir: debugDir,
                                           opts: opts, report: &report)
                        } else if let u = found {
                            report.outcomes.append((tid, true, "转种成功（此前已转种）"))
                            opts.onSiteEvent?(SiteStatus(siteID: tid, text: "转种成功", phase: .done,
                                                         detail: "此前已转种过，本次跳过上传\n\(u)", url: u))
                            pushTargetSite(siteID: tid, detailURL: u, seedPreexisting: false,
                                           stateKey: release.dedupKey, debugDir: debugDir,
                                           opts: opts, report: &report)
                        } else if duplicate {
                            // 两次都没找回链接：别只写一行结果就过去，那是「软件说转好了、
                            // 下载器里没有」的主要来源。记进待补推送，重跑本条会自动再找
                            let w = "站内已有该种子，但两次都没定位到它的详情页：本次未推送下载器"
                                + "（重跑本条会自动再找，也可到站内手动推送）"
                            state.markPushPending(site: tid, key: release.dedupKey, why: w)
                            report.warnings.append((tid, w))
                            opts.onSiteWarning?(tid, w)
                            report.outcomes.append((tid, true, "站内已有该种子（没能定位站内链接，未推送）"))
                            opts.onSiteEvent?(SiteStatus(siteID: tid, text: "站内已有该种子", phase: .exists,
                                                         detail: "站内已有这条种子，但两次都没定位到它的详情页，本次未推送"))
                        } else {
                            let w = "此前记过转种成功，但站内链接一直没找回来：本次没能推送下载器"
                                + "（重跑本条会自动再找）"
                            state.markPushPending(site: tid, key: release.dedupKey, why: w)
                            report.warnings.append((tid, w))
                            opts.onSiteWarning?(tid, w)
                            report.outcomes.append((tid, true, "转种成功（此前已转种）"))
                            opts.onSiteEvent?(SiteStatus(siteID: tid, text: "转种成功", phase: .done,
                                                         detail: "此前已转种过，本次跳过上传\n\(w)"))
                        }
                        continue
                    }
                    do {
                        // 注入 TMDB 反查：适配器只在上传页真有 TMDB 输入框、且源站没带链接时才调用
                        tAdapter.setTMDBLookup { info in
                            guard let r = tmdb else { return nil }
                            let link = r.resolve(imdb: info.imdb, douban: info.douban,
                                                 name: info.name, altName: info.subtitle)
                            if link == nil, let why = r.lastError {
                                self.state.note("tmdb[\(tid)] 反查失败：\(why)")
                            } else if let link, let warn = r.lastWarning {
                                self.state.note("tmdb[\(tid)] 反查填写 \(link)：\(warn)")
                            }
                            return link
                        }
                        // 上传前先站内查重：显式配了 searchURL 的站，或 NexusPHP 这类有通用检索端点的站。
                        // 命中即跳过上传并把站内已有种子推给下载器；查重出错不阻断转种，查不到就照常上传
                        let canPrecheck = !(ts.overrides?.searchURL ?? "").isEmpty || tAdapter.canPrecheckDuplicate
                        let precheck = canPrecheck
                            ? (try? bounded(min(60, opts.siteTimeout / 3), "站内查重") {
                                try tAdapter.searchExists(release)
                            }) ?? nil
                            : nil
                        if let exists = precheck {
                            let uAbs = absoluteTargetURL(tid, exists)
                            let title = tAdapter.duplicateHitTitle
                            report.outcomes.append((tid, true, "种子已存在，跳过：\(uAbs)"))
                            state.markUploaded(site: tid, key: release.dedupKey)
                            state.markExisting(site: tid, key: release.dedupKey)
                            state.markTargetURL(site: tid, key: release.dedupKey, url: uAbs)
                            state.note("reseed EXIST \(tid): 站内已有该种子，跳过上传，已有种子 \(uAbs)")
                            opts.onSiteEvent?(SiteStatus(siteID: tid, text: "种子已存在，跳过", phase: .exists,
                                                         detail: [title, uAbs].compactMap { $0 }
                                                            .filter { !$0.isEmpty }.joined(separator: "\n"),
                                                         url: uAbs))
                            pushTargetSite(siteID: tid, detailURL: uAbs, seedPreexisting: true,
                                           stateKey: release.dedupKey, debugDir: debugDir,
                                           opts: opts, report: &report)
                            continue
                        }
                        let outcome = try bounded(opts.siteTimeout, "单站转种") {
                            try tAdapter.upload(release, torrentData: torrentData, filename: uploadName)
                        }
                        if outcome.success {
                            state.markUploaded(site: tid, key: release.dedupKey)
                            if outcome.alreadyExists {
                                // 站点提示该种子已存在（同 hash / 同名种子已由别人发布）：不算本次转种成功
                                var existing = outcome.detailURL
                                if existing == nil {
                                    // 站点判「已存在」按 info hash：找回链接时也让它按 hash 认一次，
                                    // 站内那条的标题常与发布名写法不同（按名核对会判成另一版本）
                                    tAdapter.setDuplicateHashHint(Bencode.infoHash(torrentData))
                                    existing = try? tAdapter.searchExists(release, relaxed: true)
                                }
                                if let u = existing {
                                    let uAbs = absoluteTargetURL(tid, u)
                                    state.markExisting(site: tid, key: release.dedupKey)
                                    state.markTargetURL(site: tid, key: release.dedupKey, url: uAbs)
                                    state.note("reseed EXIST \(tid): 已存在（跳过上传），已有种子 \(u)")
                                    report.outcomes.append((tid, true, "种子已存在，跳过：\(uAbs)"))
                                    opts.onSiteEvent?(SiteStatus(siteID: tid, text: "种子已存在，跳过", phase: .exists,
                                                                 detail: existingDetail(outcome.message, adapter: tAdapter, url: uAbs),
                                                                 url: uAbs))
                                    pushTargetSite(siteID: tid, detailURL: uAbs, seedPreexisting: true,
                                                   stateKey: release.dedupKey, debugDir: debugDir,
                                                   opts: opts, report: &report)
                                } else {
                                    // 站内确认有这条（同 hash），但按名和按 hash 都没找回详情页：
                                    // 不能就这么过去——那会被看成已经在做种。记进待补推送并明确提醒。
                                    state.markExisting(site: tid, key: release.dedupKey)
                                    let w = "站内已有该种子（站点按种子 hash 判的），但没定位到它的详情页：本次未推送下载器"
                                        + "（那条可能还在审核或已下架；重跑本条会自动再找，也可到站内手动推送）"
                                    state.markPushPending(site: tid, key: release.dedupKey, why: w)
                                    state.note("reseed EXIST \(tid): 已存在（跳过上传），未找到已有种子链接，跳过目标站推送")
                                    report.outcomes.append((tid, true, "种子已存在，跳过（站内没检索到该种子链接）"))
                                    report.warnings.append((tid, w))
                                    opts.onSiteWarning?(tid, w)
                                    opts.onSiteEvent?(SiteStatus(siteID: tid, text: "种子已存在，跳过", phase: .exists,
                                                                 detail: "\(outcome.message)\n\(w)"))
                                }
                            } else {
                                state.note("reseed OK \(tid) <- \(release.summary)")
                                report.outcomes.append((tid, true, "转种成功"))
                                // 站点回了新种子链接就把链接一起报出去：卡片上那个「种子页」按钮靠它
                                opts.onSiteEvent?(SiteStatus(
                                    siteID: tid, text: "转种成功", phase: .done,
                                    url: outcome.detailURL.map { absoluteTargetURL(tid, $0) } ?? ""))
                                // cmct / 劳改所：附加信息 = 手填源站引用 + 源简介自带引用块，
                                // 两处都没有就提醒（不算失败）
                                if SiteRegistry.reseedSourceText(for: release).isEmpty,
                                   SiteRegistry.needsSourceQuoteField(ts) {
                                    let w = "未填「源站引用」且源简介无引用块：该站附加信息/其它信息（转种来源）留空"
                                    state.note("reseed WARN \(tid): \(w)")
                                    report.warnings.append((tid, w))
                                    opts.onSiteWarning?(tid, w)
                                }
                                if let u = outcome.detailURL {
                                    let uAbs = absoluteTargetURL(tid, u)
                                    state.markTargetURL(site: tid, key: release.dedupKey, url: uAbs)
                                    pushTargetSite(siteID: tid, detailURL: uAbs, seedPreexisting: false,
                                                   stateKey: release.dedupKey, debugDir: debugDir,
                                                   opts: opts, report: &report)
                                } else {
                                    // 站点回「发布成功」却没给新种子链接（实测海胆）：回站内检索一次把链接
                                    // 找回来照常推送；实在找不到要明确提醒，静默跳过会被看成已经在做种
                                    tAdapter.setDuplicateHashHint(Bencode.infoHash(torrentData))
                                    let recovered: String? = canPrecheck
                                        ? (try? bounded(min(60, opts.siteTimeout / 3), "站内回查") {
                                            try tAdapter.searchExists(release, relaxed: true)
                                        }) ?? nil
                                        : nil
                                    if let u = recovered {
                                        let uAbs = absoluteTargetURL(tid, u)
                                        state.markTargetURL(site: tid, key: release.dedupKey, url: uAbs)
                                        state.note("reseed \(tid): 站点未回新种子链接，站内回查命中 \(uAbs)")
                                        report.outcomes.append((tid, true, "转种成功（站内回查补到种子链接）"))
                                        opts.onSiteEvent?(SiteStatus(siteID: tid, text: "转种成功", phase: .done,
                                                                     detail: "站点没回新种子链接，站内回查补到：\(uAbs)",
                                                                     url: uAbs))
                                        pushTargetSite(siteID: tid, detailURL: uAbs, seedPreexisting: false,
                                                       stateKey: release.dedupKey, debugDir: debugDir,
                                                       opts: opts, report: &report)
                                    } else {
                                        let w = "发布成功，但站点没回新种子链接、站内回查也没找到：本次未推送下载器，请到站内手动推送"
                                        state.note("reseed \(tid): \(w)")
                                        state.markPushPending(site: tid, key: release.dedupKey, why: w)
                                        report.warnings.append((tid, w))
                                        opts.onSiteWarning?(tid, w)
                                    }
                                }
                            }
                        } else {
                            state.note("reseed FAIL \(tid) <- \(release.summary): \(outcome.message)")
                            var msg = outcome.message
                            // 杜比的「你必须填写TMDB链接」：顺带指个路，免得用户不知道去哪配
                            if msg.localizedCaseInsensitiveContains("tmdb"), tmdb == nil {
                                msg += "（未配置 TMDB 反查：设置 → TMDB 链接 → API 网关/API Key）"
                            }
                            report.outcomes.append((tid, false, msg))
                            opts.onSiteEvent?(SiteStatus(siteID: tid, text: "转种失败", phase: .failed,
                                                         detail: msg))
                        }
                    } catch {
                        report.outcomes.append((tid, false, error.localizedDescription))
                        opts.onSiteEvent?(SiteStatus(siteID: tid, text: "转种失败", phase: .failed,
                                                     detail: error.localizedDescription))
                    }
                }
            }
        } else {
            // skipReseed：把此前记录过的目标站种子逐站推一遍
            for tid in targets {
                if let tu = state.targetURL(site: tid, key: release.dedupKey) {
                    // 存过的外站链接（早期版本从「已存在」页里抓错过）别再去推一遍
                    guard Self.linkBelongsToSite(absoluteTargetURL(tid, tu),
                                                 siteURL: config.site(tid)?.url) else {
                        state.note("push[\(tid)]: 存过的种子链接 \(tu) 不是本站的，跳过")
                        continue
                    }
                    pushTargetSite(siteID: tid, detailURL: absoluteTargetURL(tid, tu),
                                   seedPreexisting: true, stateKey: release.dedupKey,
                                   debugDir: debugDir, opts: opts, report: &report)
                }
            }
        }

        let failedSites = report.outcomes.filter { !$0.ok }.map { $0.site }
        if !failedSites.isEmpty {
            state.note("push：\(failedSites.count) 个目标站转种失败（\(failedSites.joined(separator: "、"))），"
                + "不影响已成功的站点推送")
        }
        return report
    }
}

extension String {
    func host() -> String? {
        guard let u = URL(string: self) else { return nil }
        return u.host
    }
}
