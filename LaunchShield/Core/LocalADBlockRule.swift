import Foundation
import CryptoKit

/// The Baidu Netdisk recipe from the work order. The self-sold splash image
/// path changes with every campaign, so it is derived at runtime:
///
///   Library/Preferences/com.baidu.netdisk.plist
///     key "kBDNCSplashLastAdsFormat_<account>" -> record with activity_message
///     the splash image URL lives in activity_message's content_url_list
///     MD5 of the percent-encoded URL text       -> <md5>.png
///   Library/Caches/com.hackemist.SDImageCache/default/<md5>.png
///
/// Nothing here hard-codes a file name. The derivation is deterministic:
/// candidate URLs are collected in a fixed order (content_url_list first,
/// then every other URL in the message), each is matched against the cache,
/// and the largest matching image wins. There is no "newest file" guessing:
/// when no candidate matches a cached file, the miss is reported instead.
enum LocalADBlockRule {
    static let dynamicSplashBundleID = "com.baidu.netdisk"
    static let dynamicSplashDisplayName = "百度网盘"

    static let preferencesPath = "Library/Preferences/com.baidu.netdisk.plist"
    static let splashCacheRoot = "Library/Caches/com.hackemist.SDImageCache/default"
    static let splashKeyPrefix = "kBDNCSplashLastAdsFormat_"

    /// 分组名单改由 RulesStore 提供：内置保底一份，用户点「更新规则」
    /// 下载到新名单后，这里自动跟着换。
    static var thirdPartyCacheGroups: [(group: String, directories: [String], templates: [String], fingerprints: [RulesStore.Fingerprint])] {
        RulesStore.groups
    }

    /// 广告商的专属文件夹本身（包括空文件夹和所有子文件夹），相对路径，深的在前。
    /// 清零后把这些文件夹也冻上，广告商就没法在里面新建文件备货。
    /// 只含上面各家的专属目录，绝不含公共目录（图片缓存、default、tmp 本身都不在内）。
    static func freezeDirectories(container: String, channel: Channel, ownerBundleID: String = dynamicSplashBundleID) -> [String] {
        var result: [String] = []
        for group in thirdPartyCacheGroups {
            for directory in group.directories {
                let root = container + "/" + directory
                guard let item = channel.item(at: root), item.isDirectory, !item.isSymlink else { continue }
                result.append(directory)
                collectSubdirectories(container: container, relative: directory, channel: channel, into: &result)
            }
        }
        for relative in erosionMatchedDirectoryPaths(container: container, channel: channel, ownerBundleID: ownerBundleID) {
            guard let item = channel.item(at: container + "/" + relative), item.isDirectory, !item.isSymlink else { continue }
            result.append(relative)
            collectSubdirectories(container: container, relative: relative, channel: channel, into: &result)
        }
        let unique = Array(Set(result))
        // 深的先冻：先冻子文件夹，再冻外层文件夹。
        return unique.sorted { $0.components(separatedBy: "/").count > $1.components(separatedBy: "/").count }
    }

    private static func collectSubdirectories(container: String, relative: String, channel: Channel, into: inout [String]) {
        guard let items = try? channel.children(of: container + "/" + relative) else { return }
        for item in items where item.isDirectory && !item.isSymlink && !neverTouchOrDescend.contains(item.name.lowercased()) {
            let child = relative + "/" + item.name
            into.append(child)
            collectSubdirectories(container: container, relative: child, channel: channel, into: &into)
        }
    }

    // MARK: - Splash derivation

    static func resolveSelfSoldSplash(container: String, channel: Channel) -> SplashResolution? {
        let prefsPath = container + "/" + preferencesPath
        guard let prefsItem = channel.item(at: prefsPath),
              !prefsItem.isDirectory, !prefsItem.isSymlink else { return nil }
        guard let data = try? channel.read(prefsPath, maxBytes: 16 * 1024 * 1024) else { return nil }
        guard let plist = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] else {
            return nil
        }
        let cacheRoot = container + "/" + splashCacheRoot
        guard let cacheItem = channel.item(at: cacheRoot),
              cacheItem.isDirectory, !cacheItem.isSymlink else { return nil }
        let cachedFiles = (try? channel.children(of: cacheRoot))?.filter { !$0.isDirectory && !$0.isSymlink } ?? []

        let keys = plist.keys.filter { $0.hasPrefix(splashKeyPrefix) }.sorted()
        var bestPrimary: (resolution: SplashResolution, size: UInt64)?
        var bestSecondary: (resolution: SplashResolution, size: UInt64)?
        var unresolved: SplashResolution?
        for key in keys {
            guard let value = plist[key], let json = decodeJSON(value) else { continue }
            for message in activityMessages(in: json) {
                let (primary, secondary) = candidateURLs(in: message)
                for (urls, isPrimary) in [(primary, true), (secondary, false)] {
                    for url in urls {
                        for digest in digests(for: url) {
                            if let path = cachedFile(root: cacheRoot, md5: digest, cached: cachedFiles, channel: channel) {
                                let size = channel.item(at: path)?.size ?? 0
                                let found = SplashResolution(key: key,
                                                             url: url,
                                                             md5: digest,
                                                             path: path,
                                                             exists: true,
                                                             inferred: false,
                                                             cachedFileCount: cachedFiles.count)
                                if isPrimary {
                                    if bestPrimary == nil || size > bestPrimary!.size { bestPrimary = (found, size) }
                                } else if bestSecondary == nil || size > bestSecondary!.size {
                                    bestSecondary = (found, size)
                                }
                            } else if unresolved == nil {
                                unresolved = SplashResolution(key: key,
                                                              url: url,
                                                              md5: digest,
                                                              path: cacheRoot + "/" + digest + ".png",
                                                              exists: false,
                                                              inferred: false,
                                                              cachedFileCount: cachedFiles.count)
                            }
                        }
                    }
                }
            }
        }
        if let bestPrimary { return bestPrimary.resolution }
        if let bestSecondary { return bestSecondary.resolution }
        return unresolved
    }

    static func relativePath(container: String, path: String) -> String {
        let prefix = container.hasSuffix("/") ? container : container + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }


    // Container safety exclusions.
    private static let protectedBundleIDs: Set<String> = [
        "com.jbdotparty.Erosion", "com.apple.PosterBoard", "com.apple.springboard",
        "com.apple.Preferences", "com.apple.mobilephone"
    ]
    private static let ignoredAppGroupPrefixes: [String] = [
        "group.com.apple.", "systemgroup.", "group.com.jbdotparty.",
        "group.com.nssurge.", "group.com.liguangming.", "group.com.luo.",
        "group.com.loon", "group.ws.stash."
    ]

    static func shouldIgnoreAppGroup(_ bundleID: String) -> Bool {
        let lower = bundleID.lowercased()
        return ignoredAppGroupPrefixes.contains { lower.hasPrefix($0) }
    }

    // MARK: - Built-in local rule data
    // Curated per-app splash & ad cache candidate subpaths (only reported when verified present on disk)
    private static let appSpecificAdPaths: [String: [(relPath: String, zh: String, en: String)]] = [
        "com.sina.weibo": [
            ("Documents/wb_ad_cache", "微博开屏广告缓存", "Weibo Splash Ad Cache"),
            ("Library/Caches/wb_ad_cache", "微博开屏广告缓存", "Weibo Splash Ad Cache"),
            ("Documents/WBAdCache", "微博广告素材缓存", "Weibo Ad Asset Cache"),
            ("Library/Caches/WBAdCache", "微博广告素材缓存", "Weibo Ad Asset Cache"),
            ("Library/Caches/wbad_splash", "微博开屏素材", "Weibo Splash Assets")
        ],
        "com.sina.weibolite": [
            ("Documents/wb_ad_cache", "微博轻享版广告缓存", "Weibo Lite Ad Cache"),
            ("Library/Caches/wb_ad_cache", "微博轻享版广告缓存", "Weibo Lite Ad Cache"),
            ("Library/Caches/WBAdCache", "微博广告缓存", "Weibo Ad Cache")
        ],
        "com.zhihu.ios": [
            ("Library/Caches/ZHAdCache", "知乎开屏广告缓存", "Zhihu Splash Ad Cache"),
            ("Library/Caches/ZHSplashAd", "知乎开屏广告", "Zhihu Splash Ad"),
            ("Documents/ZHAdCache", "知乎广告缓存", "Zhihu Ad Cache"),
            ("Library/Caches/LaunchAdCache", "知乎启动广告缓存", "Zhihu Launch Ad Cache")
        ],
        "com.netease.cloudmusic": [
            ("Library/Caches/NEAdCache", "网易云开屏广告缓存", "NetEase Music Ad Cache"),
            ("Library/Caches/AdCache", "网易云广告缓存", "NetEase Ad Cache"),
            ("Documents/AdCache", "网易云广告缓存", "NetEase Ad Cache")
        ],
        "com.tencent.QQMusic": [
            ("Library/Caches/QMAdCache", "QQ音乐开屏广告缓存", "QQ Music Ad Cache"),
            ("Documents/QMAdCache", "QQ音乐广告缓存", "QQ Music Ad Cache"),
            ("Library/Caches/TADCache", "腾讯广告缓存 (TAD)", "Tencent Ad Cache (TAD)")
        ],
        "tv.danmaku.bilianime": [
            ("Library/Caches/SplashAd", "B站开屏广告缓存", "Bilibili Splash Ad"),
            ("Library/Caches/BiliSplashAd", "B站开屏广告", "Bilibili Splash Ad"),
            ("Documents/SplashAd", "B站开屏广告", "Bilibili Splash Ad")
        ],
        "com.bilibili.app.in": [
            ("Library/Caches/SplashAd", "B站国际版开屏广告", "Bilibili Intl Splash Ad")
        ],
        "com.xingin.discover": [
            ("Library/Caches/XYAdCache", "小红书广告缓存", "Rednote Ad Cache"),
            ("Library/Caches/XHSSplashAd", "小红书开屏广告", "Rednote Splash Ad")
        ],
        "com.taobao.taobao4iphone": [
            ("Documents/TBDocuments/bootImagebiz", "淘宝开屏启动配置 (bootImagebiz)", "Taobao Boot Splash Config (bootImagebiz)"),
            ("Documents/TBDocuments/bootImageDoc", "淘宝开屏启动缓存 (bootImageDoc)", "Taobao Boot Splash Assets (bootImageDoc)"),
            ("Library/Caches/TanxAd", "阿里妈妈 Tanx 广告", "Alimama Tanx Ad"),
            ("Library/Caches/TanxSDK", "阿里妈妈 Tanx SDK", "Alimama Tanx SDK"),
            ("Documents/SplashAd", "淘宝开屏广告", "Taobao Splash Ad")
        ],
        "com.taobao.fleamarket": [
            ("Library/Caches/TanxAd", "闲鱼 Tanx 广告缓存", "Idlefish Tanx Ad"),
            ("Library/Caches/SplashAd", "闲鱼开屏广告", "Idlefish Splash Ad")
        ],
        "com.jingdong.app.mall": [
            ("Library/Caches/JADYun", "京东直投广告 SDK", "JD JADYun Ad SDK"),
            ("Library/Caches/JDAdSDK", "京东广告 SDK", "JD Ad SDK")
        ],
        "com.meituan.imeituan": [
            ("Library/Caches/MTSplashAd", "美团开屏广告", "Meituan Splash Ad"),
            ("Library/Caches/SplashAd", "美团开屏广告缓存", "Meituan Splash Cache")
        ],
        "com.dianping.dpscope": [
            ("Library/Caches/DPSplashAd", "大众点评开屏广告", "Dianping Splash Ad"),
            ("Library/Caches/SplashAd", "大众点评广告缓存", "Dianping Splash Cache")
        ],
        "com.autonavi.amap": [
            ("Library/Caches/AmapSplashAd", "高德开屏广告", "Amap Splash Ad"),
            ("Library/Caches/SplashAd", "高德广告缓存", "Amap Splash Cache")
        ],
        "com.baidu.BaiduMobile": [
            ("Library/Caches/BaiduMobAd", "百度百青藤广告", "Baidu MobAd"),
            ("Library/Caches/BDAdCache", "百度开屏广告缓存", "Baidu Ad Cache")
        ],
        "com.baidu.tieba": [
            ("Library/Caches/BaiduMobAd", "贴吧百青藤广告", "Tieba BaiduMobAd"),
            ("Library/Caches/TBAdCache", "贴吧广告缓存", "Tieba Ad Cache")
        ],
        "com.baidu.netdisk": [
            ("Library/Caches/BaiduMobAd", "网盘百青藤广告", "Netdisk BaiduMobAd"),
            ("Library/Caches/BDSplashAd", "网盘开屏广告", "Netdisk Splash Ad")
        ],
        "com.gemd.iting": [
            ("Library/Caches/XMLYAdCache", "喜马拉雅广告缓存", "Ximalaya Ad Cache"),
            ("Documents/XMLYAdCache", "喜马拉雅广告缓存", "Ximalaya Ad Cache")
        ],
        "com.hupu.games": [
            ("Library/Caches/HupuAdCache", "虎扑开屏广告", "Hupu Ad Cache")
        ],
        "com.douban.frodo": [
            ("Library/Caches/DoubanAdCache", "豆瓣开屏广告", "Douban Ad Cache")
        ]
    ]

    // Critical guard: never touch or descend into iOS launch snapshots, WebKit, cookies, or user downloads
    private static let neverTouchOrDescend: Set<String> = [
        "splashboard",
        "webkit",
        "fscacheddata",
        "com.apple.nsurlsessiond",
        "cookies",
        "httpstorages",
        "preferences",
        "saved application state",
        "cloudkit",
        "snapshots",
        "flutter_assets",
        "downloads",
        "download",
        "uploads",
        "upload",
        "preload",
        "shaders",
        "shadercache",
        "metadata",
        "payload",
        "avatars",
        "database",
        "databases"
    ]

    // Curated lowercased folder names of mainstream iOS Splash & Ad SDKs
    private static let exactAdSDKMap: [String: (zh: String, en: String)] = [
        "ksadsdk": ("快手广告 SDK (KSAdSDK)", "Kwai Ad SDK (KSAdSDK)"),
        "ksadcache": ("快手广告缓存", "Kwai Ad Cache"),
        "ksad_cache": ("快手广告缓存", "Kwai Ad Cache"),
        "com.kwad.sdk": ("快手联盟 (Kwad)", "Kwai Ad SDK"),
        "kwadsdk": ("快手联盟 SDK", "Kwad SDK"),
        "buadsdk": ("穿山甲广告 (BUAdSDK)", "Pangle / CSJ (BUAdSDK)"),
        "csjadsdk": ("穿山甲广告 SDK", "CSJ Ad SDK"),
        "csjadcache": ("穿山甲广告缓存", "CSJ Ad Cache"),
        "pangle_sdk": ("穿山甲 Pangle SDK", "Pangle Ad SDK"),
        "panglesdk": ("穿山甲 Pangle SDK", "Pangle Ad SDK"),
        "bytedancead": ("字节广告缓存", "ByteDance Ad Cache"),
        "ttadsdk": ("字节穿山甲 (TTAdSDK)", "ByteDance TTAdSDK"),
        "pangolinad": ("穿山甲广告 (Pangolin)", "Pangolin Ad Cache"),
        "gromoread": ("GroMore 聚合广告", "GroMore Ad SDK"),
        "gdtmobsdk": ("腾讯优量汇 (GDTMobSDK)", "Tencent YLH (GDTMobSDK)"),
        "gdt_splash": ("优量汇开屏缓存", "GDT Splash Cache"),
        "gdtsplash": ("优量汇开屏缓存", "GDT Splash Cache"),
        "gdtadcache": ("优量汇广告缓存", "GDT Ad Cache"),
        "gdtnetcache": ("优量汇网络缓存", "GDT Net Cache"),
        "tadcache": ("腾讯广告缓存 (TADCache)", "Tencent Ad Cache (TAD)"),
        "tencentad": ("腾讯广告缓存", "Tencent Ad Cache"),
        "qq_ad_cache": ("腾讯广告缓存", "QQ Ad Cache"),
        "ylhadsdk": ("优量汇广告 SDK", "YLH Ad SDK"),
        "baidumobad": ("百度百青藤广告", "Baidu MobAd SDK"),
        "bd_ad_cache": ("百度广告缓存", "Baidu Ad Cache"),
        "baidusplashad": ("百度开屏广告", "Baidu Splash Ad"),
        "bdsplashad": ("开屏广告缓存 (BDSplashAd)", "Splash Ad Cache (BDSplashAd)"),
        "beizisdk": ("倍孜开屏广告 (BeiZi)", "BeiZi Ad SDK"),
        "beiziad": ("倍孜广告缓存 (BeiZi)", "BeiZi Ad Cache"),
        "octopusad": ("章鱼广告 (OctopusAd)", "Octopus Ad SDK"),
        "jadyun": ("京东直投广告 (JADYun)", "JD JADYun Ad SDK"),
        "jdadsdk": ("京东广告 SDK", "JD Ad SDK"),
        "sigmob": ("Sigmob 广告 SDK", "Sigmob Ad SDK"),
        "windadsdk": ("Sigmob / WindAd", "WindAd SDK"),
        "windad": ("WindAd 广告缓存", "WindAd Cache"),
        "anythinksdk": ("TopOn 聚合广告 (AnyThink)", "TopOn / AnyThink SDK"),
        "toponsdk": ("TopOn 聚合广告 SDK", "TopOn Ad SDK"),
        "tradplus": ("TradPlus 聚合广告", "TradPlus Ad SDK"),
        "mintegral": ("Mintegral 广告 SDK", "Mintegral Ad SDK"),
        "mtgadcache": ("Mintegral 广告缓存", "Mintegral Ad Cache"),
        "tanxad": ("阿里妈妈 Tanx 广告", "Alimama Tanx Ad"),
        "tanxsdk": ("阿里妈妈 Tanx SDK", "Alimama Tanx SDK"),
        "sakuraad": ("樱花广告 SDK", "SakuraAd SDK"),
        "ubixad": ("优比客思广告 (UbixAd)", "UbixAd SDK"),
        "qumengad": ("趣盟广告 (QuMeng)", "QuMeng Ad SDK"),
        "googlemobileads": ("Google Mobile Ads", "Google Mobile Ads"),
        "gadcache": ("Google AdMob 缓存", "Google AdMob Cache"),
        "unityads": ("Unity Ads 缓存", "Unity Ads Cache"),
        "unityadscache": ("Unity Ads 缓存", "Unity Ads Cache"),
        "vunglecache": ("Vungle 广告缓存", "Vungle Ad Cache"),
        "vungle_cache": ("Vungle 广告缓存", "Vungle Ad Cache"),
        "applovin": ("AppLovin 广告缓存", "AppLovin Ad Cache"),
        "chartboost": ("Chartboost 广告缓存", "Chartboost Ad Cache"),
        "inmobicache": ("InMobi 广告缓存", "InMobi Ad Cache"),
        "ironsource": ("ironSource 广告缓存", "ironSource Ad Cache"),
        "splashad": ("开屏广告缓存", "Splash Ad Cache"),
        "splashads": ("开屏广告缓存", "Splash Ads Cache"),
        "splashadcache": ("开屏广告缓存", "Splash Ad Cache"),
        "splash_ad": ("开屏广告缓存", "Splash Ad Cache"),
        "splash_ads": ("开屏广告缓存", "Splash Ads Cache"),
        "splashscreenad": ("开屏广告缓存", "Splash Screen Ad"),
        "launchad": ("启动开屏广告", "Launch Ad Cache"),
        "launchads": ("启动开屏广告", "Launch Ads Cache"),
        "launchadcache": ("启动广告缓存", "Launch Ad Cache"),
        "launch_ad": ("启动广告缓存", "Launch Ad Cache"),
        "xhlaunchadcache": ("XHLaunchAd 开屏广告", "XHLaunchAd Cache"),
        "xhlaunchad": ("XHLaunchAd 开屏广告", "XHLaunchAd Cache"),
        "jwlaunchad": ("JWLaunchAd 开屏广告", "JWLaunchAd Cache"),
        "openscreenad": ("开屏广告目录", "Open Screen Ad"),
        "open_screen_ad": ("开屏广告目录", "Open Screen Ad"),
        "adsplash": ("开屏广告目录", "Ad Splash Cache"),
        "adcache": ("应用内广告缓存", "App Ad Cache"),
        "adscache": ("应用内广告缓存", "App Ads Cache"),
        "ad_cache": ("应用内广告缓存", "App Ad Cache"),
        "ads_cache": ("应用内广告缓存", "App Ads Cache"),
        "advertisingcache": ("广告缓存目录", "Advertising Cache"),
        "startupad": ("启动广告缓存", "Startup Ad Cache"),
        "startupads": ("启动广告缓存", "Startup Ads Cache"),
        "bootad": ("开机广告缓存", "Boot Ad Cache"),
        "wb_ad_cache": ("微博开屏广告缓存", "Weibo Ad Cache"),
        "wbadcache": ("微博广告缓存", "Weibo Ad Cache"),
        "zhadcache": ("知乎广告缓存", "Zhihu Ad Cache"),
        "xyadcache": ("小红书广告缓存", "Rednote Ad Cache"),
        "qmadcache": ("QQ音乐广告缓存", "QQ Music Ad Cache"),
        "xmlyadcache": ("喜马拉雅广告缓存", "Ximalaya Ad Cache")
    ]


    // Curated lowercased single splash/ad config filenames
    private static let exactAdConfigFiles: [String: (zh: String, en: String)] = [
        "splash_ad.json": ("开屏广告配置 (JSON)", "Splash Ad Config (JSON)"),
        "splashad.json": ("开屏广告配置 (JSON)", "Splash Ad Config (JSON)"),
        "splash_ads.json": ("开屏广告配置 (JSON)", "Splash Ads Config (JSON)"),
        "splash_cache.json": ("开屏广告索引 (JSON)", "Splash Cache Index (JSON)"),
        "launch_ad.json": ("启动广告配置 (JSON)", "Launch Ad Config (JSON)"),
        "launchad.json": ("启动广告配置 (JSON)", "Launch Ad Config (JSON)"),
        "open_screen_ad.json": ("开屏广告配置 (JSON)", "Open Screen Ad Config (JSON)"),
        "ad_splash.json": ("开屏广告配置 (JSON)", "Ad Splash Config (JSON)"),
        "wb_splash_ad.json": ("微博开屏配置 (JSON)", "Weibo Splash Config (JSON)"),
        "splash_ad.plist": ("开屏广告配置 (Plist)", "Splash Ad Config (Plist)"),
        "splashad.plist": ("开屏广告配置 (Plist)", "Splash Ad Config (Plist)"),
        "launch_ad.plist": ("启动广告配置 (Plist)", "Launch Ad Config (Plist)"),
        "xhlaunchad.plist": ("XHLaunchAd 配置 (Plist)", "XHLaunchAd Config (Plist)"),
        "ad_splash.plist": ("开屏广告配置 (Plist)", "Ad Splash Config (Plist)"),
        "wb_ad_cache.plist": ("微博广告配置 (Plist)", "Weibo Ad Config (Plist)")
    ]

    /// LaunchHack 配置识别用：文件名是不是内置名单里的已知开屏
    /// 广告配置文件（那 15 个确切名字）。
    static func isExactAdConfigFile(name: String) -> Bool {
        exactAdConfigFiles[name.lowercased()] != nil
    }

    /// LaunchHack 配置识别用：相对路径是不是落在已知广告 SDK 目录
    /// 里面（云端规则目录，或名字能认出的广告文件夹）。
    static func isInKnownAdDirectory(relativePath: String) -> Bool {
        let lower = relativePath.lowercased()
        for group in thirdPartyCacheGroups {
            for directory in group.directories {
                let dir = directory.lowercased()
                if lower.hasPrefix(dir + "/") { return true }
            }
        }
        let components = relativePath.split(separator: "/").map(String.init)
        return components.dropLast().contains { classifyAdFolder(name: $0) != nil }
    }

    private static func classifyAdFolder(name: String) -> (zh: String, en: String)? {
        let lower = name.lowercased()
        if neverTouchOrDescend.contains(lower) { return nil }
        if let exact = exactAdSDKMap[lower] { return exact }
        let tokens = splitBoundaryTokens(name)
        guard tokens.contains("ad") || tokens.contains("ads") else { return nil }
        let modifiers: Set<String> = ["sdk", "splash", "launch", "cache", "banner", "interstitial", "mob"]
        guard tokens.contains(where: { modifiers.contains($0) }) else { return nil }
        return ("广告缓存目录 (\(name))", "Ad Cache (\(name))")
    }

    private static func splitBoundaryTokens(_ raw: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        let scalars = Array(raw.unicodeScalars)
        for i in scalars.indices {
            let scalar = scalars[i]
            if scalar == "_" || scalar == "-" || scalar == "." || scalar == " " {
                if !current.isEmpty { tokens.append(current.lowercased()); current.removeAll(keepingCapacity: true) }
                continue
            }
            let upper = scalar.value >= 65 && scalar.value <= 90
            if upper && !current.isEmpty {
                let previous = scalars[i - 1]
                let previousLower = previous.value >= 97 && previous.value <= 122
                let nextLower = i + 1 < scalars.count && scalars[i + 1].value >= 97 && scalars[i + 1].value <= 122
                if previousLower || nextLower {
                    tokens.append(current.lowercased())
                    current.removeAll(keepingCapacity: true)
                }
            }
            current.unicodeScalars.append(scalar)
        }
        if !current.isEmpty { tokens.append(current.lowercased()) }
        return tokens
    }

    private static func erosionMatchedDirectoryPaths(container: String, channel: Channel, ownerBundleID: String) -> [String] {
        var paths: [String] = []
        for spec in appSpecificAdPaths[ownerBundleID] ?? [] {
            if let item = try? channel.inspectItem(at: container + "/" + spec.relPath), item.isDirectory, !item.isSymlink {
                paths.append(spec.relPath)
            }
        }
        func walk(_ directory: String, relative: String, depth: Int) {
            guard depth <= 2,
                  let rootItem = channel.item(at: directory),
                  rootItem.isDirectory, !rootItem.isSymlink,
                  let items = try? channel.children(of: directory) else { return }
            for item in items where item.isDirectory && !item.isSymlink {
                let lower = item.name.lowercased()
                if lower.hasPrefix(".") || neverTouchOrDescend.contains(lower) { continue }
                let childRelative = relative + "/" + item.name
                if classifyAdFolder(name: item.name) != nil {
                    paths.append(childRelative)
                } else if depth < 2 {
                    walk(item.path, relative: childRelative, depth: depth + 1)
                }
            }
        }
        for root in ["Documents", "Library/Caches", "Library/Application Support", "tmp"] {
            walk(container + "/" + root, relative: root, depth: 0)
        }
        return Array(Set(paths))
    }

    private static func erosionCandidates(container: String, channel: Channel, ownerBundleID: String) -> [(FileItem, String, String)] {
        var result: [(FileItem, String, String)] = []
        var seen = Set<String>()

        // Per-app rules: only evaluate paths against their matching bundle ID.
        for spec in appSpecificAdPaths[ownerBundleID] ?? [] {
            let path = container + "/" + spec.relPath
            if channel.isDirectory(path) {
                for file in files(below: path, channel: channel, depth: 0, limit: 4000) where seen.insert(file.path).inserted {
                    result.append((file, "本地广告规则", spec.zh))
                }
            } else if let item = channel.item(at: path), !item.isDirectory, !item.isSymlink, seen.insert(item.path).inserted {
                result.append((item, "本地广告规则", spec.zh))
            }
        }

        // SDK/config rules: shallow scan only the standard app data roots.
        func walk(_ directory: String, depth: Int) {
            guard depth <= 2, let items = try? channel.children(of: directory) else { return }
            for item in items {
                if item.isSymlink { continue }
                let lower = item.name.lowercased()
                if neverTouchOrDescend.contains(lower) { continue }
                if item.isDirectory {
                    if let match = classifyAdFolder(name: item.name) {
                        for file in files(below: item.path, channel: channel, depth: 0, limit: 4000) where seen.insert(file.path).inserted {
                            result.append((file, "本地广告规则", match.zh))
                        }
                    } else if depth < 2 {
                        walk(item.path, depth: depth + 1)
                    }
                } else if let match = exactAdConfigFiles[lower], seen.insert(item.path).inserted {
                    result.append((item, "本地广告规则", match.zh))
                }
            }
        }
        for relative in ["Documents", "Library/Caches", "Library/Application Support", "tmp"] {
            walk(container + "/" + relative, depth: 0)
        }
        return result
    }

    // MARK: - Clear list

    /// 清单里只放真能处理的东西。SQLite 库（含 -wal/-shm/journal）会被应用
    /// 常驻打开，清零多半撞「暂时不可用」，本身也不是广告素材，守护补扫和
    /// 清零那一步本来就会跳过它们——以前是在清零时才挡，结果它们在清单里
    /// 看得见、点下去清不掉，还白占一条失败记录。改在出清单这一层就过滤。
    /// 内部可见（非 private）是为了让单元测试能直接断言口径（审查第 7 条）。
    static func isListableTarget(relativePath: String) -> Bool {
        !DatabaseFile.matches(relativePath: relativePath)
    }

    /// 扫一个应用的容器：软件自营只对百度网盘推导（传 splash），
    /// 第三方 SDK 分组对任何应用都一样适用（传该应用的归属信息即可）。
    static func targets(container: String, channel: Channel, splash: SplashResolution?,
                        ownerBundleID: String = dynamicSplashBundleID, ownerName: String = dynamicSplashDisplayName,
                        onVisit: (() -> Void)? = nil) -> [TargetFile] {
        guard !protectedBundleIDs.contains(ownerBundleID) else { return [] }
        var result: [TargetFile] = []
        var seen = Set<String>()

        func append(_ item: FileItem, group: String, note: String) {
            guard !item.isSymlink, !item.isDirectory, !seen.contains(item.path) else { return }
            let relative = relativePath(container: container, path: item.path)
            guard isListableTarget(relativePath: relative) else { return }
            seen.insert(item.path)
            result.append(TargetFile(path: item.path,
                                     relativePath: relative,
                                     group: group,
                                     note: note,
                                     size: item.size,
                                     isSmallConfig: group == "BeiZi" && item.size < 4096,
                                     bundleID: ownerBundleID,
                                     appName: ownerName))
        }

        if let splash, splash.exists, let item = channel.item(at: splash.path), !item.isDirectory, !item.isSymlink {
            append(item,
                   group: "软件自营",
                   note: "按广告记录动态推导")
        }

        for group in thirdPartyCacheGroups {
            for directory in group.directories {
                let root = container + "/" + directory
                for item in files(below: root, channel: channel, depth: 0, limit: 4000, onVisit: onVisit) {
                    append(item, group: group.group, note: item.size < 4096 ? "清单小文件" : "")
                }
            }
        }

        for (item, group, note) in erosionCandidates(container: container, channel: channel, ownerBundleID: ownerBundleID) {
            append(item, group: group, note: note)
        }

        // LaunchHack 用户确认的单文件规则，按宿主 App 与精确相对路径匹配。
        for rule in RulesStore.localCandidates(for: ownerBundleID) {
            let fullPath = container + "/" + rule.relativePath
            guard let item = channel.item(at: fullPath), !item.isDirectory, !item.isSymlink else { continue }
            append(item, group: "LaunchHack 本地规则", note: "用户确认的本地识别规则")
        }
        return result
    }

    /// 第 95 条：路径模板命中——单独一条路，不混进 targets()。
    /// 模板认的是长相，可能认错，所以命中文件只由扫描显式来取，进单独的
    /// 待确认清单；守护巡查、自动清理那些老调用方拿不到它们，不会误清。
    static func templateTargets(container: String, channel: Channel,
                                ownerBundleID: String, ownerName: String,
                                onVisit: (() -> Void)? = nil) -> [TargetFile] {
        guard !protectedBundleIDs.contains(ownerBundleID) else { return [] }
        // 写死目录已经覆盖的范围不重复报：实例目录等于某个写死目录、
        // 或落在它下面，都算已覆盖。
        let literalDirs = thirdPartyCacheGroups.flatMap { $0.directories }
        func coveredByLiteral(_ relative: String) -> Bool {
            literalDirs.contains { relative == $0 || relative.hasPrefix($0 + "/") }
        }
        var result: [TargetFile] = []
        var seen = Set<String>()
        for group in thirdPartyCacheGroups {
            for template in group.templates {
                for instance in matchTemplateDirectories(container: container, template: template, channel: channel) {
                    guard !coveredByLiteral(instance) else { continue }
                    let root = container + "/" + instance
                    for item in files(below: root, channel: channel, depth: 0, limit: 4000, onVisit: onVisit) {
                        guard !item.isSymlink, !item.isDirectory, seen.insert(item.path).inserted else { continue }
                        let relative = relativePath(container: container, path: item.path)
                        guard isListableTarget(relativePath: relative) else { continue }
                        result.append(TargetFile(path: item.path,
                                                 relativePath: relative,
                                                 group: group.group,
                                                 note: "模板命中，待确认",
                                                 size: item.size,
                                                 isSmallConfig: false,
                                                 bundleID: ownerBundleID,
                                                 appName: ownerName,
                                                 viaTemplate: true,
                                                 templateRoot: instance))
                    }
                }
            }
        }
        return result
    }

    /// 第 97 条：结构指纹命中——与模板并列的第三个单独入口，同样不混进
    /// targets()。指纹不认名字、只认目录的「长相」（文件数、总大小、图片
    /// 视频占比、扩展名占比），比模板更容易认错，所以命中照样只进待确认
    /// 清单，用户点确认才处理；守护巡查、自动清理走 targets()，拿不到。
    /// 写死目录已覆盖的、本轮模板已命中的目录不重复报。候选目录要逐个
    /// 整树统计，一个应用一轮最多看 200 个，超了截断，防扫描耗时失控。
    static func fingerprintTargets(container: String, channel: Channel,
                                   ownerBundleID: String, ownerName: String,
                                   excludingRoots: Set<String> = [],
                                   onVisit: (() -> Void)? = nil) -> [TargetFile] {
        guard !protectedBundleIDs.contains(ownerBundleID) else { return [] }
        let literalDirs = thirdPartyCacheGroups.flatMap { $0.directories }
        func coveredByLiteral(_ relative: String) -> Bool {
            literalDirs.contains { relative == $0 || relative.hasPrefix($0 + "/") }
        }
        var result: [TargetFile] = []
        var seen = Set<String>()
        var seenRoots = Set<String>()
        var candidatesChecked = 0
        let candidateLimit = 200
        fingerprintLoop: for group in thirdPartyCacheGroups {
            for fingerprint in group.fingerprints {
                for instance in matchTemplateDirectories(container: container, template: fingerprint.under, channel: channel) {
                    if seenRoots.contains(instance) { continue }
                    seenRoots.insert(instance)
                    guard !coveredByLiteral(instance), !excludingRoots.contains(instance) else { continue }
                    guard candidatesChecked < candidateLimit else { break fingerprintLoop }
                    candidatesChecked += 1
                    let root = container + "/" + instance
                    let items = files(below: root, channel: channel, depth: 0, limit: 4000, onVisit: onVisit)
                    guard !items.isEmpty, fingerprintMatches(fingerprint, items: items) else { continue }
                    for item in items {
                        guard !item.isSymlink, !item.isDirectory, seen.insert(item.path).inserted else { continue }
                        let relative = relativePath(container: container, path: item.path)
                        guard isListableTarget(relativePath: relative) else { continue }
                        result.append(TargetFile(path: item.path,
                                                 relativePath: relative,
                                                 group: group.group,
                                                 note: "指纹命中，待确认",
                                                 size: item.size,
                                                 isSmallConfig: false,
                                                 bundleID: ownerBundleID,
                                                 appName: ownerName,
                                                 viaTemplate: true,
                                                 viaFingerprint: true,
                                                 templateRoot: instance))
                    }
                }
            }
        }
        return result
    }

    /// 一条指纹的数值条件逐项核对：文件数、总大小落在区间内，
    /// 图片＋视频占比够线，指纹里列的每种扩展名占比都够线。
    private static func fingerprintMatches(_ fingerprint: RulesStore.Fingerprint, items: [FileItem]) -> Bool {
        let count = items.count
        if let minFiles = fingerprint.minFiles, count < minFiles { return false }
        if let maxFiles = fingerprint.maxFiles, count > maxFiles { return false }
        let totalSize = items.reduce(UInt64(0)) { $0 + $1.size }
        if let minSize = fingerprint.minTotalSize, totalSize < UInt64(clamping: minSize) { return false }
        if let maxSize = fingerprint.maxTotalSize, totalSize > UInt64(clamping: maxSize) { return false }
        if let mediaShare = fingerprint.mediaShare {
            let mediaCount = items.filter { $0.kind != .other }.count
            guard count > 0, Double(mediaCount) / Double(count) >= mediaShare else { return false }
        }
        if let extensions = fingerprint.extensions, !extensions.isEmpty {
            guard count > 0 else { return false }
            var extCounts: [String: Int] = [:]
            for item in items {
                let ext = (item.name as NSString).pathExtension.lowercased()
                if !ext.isEmpty { extCounts[ext, default: 0] += 1 }
            }
            for (ext, share) in extensions {
                guard Double(extCounts[ext] ?? 0) / Double(count) >= share else { return false }
            }
        }
        return true
    }

    // MARK: - 第 98 条：穿山甲开屏索引对号

    /// 穿山甲索引文件的固定布局（SDK 写死，照百度自营开屏把路径常量
    /// 写在本文件的先例，不进规则文件）。目录名带世代（com.csj.plist.v3、
    /// v4、com.csj.persistence 等），按枚举找，不写死版本号。
    static let csjIndexFileName = "CSJsplash_CN.plist"
    /// 真机上同族的另一个文件（无扩展名）：只有键名记录、没见过内容
    /// 样本，只作可选分支——同一套解包器试解，解出同样字段就用，
    /// 解不出安静跳过，不为它预设任何字段。
    static let csjPersistenceFileName = "CSJMaterialsMetaPersistence_CN"
    /// 索引文件实测 41–93 KB，4 MB 上限留足余量，超了放弃。
    static let csjIndexMaxBytes = 4 * 1024 * 1024

    /// 穿山甲那一组在规则里的名字（动态认：目录里带 csj/buadsdk 的
    /// 那一组；认不到就用「穿山甲」兜底）。
    private static var csjGroupName: String {
        thirdPartyCacheGroups.first { group in
            group.directories.contains { $0.lowercased().contains("csj") || $0.lowercased().contains("buadsdk") }
        }?.group ?? "穿山甲"
    }

    private static func csjIndexFilePaths(container: String, channel: Channel) -> [String] {
        let cachesRoot = container + "/Library/Caches"
        guard let children = try? channel.children(of: cachesRoot) else { return [] }
        var paths: [String] = []
        for child in children where child.isDirectory && !child.isSymlink {
            let lower = child.name.lowercased()
            guard lower.hasPrefix("com.csj.plist.") || lower == "com.csj.persistence"
                    || lower == "com.persistence" else { continue }
            paths.append(child.path + "/" + csjIndexFileName)
            paths.append(child.path + "/" + csjPersistenceFileName)
        }
        return paths.sorted()
    }

    /// 第 98 条：穿山甲索引命中——与模板/指纹并列的第四个单独入口，
    /// 同样不混进 targets()。做法是拿穿山甲存在本地的开屏广告记录
    /// （CSJsplash_CN.plist）逐个对号：记录里每条素材都有文件名哈希，
    /// 缓存目录里文件名（去后缀）恰好等于它的就是那条开屏的素材。
    /// 证据分档不齐（视频是对号铁证，图片个别对不上），所以命中照样
    /// 只进待确认清单，用户点确认才处理；守护巡查、自动清理走
    /// targets()，拿不到。索引文件没有、是空壳、被冻成 0 字节、解不开
    /// ——任何失败都当没这回事，返回空结果，扫描照走老路。
    static func csjIndexTargets(container: String, channel: Channel,
                                ownerBundleID: String, ownerName: String,
                                onVisit: (() -> Void)? = nil) -> [TargetFile] {
        guard !protectedBundleIDs.contains(ownerBundleID) else { return [] }
        // 1) 找到并解开索引，攒出素材清单（多份索引之间按素材去重）。
        var materials: [CSJIndexParser.Material] = []
        var seenMaterial = Set<String>()
        for path in csjIndexFilePaths(container: container, channel: channel) {
            guard let item = channel.item(at: path), !item.isDirectory, !item.isSymlink,
                  item.size > 0, item.size <= UInt64(csjIndexMaxBytes),
                  let data = try? channel.read(path, maxBytes: csjIndexMaxBytes),
                  let parsed = CSJIndexParser.parse(data: data) else { continue }
            for material in parsed.materials {
                guard let primary = material.candidateStems.first,
                      !seenMaterial.contains(primary) else { continue }
                seenMaterial.insert(primary)
                materials.append(material)
            }
        }
        guard !materials.isEmpty else { return [] }
        var byStem: [String: CSJIndexParser.Material] = [:]
        for material in materials {
            for stem in material.candidateStems where byStem[stem] == nil {
                byStem[stem] = material
            }
        }
        // 2) 对号：先看已知的几个落盘位置（穿山甲视频目录、专用图缓存、
        // 开屏图缓存、通用图缓存——通用缓存整目录不敢收，靠索引逐个
        // 点名正是这条的增量）。
        var result: [TargetFile] = []
        var seenPaths = Set<String>()
        var matched = Set<String>()
        func consider(_ item: FileItem) {
            guard !item.isSymlink, !item.isDirectory, !seenPaths.contains(item.path) else { return }
            guard isListableTarget(relativePath: relativePath(container: container, path: item.path)) else { return }
            let stem = (item.name as NSString).deletingPathExtension.lowercased()
            guard let material = byStem[stem], let primary = material.candidateStems.first else { return }
            seenPaths.insert(item.path)
            matched.insert(primary)
            result.append(indexTarget(item, material: material, container: container,
                                      ownerBundleID: ownerBundleID, ownerName: ownerName))
        }
        let landingDirs = ["Library/Caches/com.CSJAdSDK.bumedia",
                           "Library/Caches/com.hackemist.CSJSDImageCache/default",
                           "Library/Caches/cn_buadsdk_file_cache/bu_splash_cache",
                           splashCacheRoot]
        for relative in landingDirs {
            for item in files(below: container + "/" + relative, channel: channel, depth: 0, limit: 4000, onVisit: onVisit) {
                consider(item)
            }
        }
        // 3) 兜底：还有素材没对上时，整容器走一遍——文件名干恰好等于
        // 候选 MD5 的就是它（32 位哈希全名精确匹配，误撞概率可忽略）。
        if matched.count < materials.count,
           let walked = try? channel.walkFiles(at: container, limit: 20000,
                                               skipDirNames: neverTouchOrDescend,
                                               onVisit: { _ in onVisit?() }) {
            for item in walked { consider(item) }
        }
        return result
    }

    private static func indexTarget(_ item: FileItem, material: CSJIndexParser.Material,
                                    container: String, ownerBundleID: String, ownerName: String) -> TargetFile {
        let relative = relativePath(container: container, path: item.path)
        // 待确认卡按「应用＋目录」成组：索引命中就按文件所在目录成组。
        let root = (relative as NSString).deletingLastPathComponent
        // 文案口径：图片只写「索引对上」，不吹成铁证（个别图片的
        // image_key 与归档链接对不上，是已知先例）；有效期由
        // expire_seconds（绝对时刻）换算，过期了照样报、只标注。
        var note = "索引对上，待确认"
        if let expire = material.expire {
            if expire > Date() {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "zh_Hans_CN")
                formatter.dateFormat = "M月d日"
                note += "；穿山甲开屏还有效到 \(formatter.string(from: expire))"
            } else {
                note += "；这条广告记录已过期"
            }
        }
        return TargetFile(path: item.path,
                          relativePath: relative,
                          group: csjGroupName,
                          note: note,
                          size: item.size,
                          isSmallConfig: false,
                          bundleID: ownerBundleID,
                          appName: ownerName,
                          viaTemplate: true,
                          viaIndex: true,
                          templateRoot: root)
    }

    /// 沿模板逐段往下走：写死的段直接下探，* 段把当前层的子目录挨个试。
    /// 只在模板圈定的邻里里走，不全盘枚举，开销跟模板条数走。
    static func matchTemplateDirectories(container: String, template: String, channel: Channel) -> [String] {
        let segments = template.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var results: [String] = []
        func walk(_ relative: String, _ index: Int) {
            if index == segments.count {
                results.append(relative)
                return
            }
            let segment = segments[index]
            if segment == "*" {
                let full = relative.isEmpty ? container : container + "/" + relative
                guard let items = try? channel.children(of: full) else { return }
                for item in items where item.isDirectory && !item.isSymlink {
                    walk(relative.isEmpty ? item.name : relative + "/" + item.name, index + 1)
                }
            } else {
                let next = relative.isEmpty ? segment : relative + "/" + segment
                guard let item = channel.item(at: container + "/" + next),
                      item.isDirectory, !item.isSymlink else { return }
                walk(next, index + 1)
            }
        }
        walk("", 0)
        return results
    }

    private static func files(below directory: String, channel: Channel, depth: Int, limit: Int,
                              onVisit: (() -> Void)? = nil) -> [FileItem] {
        guard depth < 6,
              let rootItem = channel.item(at: directory),
              rootItem.isDirectory, !rootItem.isSymlink else { return [] }
        guard let items = try? channel.children(of: directory) else { return [] }
        var result: [FileItem] = []
        for item in items {
            onVisit?()
            if item.isSymlink { continue }
            if item.isDirectory {
                if neverTouchOrDescend.contains(item.name.lowercased()) { continue }
                result.append(contentsOf: files(below: item.path, channel: channel, depth: depth + 1, limit: limit, onVisit: onVisit))
            } else {
                result.append(item)
            }
            if result.count >= limit { break }
        }
        return result
    }

    // MARK: - JSON helpers

    private static func decodeJSON(_ value: Any) -> Any? {
        if let data = value as? Data {
            return (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
        }
        if let text = value as? String, let data = text.data(using: .utf8) {
            return (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
        }
        if value is [String: Any] || value is [Any] {
            return value
        }
        return nil
    }

    /// Every activity_message value in the record, collected in a fixed
    /// walk order (dictionary keys sorted, arrays in order) so repeated
    /// scans of the same record always see the same list.
    static func activityMessages(in object: Any) -> [Any] {
        var result: [Any] = []
        func walk(_ o: Any) {
            if let dictionary = o as? [String: Any] {
                for key in dictionary.keys.sorted() {
                    let value = dictionary[key]!
                    if key.lowercased().contains("activity_message") { result.append(value) }
                    walk(value)
                }
            } else if let array = o as? [Any] {
                for value in array { walk(value) }
            } else if let text = o as? String, let parsed = decodeJSON(text), !(parsed is String) {
                walk(parsed)
            }
        }
        walk(object)
        return result
    }

    /// Candidate URLs of one activity_message: URLs listed under
    /// content_url_list first (the splash image lives there), then every
    /// other URL in the message. Both lists keep a fixed order.
    static func candidateURLs(in message: Any) -> (primary: [String], secondary: [String]) {
        var primary: [String] = []
        var secondary: [String] = []
        func walk(_ o: Any, underContentList: Bool) {
            if let dictionary = o as? [String: Any] {
                for key in dictionary.keys.sorted() {
                    walk(dictionary[key]!, underContentList: underContentList || key.lowercased() == "content_url_list")
                }
            } else if let array = o as? [Any] {
                for value in array { walk(value, underContentList: underContentList) }
            } else if let text = o as? String {
                if let parsed = decodeJSON(text), !(parsed is String) {
                    walk(parsed, underContentList: underContentList)
                } else {
                    for url in allURLs(in: text) {
                        if underContentList {
                            if !primary.contains(url) { primary.append(url) }
                        } else if !secondary.contains(url) {
                            secondary.append(url)
                        }
                    }
                }
            }
        }
        walk(message, underContentList: false)
        secondary.removeAll { primary.contains($0) }
        return (primary, secondary)
    }

    static func allURLs(in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: "https?://[^\\s\"'<>\\\\]+") else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, options: [], range: range).compactMap { match in
            Range(match.range, in: text).map { String(text[$0]) }
        }
    }

    /// The cache file name is the MD5 of the URL exactly as stored in the
    /// record (percent-encoded spelling). The decoded spelling is tried
    /// too, in this fixed order.
    static func digests(for url: String) -> [String] {
        var result = [md5Hex(url)]
        if let decoded = url.removingPercentEncoding, decoded != url {
            result.append(md5Hex(decoded))
        }
        return result
    }

    static func md5Hex(_ text: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func cachedFile(root: String, md5: String, cached: [FileItem], channel: Channel) -> String? {
        for extensionName in ["png", "jpg", "jpeg", "webp", "gif", "mp4", ""] {
            let path = extensionName.isEmpty ? root + "/" + md5 : root + "/" + md5 + "." + extensionName
            if let item = channel.item(at: path), !item.isDirectory, !item.isSymlink { return path }
        }
        for item in cached where !item.isDirectory && !item.isSymlink {
            let stem = (item.name as NSString).deletingPathExtension.lowercased()
            if stem == md5 { return item.path }
        }
        return nil
    }
}
