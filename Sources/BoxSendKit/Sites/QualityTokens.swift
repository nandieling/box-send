import Foundation

/// 从发布名称解析质量标记。
/// 用途：1) 质量型分类（HDHome/TTG 按分辨率分区）；2) 各站 medium/codec/audiocodec/standard 下拉自动填充。
enum QualityTokens {
    /// 媒介/源介质 token。mediainfo 传入源页 MediaInfo/BDInfo 原文：
    /// 里面出现 x264/x265（软件编码器）说明这份「蓝光盘」是压制出来的，应选压制媒介。
    static func medium(from name: String, kind: ReleaseKind?, mediainfo: String = "",
                       sourceMedium: String? = nil) -> String? {
        let n = name.lowercased()
        if n.contains("remux") { return "remux" }
        let src = mediumToken(fromSourceLabel: sourceMedium)
        // FLAC / APE / M4A 是音轨格式：只有音乐发布（或标题压根没有视频痕迹）才拿它定媒介。
        // 动画、剧集的蓝光压制盘常带 FLAC 音轨，以前那样判会被带去 Track
        //（优堡那条「Minami-ke Tadaima S04 1080p Blu-Ray x265 FLAC 2.0」审核就是「媒介错误」）。
        if kind == .music { return "track" }
        // 源站媒介行已经写明「Encode（压制）」时跟着源站走，
        // 别让标题里的 FLAC 音轨把整条种子当成无损音乐
        if src == "encode" { return "encode" }
        let audioFormat = n.contains("flac") || n.contains("ape") || n.contains("m4a")
        if (audioFormat || src == "track"), !hasVideoMediumHint(n) { return "track" }
        if n.contains("hdtv") { return "hdtv" }
        let isDisc = n.contains("bluray") || n.contains("blu-ray") || n.contains("bdrip") || n.contains("brrip") || n.contains("bdiso")
        let isWeb = n.contains("web-dl") || n.contains("webdl") || n.contains("web rip") || n.contains("webrip")
        // BDMV / ISO 是原盘目录与镜像：即便轨里写着编码器也不算压制盘
        let isRawDisc = n.contains("bdmv") || n.contains("iso")
        // 压制判据：标题或 MediaInfo 里出现软件编码器 x264/x265，或源站「媒介」行明写 Encode。
        // AVC / H.264 / H.265 这些格式名不算——原盘视频轨本来就常是这些（见 hasSoftwareEncoder）
        let pressed = !isRawDisc && (hasSoftwareEncoder(name) || hasSoftwareEncoder(mediainfo)
                                     || src == "encode")
        let is8K = n.contains("8k") || n.contains("4320")
        let is4K = n.contains("2160p") || n.contains("4k") || n.contains("uhd")
        if is8K { return isDisc ? "uhdbd8k" : "uhd8k" }
        if is4K {
            if isDisc { return "uhdbd" }
            if isWeb { return "webdl" }
            return "uhd"
        }
        if n.contains("1080p") || n.contains("1080i") || n.contains("720p") || n.contains("1440p") || n.contains("2k") {
            if isDisc { return pressed ? "encode" : "bluray" }
            if isWeb { return "webdl" }
            return "encode"
        }
        if n.contains("dvd") { return "dvd" }
        // 标题什么视频痕迹都没写出来时，才让源站那句「媒介」说了算（原来这里直接留空）
        return src
    }

    /// 源站详情页「媒介」行的文案（Encode / REMUX / WEB-DL / Blu-ray / HDTV / DVD / Track…）
    /// 归一成媒介 token。认不出给 nil：站点写自己那套词时不硬套。
    static func mediumToken(fromSourceLabel label: String?) -> String? {
        guard let label else { return nil }
        let t = label.lowercased()
            .replacingOccurrences(of: #"[\s\-_./()（）\[\]｜|,，:：]"#, with: "", options: .regularExpression)
        if t.isEmpty { return nil }
        if t.contains("remux") { return "remux" }
        if t.contains("encode") || t.contains("压制") || t.contains("重编码") { return "encode" }
        if t.contains("webrip") { return "webrip" }
        if t.contains("webdl") || t.contains("流媒体") || t.contains("web") { return "webdl" }
        if t.contains("hdtv") || t.contains("iptv") { return "hdtv" }
        if t.contains("dvd") { return "dvd" }
        if t.contains("uhd") || t.contains("4k") { return "uhdbd" }
        if t.contains("bluray") || t.contains("蓝光") || t.contains("原盘") { return "bluray" }
        if t.contains("track") || t.contains("cd") || t.contains("无损") { return "track" }
        return nil
    }

    /// 标题里有没有视频发布的痕迹（分辨率、碟片、流媒体、视频编码器）。
    /// 用来分「音乐发布带 FLAC」与「动画带 FLAC 音轨」，只在传入已小写的标题时使用。
    static func hasVideoMediumHint(_ loweredName: String) -> Bool {
        ["1080p", "1080i", "720p", "480p", "576p", "2160p", "4320", "1440p", "4k", "8k", "uhd", "2k",
         "bluray", "blu-ray", "bdrip", "brrip", "bdmv", "bdiso", "dvd", "hddvd",
         "web-dl", "webdl", "webrip", "web rip", "hdtv", "iptv",
         "x264", "x265", "h264", "h265", "hevc", "avc", "av1", "vc1", "xvid", "remux"].contains { loweredName.contains($0) }
    }

    /// 文本里是否出现软件编码器 x264 / x265（x.264、libx264、x265 core 这类写法归一后同样命中）。
    /// 只认这两个词：AVC / H.264 是格式名，原盘视频轨本来就常是 AVC，不能当成压制依据。
    static func hasSoftwareEncoder(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let t = text.lowercased()
            .replacingOccurrences(of: #"[.\s_\-/]"#, with: "", options: .regularExpression)
        return t.contains("x264") || t.contains("x265")
    }

    /// 碟片发布带中文字幕的证据（内封中字 / 字幕来自字幕站 / 中英双字…）。
    /// 刻意不认裸「中文」：那可能只是中文配音或简介正文里的词。
    static func hasChineseSubtitleEvidence(_ info: ReleaseInfo) -> Bool {
        let text = HTMLUtil.stripTags(info.descr) + "\n" + info.subtitle + "\n" + info.name
            + "\n" + info.sourceTags.joined(separator: " ")
        // 「官字/官字组」说明中文字幕是碟自带的官方字幕，不是后期加工盘
        if text.contains("官字") { return false }
        return ["中字", "中文字幕", "中英双字", "中英字幕", "简中", "繁中", "简体字幕", "繁体字幕",
                "简体中文", "繁体中文", "字幕来自", "自制字幕", "原创字幕"].contains { text.contains($0) }
    }

    /// 中国大陆原创发布：简繁中文字幕是碟自带的，不能拿来当 DIY 依据（港台、外语碟加中字仍是 DIY）
    static func isMainlandChineseRelease(_ info: ReleaseInfo) -> Bool {
        let r = info.region
        guard !r.isEmpty else { return false }
        if r.contains("港") || r.contains("澳") || r.contains("台") { return false }
        return r.contains("大陆") || r.contains("内地") || r.contains("中国")
    }

    /// 发布名里是否把 DIY 当独立词写（DIY. / .DIY / DIY- / [DIY] 都算）。
    /// 必须看边界：发布组名 -LuckDIY 只是组名，不代表「这份发布是 DIY」。
    static func hasDIYToken(_ name: String) -> Bool {
        name.range(of: #"(^|[^A-Z0-9])DIY([^A-Z0-9]|$)"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// 是否 DIY 发布（媒介选「Blu-ray/DIY」、标签打 DIY 的共同判据）。
    /// 蓝光原盘与蓝光 DIY 是两个概念：蓝光盘没中文字幕 = 原盘，加装了中文字幕 = DIY。
    /// 1) 发布名把 DIY 写成独立词，或源站标签行有 DIY / 自压 / 自制 / 重制 / 汉化
    ///    —— 这是明写，什么媒介都跟随；
    /// 2) 没明写时，只有蓝光盘（Blu-ray / UHD 碟）用「带中文字幕」推 DIY。
    ///    REMUX 不推：Remux 是原盘无损封装，站点的 DIY 专指蓝光 DIY
    ///    （天空那条 1080p Blu-ray Remux 内封中字曾被误打 DIY）。
    static func isDIYRelease(_ info: ReleaseInfo) -> Bool {
        if hasDIYToken(info.name) { return true }
        let n = info.name
        if n.contains("自压") || n.contains("自制") || n.contains("重制") { return true }
        if info.sourceTags.contains(where: {
            ["diy", "自压", "自制", "重制", "汉化"].contains($0.lowercased())
        }) { return true }
        let m = medium(from: info.name, kind: info.kind, mediainfo: info.mediainfo)
        guard ["bluray", "uhdbd", "uhdbd8k"].contains(m ?? "") else { return false }
        if isMainlandChineseRelease(info) { return false }
        // 认不出产地时不瞎猜：国产剧的简介也常写「中文字幕」。要有外语原声的痕迹才当外发加工盘
        if info.region.isEmpty, !hasForeignLanguageEvidence(info) { return false }
        return hasChineseSubtitleEvidence(info)
    }

    /// 外语原声的痕迹（简介的「语言」行、"日语中字" 这类说法）：产地缺失时用它判断
    /// 这份发布不是国产原创（国产剧简介也常写「中文字幕」，不能当成 DIY 依据）
    static func hasForeignLanguageEvidence(_ info: ReleaseInfo) -> Bool {
        let t = HTMLUtil.stripTags(info.descr) + "\n" + info.subtitle + "\n" + info.genre
        return ["日语", "日文", "英语", "英文", "韩语", "韩文", "德语", "法语", "意大利语",
                "西班牙语", "泰语", "俄语", "粤语", "闽南语", "original language"].contains { t.contains($0) }
    }

    /// 分辨率型分类 token（HDHome/TTG 的分类按分辨率划分）
    static func catProfile(from name: String, kind: ReleaseKind?) -> String? {
        let n = name.lowercased()
        if kind == .music { return nil }
        if n.contains("remux") { return "remux" }
        let isDisc = n.contains("bluray") || n.contains("blu-ray") || n.contains("bdrip") || n.contains("brrip") || n.contains("bdiso")
        let is8K = n.contains("8k") || n.contains("4320")
        let is4K = n.contains("2160p") || n.contains("4k") || n.contains("uhd")
        if is8K { return isDisc ? "8k-bd" : "8k" }
        if is4K { return isDisc ? "uhd-bd" : "2160p" }
        if n.contains("1440p") || n.contains("2k") { return "1440p" }
        if n.contains("1080p") { return "1080p" }
        if n.contains("1080i") { return "1080i" }
        if n.contains("720p") { return "720p" }
        if n.contains("dvd") { return "dvd" }
        if n.contains("480") || n.contains("sd") { return "sd" }
        return nil
    }

    /// 发布名形态："series" = 整季/多集（有季或集标记），"movie" = 单片。
    /// 观众这类没有动漫版块的站要用它把动画分进 电影 / 剧集 两个分区。
    static func releaseShape(from name: String) -> String {
        let n = name.lowercased()
        let patterns = [
            #"s\d{1,2}[.\-_ ]?e\d{1,3}"#,          // S01E02 / S03-E05
            #"\bep\d{1,3}\b"#,                     // EP03
            #"(?<!\d)\d{1,2}x\d{1,3}(?!\d)"#,      // 8x12
            #"第\s*\d+\s*[集话話季]"#,               // 第12集
            #"全\s*\d+\s*[集话話]"#,                // 全24话
            #"\bs\d{1,2}\b"#,                      // 整季包 S03
        ]
        for pat in patterns where n.range(of: pat, options: .regularExpression) != nil {
            return "series"
        }
        return "movie"
    }

    /// 视频编码 token：先看发布名；Remux 的名字常不写编码（或只写 REMUX），
    /// 这时用 MediaInfo 视频轨的 Format/Codec ID（用户要求按 mediainfo 判定）。
    static func codec(from name: String, mediainfo: String = "") -> String? {
        if let c = codec(fromName: name) { return c }
        return codec(fromMediaInfo: mediainfo)
    }

    static func codec(fromName name: String) -> String? {
        let n = name.lowercased()
        if n.contains("x265") || n.contains("hevc") || n.contains("h265") || n.contains("h.265") { return "hevc" }
        if n.contains("x264") || n.contains("avc") || n.contains("h264") || n.contains("h.264") { return "avc" }
        if n.contains("xvid") { return "xvid" }
        if n.contains("vc-1") || n.contains("vc1") { return "vc1" }
        if n.contains("av1") { return "av1" }
        if n.contains("vp9") { return "vp9" }
        if n.contains("mpeg-2") || n.contains("mpeg2") { return "mpeg2" }
        return nil
    }

    /// MediaInfo 里能认出的视频编码（顺序 = 判定优先级，HEVC 先于 AVC，
    /// 免得 "MPEG-H/ISO/HEVC" 被后面含 avc 的行抢走）
    static let mediaInfoCodecs: [(token: String, keys: [String])] = [
        ("hevc", ["hevc", "h.265", "h265"]),
        ("avc", ["avc", "h.264", "h264"]),
        ("vc1", ["vc-1", "vc1"]),
        ("mpeg2", ["mpeg-2", "mpeg2"]),
        ("av1", ["av1"]),
        ("vp9", ["vp9", "vp8"]),
        ("prores", ["prores"]),
        ("xvid", ["xvid"]),
    ]

    /// 只读 MediaInfo 的 Format / Codec ID 行（Format profile、Format settings 这类
    /// 带后缀的行不算，它们会把容器/音频信息当成视频编码）
    static func codec(fromMediaInfo text: String) -> String? {
        guard !text.isEmpty else { return nil }
        let re = try! NSRegularExpression(
            pattern: #"^\s*(?:format|codec\s*id)\s*[:：]\s*(.+)$"#,
            options: [.caseInsensitive, .anchorsMatchLines])
        for m in re.matches(in: text, options: [], range: NSRange(text.startIndex..., in: text)) {
            guard let r = Range(m.range(at: 1), in: text) else { continue }
            let v = text[r].lowercased().replacingOccurrences(of: " ", with: "")
            for (token, keys) in mediaInfoCodecs where keys.contains(where: { v.contains($0) }) {
                return token
            }
        }
        return nil
    }

    static func audio(from name: String, mediainfo: String = "") -> String? {
        let n = name.lowercased()
        if n.contains("dts:x") || n.contains("dts x") { return "dtsc" }
        if n.contains("dts-hd") || n.contains("dts hd") || n.contains("dts.hd") || n.contains("dts-hdma") {
            if n.contains(".ma") || n.contains("-ma") || n.contains(" ma") || n.contains("dma") { return "dtsma" }
            return "dtsbr"
        }
        if n.contains("truehd") { return n.contains("atmos") ? "truehd atmos" : "truehd" }
        if n.contains("e-ac3") || n.contains("e-ac-3") || n.contains("eac3") || n.contains("ddp") || n.contains("dpp")
            || n.contains("dd+") { return n.contains("atmos") ? "eac3 atmos" : "eac3" }
        if n.contains("dd5") || n.contains("ac3")
            || n.range(of: #"(^|[ ._\-])dd(?:[ ._\-]|$)"#, options: .regularExpression) != nil { return "ac3" }
        if n.contains("dts") { return "dts" }
        if n.contains("flac") { return "flac" }
        if n.contains("ape") { return "ape" }
        if n.contains("opus") { return "opus" }
        if n.contains("m4a") || n.contains("alac") { return "m4a" }
        if n.contains("aac") { return "aac" }
        if n.contains("mp3") { return "mp3" }
        if n.contains("ogg") { return "ogg" }
        if n.contains("wav") { return "wav" }
        if n.contains("lpcm") || n.contains("pcm") { return "pcm" }
        return audio(fromMediaInfo: mediainfo)
    }

    /// 从 MediaInfo 第一条 Audio 轨提取音频编码。
    /// MediaInfo 的后续音轨不能覆盖主音频，避免上传时把第二条音轨误当成主音频。
    static func audio(fromMediaInfo text: String) -> String? {
        guard !text.isEmpty else { return nil }
        let lines = text.components(separatedBy: .newlines)
        var inFirstAudio = false
        var sawAudio = false
        var audioLines: [String] = []
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.range(of: #"^Audio(?:\s+#\d+)?\s*:?\s*$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                if sawAudio { break }
                sawAudio = true
                inFirstAudio = true
                continue
            }
            guard inFirstAudio else { continue }
            if line.range(of: #"^(?:General|Video|Text|Menu|Image|Other)(?:\s+#\d+)?\s*$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                break
            }
            audioLines.append(line)
        }

        // 站点摘要有时把第一条音轨压成一行，例如「Audio #1: English E-AC-3 5.1」。
        if audioLines.isEmpty {
            for line in lines where line.range(of: #"^Audio\s*#?1\s*:"#, options: [.regularExpression, .caseInsensitive]) != nil {
                audioLines = [line]
                break
            }
        }
        guard !audioLines.isEmpty else { return nil }
        let value = audioLines.joined(separator: " ").lowercased()
        let hasAtmos = value.contains("atmos") || value.contains("joc")
        if value.contains("truehd") { return hasAtmos ? "truehd atmos" : "truehd" }
        if value.contains("dts:x") || value.contains("dtsx") { return "dtsc" }
        if value.contains("dts-hd") || value.contains("dts hd") || value.contains("dtshd") {
            return value.contains("ma") || value.contains("master audio") ? "dtsma" : "dtsbr"
        }
        if value.contains("e-ac-3") || value.contains("e-ac3") || value.contains("eac3")
            || value.contains("enhanced ac-3") || value.contains("dolby digital plus") {
            return hasAtmos ? "eac3 atmos" : "eac3"
        }
        if value.contains("ac-3") || value.contains("ac3") || value.contains("dolby digital") { return "ac3" }
        if value.contains("flac") { return "flac" }
        if value.contains("ape") { return "ape" }
        if value.contains("opus") { return "opus" }
        if value.contains("alac") || value.contains("m4a") { return "m4a" }
        if value.contains("aac") { return "aac" }
        if value.contains("lpcm") || value.contains("pcm") { return "pcm" }
        if value.contains("wav") { return "wav" }
        if value.contains("mp3") || value.contains("mpeg audio") { return "mp3" }
        if value.contains("ogg") || value.contains("vorbis") { return "ogg" }
        return nil
    }

    /// 判断文本是否明确包含 Dolby Vision。
    /// 标题允许独立的 DV，MediaInfo 还会使用 dvhe/dvh1 编码标识。
    static func hasDolbyVisionEvidence(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.contains("dolby vision") || lower.contains("dovi") || lower.contains("杜比视界") || lower.contains("杜比视频") {
            return true
        }
        if lower.range(of: #"\b(?:dvhe|dvh1|dvav|dva1)\.\d{2}\.\d{2}\b"#, options: .regularExpression) != nil {
            return true
        }
        return text.range(of: #"(?i)(^|[^A-Z0-9])DV([^A-Z0-9]|$)"#, options: .regularExpression) != nil
    }

    /// 是否为连载体裁（有集数可言）：分类是剧集/综艺天然是连载；动漫要能看到集数痕迹
    /// （S01E02、EP03、8x12、第12集、全24话、S03 整季包、[01-24] 区间）。
    /// 源站标签之外，"完结"二字要成为依据，必须先有这些集数痕迹。
    static func isEpisodicRelease(_ info: ReleaseInfo) -> Bool {
        if [.series, .tvshow].contains(info.kind ?? .other) { return true }
        if releaseShape(from: info.name) == "series" { return true }
        let text = info.name + "\n" + info.subtitle
        if text.range(of: "全\\s*\\d+\\s*[集话話季]", options: .regularExpression) != nil { return true }
        // 集数区间：[01-24]、01-24 集；前后不允许再接数字或小数点，避免 "2.1-5.1" 这类音轨写法命中
        let range = "(?<![\\d.~至-])\\d{1,3}\\s*[-~至]\\s*\\d{1,3}(?![\\d.~至-])"
        return info.name.range(of: range, options: .regularExpression) != nil
    }

    /// 单片（电影/剧场版/映画/OVA）：这类发布没有「连载/完结」可言。
    /// 只看发布名与副标题（源站译名），简介正文里提到剧场版不算。
    static func isFilmRelease(_ info: ReleaseInfo) -> Bool {
        if info.kind == .movie { return true }
        let text = info.name + "\n" + info.subtitle
        return text.range(of: "剧场版|劇場版|映画|电影版|電影版|\\bOVA\\b|\\bmovie\\b|\\bfilm\\b",
                          options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// 发布名中的年份（第一个 19xx/20xx 四位数字）
    /// 规范标签判定（源名 + 简介 + mediainfo 文本证据）——各适配器共享
    /// 标签文案 -> 规范标签（源站"标签"行文案、目标站复选框文案共用一张表）
    /// 顺序 = 匹配优先级：atmos 先于 dovi（"杜比全景声"）、hdr10plus 先于 hdr10（"HDR10"是"HDR10+"子串）
    static let tagTextMap: [(tag: String, keywords: [String])] = [
        ("atmos", ["atmos", "全景声"]),
        ("dovi", ["dovi", "杜比视界", "杜比视频", "dolby vision"]),
        ("hdr10plus", ["hdr10+", "hdrm"]),
        ("hdr10", ["hdr10", "hdr"]),
        ("dtsx", ["dtsx", "dts:x"]),
        ("chinese_sub", ["中字", "中文字幕", "中文", "简中", "繁中", "zz"]),
        ("english_sub", ["英字", "英文字幕", "english sub"]),
        ("demand", ["应求", "应求种"]),
        ("mandarin", ["国语"]),
        ("cantonese", ["粤语", "粤配"]),
        ("forbid", ["禁转", "禁止转载", "jz"]),
        ("limited", ["限转", "xz"]),
        ("diy", ["diy", "自压"]),
        // 「高分」「高码」是站内审核用的质量标签（龙）：判据见 doubanRating / videoBitrateMbps
        ("highrating", ["高分", "高评分"]),
        ("highbitrate", ["高码率", "高码"]),
        // 表里刻意没有 official / first：官种、首发都是源站自己的概念，
        // 转出去的种子既不是本站官种、也不是本站首发，一律不跟随源站。
        ("disc", ["原盘"]),
        ("completed", ["完结", "完結", "全集", "complete", "finished"]),
        // 连载体裁的两态：单集在更新（连载），整季包（合集）。
        // 有的站没有「完结」标签，整季包就是靠「合集」表达（春天、优堡）
        ("serial", ["连载", "連載", "连载中", "連載中", "更新中", "正在更新"]),
        ("pack", ["合集", "整季", "全季", "pack"]),
        ("anime", ["动画", "动漫", "anime"]),
        ("remux", ["remux"]),
        // 题材标签：取源站「类别」行（财神等站按题材标签审核，缺题材标签会被打回）
        ("comedy", ["喜剧", "comedy"]),
        ("action", ["动作", "action"]),
        // 情色不等于爱情：唐PT 的标签里有「情色」没有「爱情」，
        // 把情色当爱情关键词会让爱情片被勾成情色（审核口径也不同）
        ("romance", ["爱情", "romance"]),
        ("erotic", ["情色", "伦理", "三级", "erotic"]),
        ("drama", ["剧情", "drama"]),
        ("scifi", ["科幻", "sci-fi", "scifi"]),
        ("horror", ["恐怖", "horror"]),
        ("thriller", ["惊悚", "悬疑", "thriller", "mystery"]),
        ("documentary", ["纪录", "纪录片", "documentary"]),
        ("war", ["战争", "war"]),
        ("family", ["家庭", "family"]),
        ("crime", ["犯罪", "crime"]),
        ("history", ["历史", "古装", "history"]),
        ("sport", ["运动", "体育", "sport"]),
        ("fantasy", ["奇幻", "魔幻", "玄幻", "fantasy"]),
        ("adventure", ["冒险", "adventure"]),
        ("music_film", ["歌舞", "音乐", "music"]),
        ("children", ["儿童", "child"]),
        ("animation", ["动画", "动漫", "animation"]),
    ]

    /// 规范标签 -> 站点标签值/字段名 的映射见各站 overrides（tagMap / tagCheckboxes）
    static func canonicalTags(_ info: ReleaseInfo) -> [String] {
        var tags: [String] = []
        let n = info.name.uppercased()
        let evidence = HTMLUtil.stripTags(info.descr) + "\n" + info.mediainfo + "\n" + info.subtitle
        if n.contains("DTS:X") || n.contains("DTS X") { tags.append("dtsx") }
        if n.contains("ATMOS") { tags.append("atmos") }
        if n.contains("HDR10+") { tags.append("hdr10plus") }
        else if n.contains("HDR10") { tags.append("hdr10") }
        if hasDolbyVisionEvidence(info.name + "\n" + info.mediainfo) { tags.append("dovi") }
        if evidence.contains("中文字幕") || evidence.contains("简体") || evidence.contains("繁体") || evidence.contains("中文") || evidence.contains("中字") || info.name.contains("中字") {
            tags.append("chinese_sub")
        }
        // 英文字幕（龙的「英字」按这条勾）：源站标签行之外，简介与发布名里的字幕说明也算
        if hasEnglishSubtitles(info: info) { tags.append("english_sub") }
        // DIY 判定见 isDIYRelease：写明 DIY，或碟片发布带中文字幕证据（外发加工盘）
        if isDIYRelease(info) { tags.append("diy") }
        if ["bluray", "uhdbd", "uhdbd8k"].contains(medium(from: info.name, kind: info.kind,
                                                          mediainfo: info.mediainfo)) {
            tags.append("disc")
        }
        if info.isForbidReseed { tags.append("forbid") }
        if evidence.contains("限转") { tags.append("limited") }
        if medium(from: info.name, kind: info.kind, mediainfo: info.mediainfo) == "remux" { tags.append("remux") }
        if info.kind == .anime { tags.append("anime") }
        if isCompletedRelease(info) { tags.append("completed") }
        // 源站「标签」行是打标最权威的依据（英字/应求/题材等无法从发布名推断）。
        for raw in info.sourceTags {
            let s = raw.lowercased()
            for (tag, keywords) in tagTextMap where !tags.contains(tag) {
                if keywords.contains(where: { s.contains($0) }) { tags.append(tag) }
            }
        }
        for tag in genreTags(info.genre) where !tags.contains(tag) { tags.append(tag) }
        // 质量标签：豆瓣 ≥8 分打「高分」，码率达到本站分辨率门槛打「高码」（龙按这两项审核）
        if let score = doubanRating(info), score >= highRatingThreshold { tags.append("highrating") }
        if isHighBitrateRelease(info) { tags.append("highbitrate") }
        // 「完结」是连载体的概念：动画电影（剧场版/映画/OVA）即使被源站标了完结也不跟随
        if isFilmRelease(info) { tags.removeAll { $0 == "completed" } }
        // DIY 不算原盘发布：52PT、劳改所把「原盘」与「DIY」当互斥标签审核，
        // 媒介下拉已经选了 Blu-ray/DIY，再勾原盘就是自相矛盾
        if tags.contains("diy") { tags.removeAll { $0 == "disc" } }
        return tags
    }

    /// 发布是否带英文字幕（龙「英字」等标签的判据）。只认字幕语境里的「英」：
    /// 简介「字幕：中英」「英文字幕」「中英特效字幕」「内封英字」，以及发布名里成对写的
    /// CHS/ENG、ENG SUB。单看 ENG / 英语 多半是语种或配音，不当成字幕证据；
    /// MediaInfo 里的 "Language : English" 同理不算，所以不拿它当依据。
    static func hasEnglishSubtitles(info: ReleaseInfo) -> Bool {
        let text = HTMLUtil.stripTags(info.descr) + "\n" + info.subtitle
        if text.range(of: #"英[^。，、；\n]{0,8}字[幕目]|英字|字[幕目][^。，、；\n]{0,10}英|中英双[字效]"#,
                      options: .regularExpression) != nil { return true }
        let lower = (text + " " + info.name).lowercased()
        let flat = lower.replacingOccurrences(of: #"[._ |+~/-]"#, with: "/", options: .regularExpression)
        if flat.range(of: #"(?:chs|cht|chi|zh|cn)/eng(?:/|$)|eng/(?:chs|cht|chi|zh|cn)(?:/|$)"#,
                      options: .regularExpression) != nil { return true }
        if flat.contains("engsub") { return true }
        return lower.range(of: #"(?:eng|english)[ ._\-]subs?(?:\b|$)"#, options: .regularExpression) != nil
    }

    /// 标签选项的「限定词」守卫：站点选项常在规范词上再加限定
    /// （「高分国剧」比「高分」多了产地与体裁，「高分美剧」多了产地）。
    /// 这些限定词自带门槛，这份发布自己得满足才允许走「包含」那条匹配，否则宁可不勾。
    /// 优堡那条日本动画被豆瓣 8 分推成「高分国剧」，审核直接打回「去除高分国剧标签」。
    static func qualifiedLabelAllowed(_ info: ReleaseInfo, keyword: String, label: String) -> Bool {
        let l = normLabel(label), k = normLabel(keyword)
        guard !l.isEmpty, !k.isEmpty else { return false }
        guard l.contains(k) else { return l == k }
        let rest = l.replacingOccurrences(of: k, with: "")
        if rest.isEmpty { return true }
        for (word, ok) in qualifierFacts(info) where rest.contains(word) {
            if ok == false { return false }        // nil = 证据不足，按满足放行
        }
        return true
    }

    /// 限定词 → 这份发布是否满足（三态）。true 满足、false 有明确反证、nil 证据不足。
    /// 只有拿得准的反证才拦标签：证据不足时放行，免得把站点本来该勾的标签抹掉
    ///（动画电影对上「动画电影」这种标签，判不准就别替站点做决定）。
    private static func qualifierFacts(_ info: ReleaseInfo) -> [(String, Bool?)] {
        let text = (info.region + " " + info.genre + " " + info.siteCategory + " "
                    + info.subtitle + " " + info.name).lowercased()
        func mentions(_ words: [String]) -> Bool { words.contains { text.contains($0) } }
        /// 产地型限定词（国剧 / 美剧 / 港剧…）：产地写了就算数，写了别的就不算；没写算证据不足。
        /// 「X 剧」结尾的词还要求体裁不是单片电影。
        func regionFact(_ regionWords: [String], _ mentionWords: [String],
                        seriesOnly: Bool = false) -> Bool? {
            if regionWords.contains(where: { info.region.contains($0) }) { return true }
            if mentions(mentionWords) { return true }
            if seriesOnly, info.kind == .movie { return false }
            guard !info.region.isEmpty else { return nil }
            return false
        }
        /// 体型限定词（电影 / 剧集 / 动画…）：kind 或文案正面命中算满足，
        /// 命中互斥体裁算不满足，其余留给 nil。
        func kindFact(_ yes: [ReleaseKind], _ negative: [ReleaseKind],
                      _ mentionWords: [String]) -> Bool? {
            if let kind = info.kind, yes.contains(kind) { return true }
            if mentions(mentionWords) { return true }
            if let kind = info.kind, negative.contains(kind) { return false }
            return nil
        }
        let mainland = ["大陆", "内地", "中国"]
        return [
            ("国剧", regionFact(mainland, ["国产", "内地剧", "大陆剧", "国剧"], seriesOnly: true)),
            ("国产", regionFact(mainland, ["国产"])),
            ("华语", regionFact(["大陆", "内地", "中国", "港", "澳", "台"], ["国语", "华语", "粤语"])),
            ("美剧", regionFact(["美", "欧美"], ["美剧", "美国"], seriesOnly: true)),
            ("英剧", regionFact(["英"], ["英剧", "英国"], seriesOnly: true)),
            ("日剧", regionFact(["日"], ["日剧", "日本"], seriesOnly: true)),
            ("韩剧", regionFact(["韩"], ["韩剧", "韩国"], seriesOnly: true)),
            ("港剧", regionFact(["港"], ["港剧"], seriesOnly: true)),
            ("台剧", regionFact(["台"], ["台剧"], seriesOnly: true)),
            ("泰剧", regionFact(["泰"], ["泰剧"], seriesOnly: true)),
            ("剧集", kindFact([.series, .tvshow, .anime], [.music, .sports], ["剧集", "电视剧", "连续剧"])),
            ("电视剧", kindFact([.series, .tvshow], [.movie, .anime, .music], ["电视剧", "连续剧"])),
            ("网剧", kindFact([.series, .tvshow], [.movie, .anime, .music], ["网剧"])),
            ("综艺", kindFact([.tvshow], [.anime, .movie, .music], ["综艺", "綜藝", "真人秀", "variety"])),
            ("纪录片", kindFact([.documentary], [.anime, .music], ["纪录", "紀錄", "纪实", "documentary"])),
            ("动画", kindFact([.anime], [.music, .sports], ["动画", "動漫", "动漫", "anime", "番剧"])),
            ("动漫", kindFact([.anime], [.music, .sports], ["动画", "動漫", "动漫", "anime", "番剧"])),
            ("电影", kindFact([.movie], [.series, .tvshow, .music],
                             ["电影", "電影", "剧场版", "劇場版", "映画", "movie", "film"])),
            ("音乐", kindFact([.music], [.anime, .movie, .series, .tvshow],
                             ["音乐", "音樂", "唱片", "album", "flac"])),
            ("体育", kindFact([.sports], [.anime, .music, .movie], ["体育", "赛事", "賽事", "sport"])),
        ]
    }

    /// 源站「类别」行（如 "喜剧 / 动画"）解析成题材标签。
    /// 只看类别行，不从简介正文取，避免简介里的演职员/简介文案误命中标签。
    static func genreTags(_ genre: String) -> [String] {
        let lower = genre.lowercased()
        guard !lower.isEmpty else { return [] }
        let parts = lower.components(separatedBy: CharacterSet(charactersIn: "/、,;|,，； "))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var out: [String] = []
        for part in parts {
            // 每个题材词只取第一个命中的规范标签（"动画" 归 anime，不再重复产出 animation）
            if let hit = tagTextMap.first(where: { e in e.keywords.contains { part == $0 || part.contains($0) } }) {
                if !out.contains(hit.tag) { out.append(hit.tag) }
            }
        }
        return out
    }

    /// 连载类（动漫/剧集/综艺）之外一律不打"完结"：电影、纪录片的简介里出现
    /// "完结"/"Complete name"（MediaInfo 字段）曾被误判成整季完结（多站误勾完结标签）。
    /// 判定顺序：连载类闸门 -> 源站"连载中/完结"标记 -> 文案完结标记 -> 整季包启发式。
    static func isCompletedRelease(_ info: ReleaseInfo) -> Bool {
        guard [.anime, .series, .tvshow].contains(info.kind ?? .other) else { return false }
        // 源站明确标注连载中时，一票否决（整季包启发式也不能翻案）
        if info.sourceTags.contains(where: {
            ["未完结", "未完結", "连载", "連載", "更新中", "正在更新", "分集"].contains($0)
        }) { return false }
        // 电影（含动画电影）没有连载概念：标题叫「完结篇」也不算
        if isFilmRelease(info) { return false }
        if info.sourceTags.contains(where: {
            ($0.contains("完结") || $0.contains("完結")) && !$0.contains("未")
        }) { return true }
        // 往下是文案启发式：得先有集数痕迹，否则简介正文里出现「完结」就误判整季完结
        guard isEpisodicRelease(info) else { return false }
        let raw = (HTMLUtil.stripTags(info.descr) + "\n" + info.subtitle + "\n" + info.name)
            .replacingOccurrences(of: "未完结", with: "")
            .replacingOccurrences(of: "未完結", with: "")
        if raw.range(of: "完结|完結|全集", options: .regularExpression) != nil { return true }
        if raw.range(of: "全\\s*\\d+\\s*[集话話]", options: .regularExpression) != nil { return true }
        // 英文 complete/finished：排除 MediaInfo 的 "Complete name" 字段行
        if raw.range(of: #"(?i)\b(complete|finished)\b(?!\s*name)"#, options: .regularExpression) != nil {
            return true
        }
        let n = info.name.uppercased()
        let season = n.range(of: #"S\d{1,2}(?![\dE])"#, options: .regularExpression) != nil
        let singleEpisode = n.range(of: #"(E\d{1,3}|第\s*\d+\s*[集话])"#, options: .regularExpression) != nil
        return season && !singleEpisode
    }

    /// 分类/标签文案的繁体字形归一：站点分类表多用繁体或中英混排（"紀錄教育""卡通動漫"），
    /// 只按简体关键词匹配会整批漏掉（1PTBA、麒麟、咖啡的纪录片分类曾因此上传失败）
    static func toSimplified(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for c in s { out.append(tradToSimp[c] ?? c) }
        return out
    }

    /// 关键词匹配用的归一形式：小写 + 去空白 + 繁体转简体
    static func normLabel(_ s: String) -> String {
        toSimplified(s).lowercased()
            .replacingOccurrences(of: "[\\s\u{3000}\u{00A0}]+", with: "", options: .regularExpression)
    }

    private static let tradToSimp: [Character: Character] = {
        let t = Array("紀錄電視劇綜藝動樂會體賽軟遊戲書結質圖頭羅時兒愛驚曆戰險畫壓過網從為與廣慶態發種專業個們說話漢簡聯訊腦絡資優麗應臺張")
        let s = Array("纪录电视剧综艺动乐会体赛软游戏书结质图头罗时儿爱惊历战险画压过网从为与广庆态发种专业个们说话汉简联讯脑络资优丽应台张")
        precondition(t.count == s.count, "繁简映射表两侧字数必须一致")
        var m: [Character: Character] = [:]
        for (i, c) in t.enumerated() { m[c] = s[i] }
        return m
    }()

    static func year(from name: String) -> Int? {
        guard let re = try? NSRegularExpression(pattern: "(?<![0-9])(?:19|20)[0-9]{2}(?![0-9])") else { return nil }
        let ns = NSRange(name.startIndex..., in: name)
        for m in re.matches(in: name, options: [], range: ns) {
            guard let r = Range(m.range, in: name), let v = Int(String(name[r])), (1900...2100).contains(v) else { continue }
            return v
        }
        return nil
    }

    static func standard(from name: String) -> String? {
        let n = name.lowercased()
        if n.contains("8k") || n.contains("4320") { return "8k" }
        if n.contains("2160p") || n.contains("4k") || n.contains("uhd") { return "2160p" }
        if n.contains("1080p") { return "1080p" }
        if n.contains("1080i") { return "1080i" }
        if n.contains("720p") { return "720p" }
        if n.contains("480") || n.contains("sd") || n.contains("dvd") { return "sd" }
        return nil
    }

    // MARK: - 评分与码率（「高分」「高码」标签的判据）

    /// 豆瓣 8 分以上算「高分」
    static let highRatingThreshold = 8.0

    /// 「高码」门槛（Mbps）：龙按分辨率分档，其余分辨率不设门槛
    static let highBitrateThresholds: [(standard: String, mbps: Double)] = [
        ("8k", 15), ("2160p", 15), ("1080p", 9), ("1080i", 9), ("720p", 4),
    ]

    /// 简介里的豆瓣评分（"◎豆瓣评分　9.3/10" / "❁ 豆瓣评分: 9.3"）；取不到返回 nil
    static func doubanRating(_ info: ReleaseInfo) -> Double? {
        rating(from: HTMLUtil.stripTags(info.descr))
    }

    /// "豆瓣评分 9.3/10"、"豆瓣評分：9.3" -> 9.3
    static func rating(from text: String) -> Double? {
        guard let re = try? NSRegularExpression(
            pattern: "豆瓣\\s*[评評]分[^0-9]{0,6}([0-9]{1,2}(?:[.,][0-9]{1,2})?)",
            options: [.caseInsensitive]) else { return nil }
        let ns = NSRange(text.startIndex..., in: text)
        for m in re.matches(in: text, options: [], range: ns) {
            guard let r = Range(m.range(at: 1), in: text),
                  let v = Double(number(text[r])) else { continue }
            if (0...10).contains(v) { return v }
        }
        return nil
    }

    /// 视频整体码率（Mbps）：优先 BDInfo「Total Bitrate: 46.11 Mbps」与
    /// MediaInfo「Overall bit rate : 42.1 Mb/s」，两处都没有时按 种子大小 ÷ 片长 估算。
    static func videoBitrateMbps(_ info: ReleaseInfo) -> Double? {
        let text = info.mediainfo + "\n" + HTMLUtil.stripTags(info.descr)
        if let mbps = declaredBitrateMbps(text) { return mbps }
        guard let size = info.size, size > 0, let secs = durationSeconds(text), secs >= 60 else { return nil }
        return Double(size) * 8 / secs / 1_000_000
    }

    /// 文本里明确写出的整体码率（BDInfo 的 Total Bitrate / MediaInfo 的 Overall bit rate）
    static func declaredBitrateMbps(_ text: String) -> Double? {
        // BDInfo 与 MediaInfo 都用空格对齐冒号，间隔可以有几十个字符
        let patterns = ["total\\s*bitrate[^0-9]{0,40}([0-9][0-9 .,]*)\\s*(mbps|mb/s|kbps|kb/s)",
                        "overall\\s*bit\\s*rate[^0-9]{0,40}([0-9][0-9 .,]*)\\s*(mbps|mb/s|kbps|kb/s)"]
        for pat in patterns {
            guard let re = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]) else { continue }
            let ns = NSRange(text.startIndex..., in: text)
            for m in re.matches(in: text, options: [], range: ns) {
                guard let vr = Range(m.range(at: 1), in: text),
                      let ur = Range(m.range(at: 2), in: text),
                      let v = Double(number(text[vr])) else { continue }
                let unit = text[ur].lowercased()
                let mbps = unit.hasPrefix("kb") ? v / 1000 : v
                if mbps > 0.05, mbps < 100_000 { return mbps }
            }
        }
        return nil
    }

    /// 片长（秒）：简介「◎片　　长　110分钟」、BDInfo「Length: 1:50:34」、MediaInfo「Duration : 1 h 33 min」
    static func durationSeconds(_ text: String) -> Double? {
        func first(_ pattern: String, _ groups: [Int]) -> [String]? {
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
            let ns = NSRange(text.startIndex..., in: text)
            for m in re.matches(in: text, options: [], range: ns) {
                let vals = groups.compactMap { g -> String? in
                    guard let r = Range(m.range(at: g), in: text) else { return nil }
                    return String(text[r])
                }
                if vals.count == groups.count { return vals }
            }
            return nil
        }
        if let v = first("片[^0-9]{0,8}长[^0-9]{0,8}([0-9]{1,4})\\s*(?:分钟|分|min)", [1]),
           let mins = Double(number(v[0])), mins >= 1 { return mins * 60 }
        if let v = first("([0-9]{1,2}):([0-9]{2}):([0-9]{2})", [1, 2, 3]),
           let h = Double(v[0]), let m = Double(v[1]), let s = Double(v[2]) {
            return h * 3600 + m * 60 + s
        }
        if let v = first("([0-9]{1,3})\\s*(?:h|小时)\\s*([0-9]{1,2})?\\s*(?:min|分钟)?", [1, 2]) {
            let h = Double(v[0]) ?? 0
            let m = v.count > 1 ? (Double(number(v[1])) ?? 0) : 0
            if h * 60 + m >= 1 { return h * 3600 + m * 60 }
        }
        return nil
    }

    /// "3 552" / "1,920" / "46.11" -> 可用于 Double() 的写法（千分位去掉，小数点保留）
    private static func number(_ s: some StringProtocol) -> String {
        var t = String(s).replacingOccurrences(of: " ", with: "")
        if t.contains(".") {
            t = t.replacingOccurrences(of: ",", with: "")      // "38,237,134" 千分位
        } else {
            t = t.replacingOccurrences(of: ",", with: ".")     // "9,3" 欧式小数点
        }
        return t
    }

    /// 达到本站分辨率的「高码」门槛
    static func isHighBitrateRelease(_ info: ReleaseInfo) -> Bool {
        guard let mbps = videoBitrateMbps(info),
              let std = standard(from: info.name) else { return false }
        guard let need = highBitrateThresholds.first(where: { $0.standard == std })?.mbps else { return false }
        return mbps >= need
    }
}
