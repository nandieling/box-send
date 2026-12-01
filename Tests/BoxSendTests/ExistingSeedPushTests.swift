import XCTest
@testable import BoxSendKit

/// 「种子已存在，跳过」之后那条种子必须真的进下载器。
/// 实测（LuckPT 52956 机动战士高达00 剧场版 转 hdhome / audiences / hdsky / cola）：
/// 站点回「该种子已存在」却没给站内链接，按名回站内又查不到（站内那条标题写法不同、
/// 或那条还在审核），代码就一行「跳过目标站推送」 quietly 过去，界面还是一片绿。
final class ExistingSeedPushTests: XCTestCase {
    private static let target = "https://hdhome.org/details.php?id=301090"
    private static let site = SiteConfig(id: "hdhome", name: "HDHome", url: "https://hdhome.org/",
                                         framework: .nexusPHP, enabled: true)
    /// 本次上传的发布名（站内那条把音频写成 LPCM 2.0，按名核对会被判成另一版本）
    static let releaseName = "Mobile Suit Gundam 00 Film -A wakening of the Trailblazer- 2010 "
        + "2160p UHD BluRay HEVC HDR10 DTS-HD MA 5.1-LuckDIY"

    /// 最小可用的 bencode 种子：只要求能被 Bencode 解析出 info hash
    static func torrent(name: String = releaseName) -> Data {
        func str(_ s: String) -> String { "\(s.utf8.count):\(s)" }
        var s = "d"
        s += "8:" + "announce" + str("https://hdhome.org/announce.php?passkey=abc")
        s += "4:info" + "d"
        s += "4:name" + str(name)
        s += "12:piece length" + "i512e"
        s += "6:pieces" + "20:" + String(repeating: "a", count: 20)
        s += "ee"
        return Data(s.utf8)
    }

    // MARK: - 假适配器 / 假下载器

    private final class FakeDownloader: Downloader {
        var items: [String] = []
        func addTorrent(data: Data, filename: String, savePath: String?, category: String?,
                        skipChecking: Bool, upLimit: Int64) throws -> AddTorrentResult {
            items.append(filename)
            return AddTorrentResult(id: "hash")
        }
        func testConnection() throws -> String { "fake" }
    }

    private final class StubAdapter: SiteAdapter {
        let site: SiteConfig
        let client: HTTPClient
        var override: SiteOverride? { nil }
        var canPrecheckDuplicate: Bool { false }

        /// 站点回「已存在」时给不给站内链接
        var duplicateDetailURL: String?
        /// 每次 relaxed 回查按顺序返回（用尽即 nil）
        var relaxedQueue: [String?] = []
        private(set) var relaxedCalls = 0
        /// 站内详情页取不到几次（模拟种子仍在审核）
        var pushFailures = 0
        var pushFailText = "未找到 .torrent 下载链接"
        private(set) var detailCalls = 0
        private(set) var hashHints: [String?] = []

        init(site: SiteConfig, client: HTTPClient) {
            self.site = site; self.client = client
        }
        func fetchTorrentList() throws -> [ReleaseInfo] { [] }
        func fetchDetail(detailURL: String) throws -> ReleaseInfo {
            if detailURL == ExistingSeedPushTests.target {
                detailCalls += 1
                if detailCalls <= pushFailures {
                    throw BoxSendError.badInput("\(pushFailText): \(detailURL)")
                }
            }
            return ReleaseInfo(siteID: site.id, detailURL: detailURL,
                               name: ExistingSeedPushTests.releaseName,
                               torrentName: "\(site.id).torrent",
                               torrentURL: detailURL)
        }
        func downloadTorrentFile(_ info: ReleaseInfo) throws -> (data: Data, filename: String) {
            (ExistingSeedPushTests.torrent(), "\(info.siteID).torrent")
        }
        func searchExists(_ info: ReleaseInfo) throws -> String? { nil }
        func searchExists(_ info: ReleaseInfo, relaxed: Bool) throws -> String? {
            guard relaxed else { return nil }
            defer { relaxedCalls += 1 }
            return relaxedCalls < relaxedQueue.count ? relaxedQueue[relaxedCalls] : nil
        }
        func setDuplicateHashHint(_ hash: String?) { hashHints.append(hash) }
        func torrentOwnership(detailURL: String, uploadedAt: Date?) -> TorrentOwnership { .unknown }
        func upload(_ info: ReleaseInfo, torrentData: Data, filename: String) throws -> UploadOutcome {
            UploadOutcome(success: true, message: "站点回「种子已存在」，本次未新发种",
                          detailURL: duplicateDetailURL, alreadyExists: true)
        }
    }

    private func makePipeline(dir: String, adapter: StubAdapter,
                              downloader: FakeDownloader) -> ReseedPipeline {
        var cfg = AppConfig.template()
        cfg.dataDir = dir
        cfg.sourceSites = [SiteConfig(id: "luckpt", name: "LuckPT", url: "https://pt.luckpt.de/",
                                      framework: .nexusPHP, enabled: true), Self.site]
        cfg.targetSites = ["hdhome"]
        let pipe = ReseedPipeline(config: cfg, cookies: CookieStore(),
                                  state: StateStore(dataDir: dir), downloader: downloader)
        pipe.pushRetryWaits = [0, 0]
        pipe.preexistingPushRetryWaits = [0]
        pipe.adapterFactory = { site, client, _ in
            site.id == "hdhome" ? adapter : StubAdapter(site: site, client: client)
        }
        return pipe
    }

    private func run(_ pipe: ReseedPipeline) throws -> ReseedPipeline.Report {
        try pipe.run(detailURL: "https://pt.luckpt.de/details.php?id=52956",
                     sourceSiteID: "luckpt", opts: ReseedPipeline.Options())
    }

    // MARK: - 1 站内链接没找回：不能悄悄当成已完成

    func testExistingWithoutLinkIsRecordedAndReported() throws {
        let dir = "/tmp/boxsend-exist-\(UUID().uuidString)"
        let adapter = StubAdapter(site: Self.site, client: HTTPClient(cookies: CookieStore(),
                                                                      userAgent: "t"))
        let dl = FakeDownloader()
        let report = try run(makePipeline(dir: dir, adapter: adapter, downloader: dl))

        // 目标站的 .torrent 一次都没推（源站种子那次不算）
        XCTAssertEqual(dl.items.filter { $0.hasPrefix("hdhome") }.count, 0)
        // 但要留下「还欠推送」的记录，重跑时才知道这一站没落地
        let st = StateStore(dataDir: dir)
        XCTAssertNotNil(st.pushPendingRec(site: "hdhome", key: "luckpt#https://pt.luckpt.de/details.php?id=52956"),
                        "要记进待补推送")
        XCTAssertTrue(report.warnings.contains { $0.site == "hdhome" },
                      "界面上要提示这一站没推送，实际：\(report.warnings)")
    }

    // MARK: - 2 重跑时找回链接就把推送补上

    func testRerunRecoversLinkAndPushes() throws {
        let dir = "/tmp/boxsend-exist-\(UUID().uuidString)"
        let adapter = StubAdapter(site: Self.site, client: HTTPClient(cookies: CookieStore(),
                                                                      userAgent: "t"))
        adapter.relaxedQueue = [nil, Self.target]      // 第一次查不到，重跑时查到了
        let dl = FakeDownloader()
        let pipe = makePipeline(dir: dir, adapter: adapter, downloader: dl)
        _ = try run(pipe)
        _ = try run(pipe)

        XCTAssertTrue(dl.items.contains("hdhome.torrent"),
                      "重跑找回链接后要把站内那条推给下载器，实际推了 \(dl.items)")
        let st = StateStore(dataDir: dir)
        XCTAssertNil(st.pushPendingRec(site: "hdhome", key: "luckpt#https://pt.luckpt.de/details.php?id=52956"),
                     "推成了就把待补推送记录划掉")
    }

    // MARK: - 3 站内已有种子的推送也要重试（以前一次不成就算了）

    func testPreexistingPushRetriesTransientFailure() throws {
        let dir = "/tmp/boxsend-exist-\(UUID().uuidString)"
        let adapter = StubAdapter(site: Self.site, client: HTTPClient(cookies: CookieStore(),
                                                                      userAgent: "t"))
        adapter.duplicateDetailURL = Self.target
        adapter.pushFailures = 1          // 第一次站内还没就绪
        let dl = FakeDownloader()
        let report = try run(makePipeline(dir: dir, adapter: adapter, downloader: dl))

        XCTAssertEqual(adapter.detailCalls, 2, "站内取详情页要重试一次")
        XCTAssertTrue(dl.items.contains("hdhome.torrent"), "重试成功后要推进下载器，实际 \(dl.items)")
        XCTAssertFalse(report.pushes.contains { !$0.ok && $0.site == "hdhome" })
    }

    func testPreexistingPushFailureLeavesPendingRecord() throws {
        let dir = "/tmp/boxsend-exist-\(UUID().uuidString)"
        let adapter = StubAdapter(site: Self.site, client: HTTPClient(cookies: CookieStore(),
                                                                      userAgent: "t"))
        adapter.duplicateDetailURL = Self.target
        adapter.pushFailures = 99          // 一直取不到（种子一直卡在审核）
        let dl = FakeDownloader()
        let report = try run(makePipeline(dir: dir, adapter: adapter, downloader: dl))

        XCTAssertEqual(adapter.detailCalls, 2, "按重试表试过就该收手")
        XCTAssertFalse(dl.items.contains("hdhome.torrent"))
        let st = StateStore(dataDir: dir)
        XCTAssertNotNil(st.pushPendingRec(site: "hdhome", key: "luckpt#https://pt.luckpt.de/details.php?id=52956"))
        XCTAssertTrue(report.warnings.contains { $0.site == "hdhome" })
    }

    // MARK: - 4 找回链接时按 info hash 认（站点判「已存在」用的就是它）

    func testRecoveryAsksForHashVerification() throws {
        let dir = "/tmp/boxsend-exist-\(UUID().uuidString)"
        let adapter = StubAdapter(site: Self.site, client: HTTPClient(cookies: CookieStore(),
                                                                      userAgent: "t"))
        _ = try run(makePipeline(dir: dir, adapter: adapter, downloader: FakeDownloader()))
        XCTAssertFalse(adapter.hashHints.isEmpty, "回站内找回链接前要先告诉适配器本次种子的 hash")
        XCTAssertNotNil(adapter.hashHints.last, "注入的应当是本次上传种子的 info hash")
    }

    // MARK: - 5 早期存错过的外站链接要丢掉重找（否则每次重跑都卡在同一条废链接上）

    func testStaleOffSiteLinkIsDiscardedAndRepushed() throws {
        let dir = "/tmp/boxsend-exist-\(UUID().uuidString)"
        let key = "luckpt#https://pt.luckpt.de/details.php?id=52956"
        let st = StateStore(dataDir: dir)
        st.markUploaded(site: "hdhome", key: key)
        st.markExisting(site: "hdhome", key: key)
        // 早期版本把「已存在」页里回显的 U2 种子页当成了站内那条存下来
        st.markTargetURL(site: "hdhome", key: key, url: "https://u2.dmhy.org/details.php?id=47727")
        let adapter = StubAdapter(site: Self.site, client: HTTPClient(cookies: CookieStore(),
                                                                      userAgent: "t"))
        adapter.relaxedQueue = [Self.target]
        let dl = FakeDownloader()
        _ = try run(makePipeline(dir: dir, adapter: adapter, downloader: dl))

        XCTAssertTrue(dl.items.contains("hdhome.torrent"),
                      "丢掉外站链接后应找回站内那条并推送，实际 \(dl.items)")
        st.reload()          // 记录是流水线那份 state 写的
        XCTAssertEqual(st.targetURL(site: "hdhome", key: key), Self.target)
    }
}

/// 站内那条的标题写法与发布名不同（音频写成 LPCM 2.0）：按名核对判成另一版本，
/// 但站点是按 info hash 判的「已存在」——按 hash 比上就算找到。
final class DuplicateHashRecoveryTests: XCTestCase {
    private static let ours = "Mobile Suit Gundam 00 Film -A wakening of the Trailblazer- 2010 "
        + "2160p UHD BluRay HEVC HDR10 DTS-HD MA 5.1-LuckDIY"
    /// 站内那条：同一份文件，标题把音频写成了 LPCM 2.0
    private static let onSite = "Mobile Suit Gundam 00 Film -A wakening of the Trailblazer- 2010 "
        + "2160p UHD Blu-ray HDR10 HEVC LPCM 2.0-LuckDIY"

    private func bencodeTorrent(name: String) -> Data {
        func str(_ s: String) -> String { "\(s.utf8.count):\(s)" }
        var s = "d"
        s += "8:" + "announce" + str("https://hdhome.org/announce.php?passkey=abc")
        s += "4:info" + "d"
        s += "4:name" + str(name)
        s += "12:piece length" + "i512e"
        s += "6:pieces" + "20:" + String(repeating: "a", count: 20)
        s += "ee"
        return Data(s.utf8)
    }

    private func adapter(_ client: HTTPClient) -> NexusPHPAdapter {
        let site = SiteConfig(id: "hdhome", name: "HDHome", url: "https://hdhome.org/",
                              framework: .nexusPHP, enabled: true)
        return NexusPHPAdapter(site: SiteRegistry.effectiveSite(site), client: client)
    }

    private func release() -> ReleaseInfo {
        ReleaseInfo(siteID: "luckpt", detailURL: "https://pt.luckpt.de/details.php?id=52956",
                    name: Self.ours, torrentName: "src.torrent",
                    torrentURL: "https://pt.luckpt.de/download.php?id=52956")
    }

    func testRecoversByHashWhenTheOnSiteTitleReadsDifferently() throws {
        let bytes = bencodeTorrent(name: Self.ours)
        let hash = Bencode.infoHash(bytes)!
        var asked: [String] = []
        let client = HTTPClient(cookies: CookieStore(), userAgent: "BoxSendTest")
        client.performOverride = { req in
            let url = req.url!.absoluteString
            asked.append(url)
            if url.contains("torrents.php") {
                let page = "<tr><td><a href=\"details.php?id=301090&hit=1\">\(Self.onSite)</a>"
                    + "<a href=\"download.php?id=301090\"></a></td></tr>"
                return HTTPClient.Response(status: 200, data: Data(page.utf8), headers: [:],
                                           finalURL: url)
            }
            if url.contains("download.php?id=301090") {
                return HTTPClient.Response(status: 200, data: bytes, headers: [:], finalURL: url)
            }
            return HTTPClient.Response(status: 404, data: Data(), headers: [:], finalURL: url)
        }
        let a = adapter(client)
        // 没注入 hash 时仍按名判定：这条标题写法不同，认不出（这正是原来丢链接的原因）
        XCTAssertNil(try a.searchExists(release(), relaxed: true),
                     "按名判不出同一份文件：这条以前就是在这里丢掉的")
        // 注入本次上传的 hash 之后，站点判「已存在」的那条就认得出来了
        a.setDuplicateHashHint(hash)
        XCTAssertEqual(try a.searchExists(release(), relaxed: true),
                       "https://hdhome.org/details.php?id=301090")
        XCTAssertEqual(a.duplicateHitTitle, Self.onSite)
        XCTAssertTrue(asked.contains { $0.contains("download.php?id=301090") },
                      "要比 hash 就得把站内那条的 .torrent 取下来")
    }

    func testHashMismatchStillDoesNotPushTheWrongSeed() throws {
        // 站内那条是另一份文件（hash 不同）：即便标题几乎一样，也不能当成「已存在」的那条
        let otherBytes = bencodeTorrent(name: "Totally Different Release 2010 1080p x264-Other")
        let ourHash = Bencode.infoHash(bencodeTorrent(name: Self.ours))!
        let client = HTTPClient(cookies: CookieStore(), userAgent: "BoxSendTest")
        client.performOverride = { req in
            let url = req.url!.absoluteString
            if url.contains("torrents.php") {
                let page = "<tr><td><a href=\"details.php?id=209213&hit=1\">\(Self.onSite)</a>"
                    + "<a href=\"download.php?id=209213\"></a></td></tr>"
                return HTTPClient.Response(status: 200, data: Data(page.utf8), headers: [:],
                                           finalURL: url)
            }
            if url.contains("download.php?id=209213") {
                return HTTPClient.Response(status: 200, data: otherBytes, headers: [:], finalURL: url)
            }
            return HTTPClient.Response(status: 404, data: Data(), headers: [:], finalURL: url)
        }
        let a = adapter(client)
        a.setDuplicateHashHint(ourHash)
        XCTAssertNil(try a.searchExists(release(), relaxed: true),
                     "hash 对不上就别把别人的种子推给下载器")
    }
}

/// 找回「已存在」那条种子时只认本站链接：站方失败页会把简介原样回显，
/// 简介里常写着源站/其它站的种子详情页（实测高清极光认到 U2 那条，推送直接废掉）。
final class ExistingSeedLinkMustBeOnSiteTests: XCTestCase {
    private let uploadURL = "https://www.haidan.video/takeupload.php"
    private let ours = "Mobile Suit Gundam 00 Film -A wakening of the Trailblazer- 2010 "
        + "2160p UHD BluRay HEVC HDR10 DTS-HD MA 5.1-LuckDIY"
    private let u2Link = "https://u2.dmhy.org/details.php?id=47727&amp;hit=1"

    /// 只有简介回显里的 U2 链接：不能当成站内那条已有的种子
    func testEchoedSourceSiteLinkIsNotMistakenForTheOnSiteDuplicate() {
        let body = """
        <div class="text">上传失败！该种子已存在！</div>
        <div id="kdescr">原盘来自U2：<a href="\(u2Link)">https://u2.dmhy.org/details.php?id=47727&hit=1</a></div>
        """
        let dup = NexusPHPAdapter.duplicateOutcome(body: body, uploadURL: uploadURL,
                                                   detailPattern: NexusPHPAdapter
                                                    .defaultDetailHrefPattern,
                                                   releaseName: ours)
        XCTAssertNil(dup?.detailURL, "站外的 U2 链接不能当站内那条，实际 \(dup?.detailURL ?? "nil")")
    }

    /// 页面同时有站内那条：取站内的
    func testPrefersTheOnSiteLinkWhenBothArePresent() {
        let body = """
        <div class="text">上传失败！该种子已存在！</div>
        <div id="kdescr">原盘来自U2：<a href="\(u2Link)">https://u2.dmhy.org/details.php?id=47727&hit=1</a>
        <a href="details.php?id=8899">\(ours)</a></div>
        """
        let dup = NexusPHPAdapter.duplicateOutcome(body: body, uploadURL: uploadURL,
                                                   detailPattern: NexusPHPAdapter
                                                    .defaultDetailHrefPattern,
                                                   releaseName: ours)
        XCTAssertEqual(dup?.detailURL, "https://www.haidan.video/details.php?id=8899")
    }

    /// 检索结果页里名称对得上的那条若是站外链接，同样不算找到
    func testSearchResultsIgnoreOffSiteAnchors() {
        let html = "<tr><td><a href=\"https://u2.dmhy.org/details.php?id=47727\">\(ours)</a></td></tr>"
        let hit = NexusPHPAdapter.searchNameInResults(
            html: html, releaseName: ours,
            base: URL(string: "https://www.haidan.video/torrents.php")!,
            hrefPattern: NexusPHPAdapter.defaultDetailHrefPattern, relaxed: true)
        XCTAssertNil(hit, "站外链接推给下载器只会解析失败，不算找到")
    }
}
