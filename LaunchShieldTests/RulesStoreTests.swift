import XCTest
@testable import LaunchShield

/// 规则校验与模板匹配（审查第 7 条）：规则是从服务器下发的名单数据，
/// 落地前唯一的把关就是 RulesStore.isValid；模板匹配决定哪些目录会被
/// 当成广告目录。这两处改坏了没有真机回归很难发现，先补上断言。
/// 跑法：xcodebuild test -scheme LaunchShield（需要模拟器）。
final class RulesStoreTests: XCTestCase {

    private func group(directories: [String] = ["Library/ad"],
                         templates: [String]? = nil,
                         fingerprints: [RulesStore.Fingerprint]? = nil) -> RulesStore.Group {
        RulesStore.Group(name: "测试组", directories: directories,
                         templates: templates, fingerprints: fingerprints)
    }

    private func file(version: Int = 1,
                      displayVersion: String? = nil,
                      groups: [RulesStore.Group]? = nil,
                      keywords: [String] = ["splash"]) -> RulesStore.RulesFile {
        RulesStore.RulesFile(version: version, displayVersion: displayVersion,
                             groups: groups ?? [group()], keywords: keywords)
    }

    // MARK: - 规则校验

    func testBaselineRulesAreValid() {
        XCTAssertTrue(RulesStore.isValid(file()))
        XCTAssertTrue(RulesStore.isValid(file(displayVersion: "10.2")))
    }

    func testVersionMustBePositive() {
        XCTAssertFalse(RulesStore.isValid(file(version: 0)))
        XCTAssertFalse(RulesStore.isValid(file(version: -3)))
    }

    func testGroupsAndDirectoriesMustNotBeEmpty() {
        XCTAssertFalse(RulesStore.isValid(file(groups: [])))
        XCTAssertFalse(RulesStore.isValid(file(groups: [group(directories: [])])))
    }

    func testUnsafeDirectoriesAreRejected() {
        XCTAssertFalse(RulesStore.isValid(file(groups: [group(directories: ["../escape"])])))
        XCTAssertFalse(RulesStore.isValid(file(groups: [group(directories: ["Library/../escape"])])))
        XCTAssertFalse(RulesStore.isValid(file(groups: [group(directories: ["/Library/ad"])])))
        XCTAssertFalse(RulesStore.isValid(file(groups: [group(directories: ["Library//ad"])])))
        XCTAssertFalse(RulesStore.isValid(file(groups: [group(directories: ["Library\\ad"])])))
        XCTAssertFalse(RulesStore.isValid(file(groups: [group(directories: ["Library/./ad"])])))
        XCTAssertFalse(RulesStore.isValid(file(groups: [group(directories: [""])])))
    }

    func testDuplicateDirectoriesAreRejected() {
        XCTAssertFalse(RulesStore.isValid(file(groups: [group(directories: ["Library/ad", "Library/ad"])])))
    }

    func testEmptyKeywordAndDisplayVersionAreRejected() {
        XCTAssertFalse(RulesStore.isValid(file(keywords: [""])))
        XCTAssertFalse(RulesStore.isValid(file(displayVersion: "")))
    }

    // MARK: - 模板口径

    func testTemplateNeedsTwoLiteralSegmentsAndWholeSegmentStars() {
        // 只有一段写死的名字打底，不够。
        XCTAssertFalse(RulesStore.isValid(file(groups: [group(templates: ["Library/*"])])))
        XCTAssertFalse(RulesStore.isValid(file(groups: [group(templates: ["*/ad"])])))
        // 星号只能整段出现。
        XCTAssertFalse(RulesStore.isValid(file(groups: [group(templates: ["Library/a*/ad"])])))
        // 两段写死 + 一段星号，合规。
        XCTAssertTrue(RulesStore.isValid(file(groups: [group(templates: ["Library/*/ad"])])))
        XCTAssertTrue(RulesStore.isValid(file(groups: [group(templates: ["Library/*/*/ad"])])))
    }

    // MARK: - 指纹口径

    private func fingerprint(under: String = "Library/*/ad",
                             minFiles: Int? = nil, maxFiles: Int? = nil,
                             extensions: [String: Double]? = nil) -> RulesStore.Fingerprint {
        RulesStore.Fingerprint(under: under, minFiles: minFiles, maxFiles: maxFiles,
                               minTotalSize: nil, maxTotalSize: nil,
                               mediaShare: nil, extensions: extensions)
    }

    func testFingerprintNeedsANumericCondition() {
        XCTAssertFalse(RulesStore.isValid(file(groups: [group(fingerprints: [fingerprint()])])))
        XCTAssertTrue(RulesStore.isValid(file(groups: [group(fingerprints: [fingerprint(minFiles: 1)])])))
    }

    func testFingerprintRangesMustNotBeInverted() {
        XCTAssertFalse(RulesStore.isValid(file(groups: [group(fingerprints: [fingerprint(minFiles: 10, maxFiles: 3)])])))
    }

    func testFingerprintExtensionSharesAreBounded() {
        XCTAssertFalse(RulesStore.isValid(file(groups: [group(fingerprints: [fingerprint(extensions: ["jpg": 0.6, "png": 0.6])])])))
        XCTAssertFalse(RulesStore.isValid(file(groups: [group(fingerprints: [fingerprint(extensions: ["JPG": 0.5])])])))
        XCTAssertTrue(RulesStore.isValid(file(groups: [group(fingerprints: [fingerprint(extensions: ["jpg": 0.5, "png": 0.4])])])))
    }

    // MARK: - 模板匹配

    func testTemplateMatching() {
        XCTAssertTrue(RulesStore.templateMatches("Library/*/Cache", directory: "Library/abc/Cache"))
        XCTAssertTrue(RulesStore.templateMatches("a/b/c", directory: "a/b/c"))
        XCTAssertTrue(RulesStore.templateMatches("*/*/ad", directory: "x/y/ad"))
        XCTAssertTrue(RulesStore.templateMatches("Library/*", directory: "Library/x"))
        XCTAssertFalse(RulesStore.templateMatches("Library/*/Cache", directory: "Library/abc/Other"))
        XCTAssertFalse(RulesStore.templateMatches("Library/*/Cache", directory: "Library/Cache"))
        XCTAssertFalse(RulesStore.templateMatches("Library/*/Cache", directory: "Library/a/b/Cache"))
        XCTAssertFalse(RulesStore.templateMatches("Library/*/Cache", directory: "Other/abc/Cache"))
    }

    // MARK: - 清单口径

    /// 数据库文件不该进任何待处理清单：它们会被应用常驻打开，清零必然
    /// 撞「暂时不可用」，也不是广告素材。以前靠清零那一步再挡，结果清单
    /// 里看得见、点下去清不掉。这里把「出清单就过滤」钉住。
    func testDatabaseFilesAreNotListableTargets() {
        XCTAssertFalse(LocalADBlockRule.isListableTarget(relativePath: "Library/Caches/ad/Tracker.db"))
        XCTAssertFalse(LocalADBlockRule.isListableTarget(relativePath: "Library/Caches/ad/index.sqlite"))
        XCTAssertFalse(LocalADBlockRule.isListableTarget(relativePath: "Library/Caches/ad/index.sqlite3"))
        XCTAssertFalse(LocalADBlockRule.isListableTarget(relativePath: "Library/Caches/ad/Tracker.db-wal"))
        XCTAssertFalse(LocalADBlockRule.isListableTarget(relativePath: "Library/Caches/ad/Tracker.db-shm"))
        XCTAssertFalse(LocalADBlockRule.isListableTarget(relativePath: "Library/Caches/ad/Tracker.DB-JOURNAL"))
    }

    /// 广告素材本身照旧进清单，别把过滤写成误杀。
    func testMediaAndConfigFilesAreStillListable() {
        XCTAssertTrue(LocalADBlockRule.isListableTarget(relativePath: "Library/Caches/ad/splash.png"))
        XCTAssertTrue(LocalADBlockRule.isListableTarget(relativePath: "Library/Caches/ad/splash.mp4"))
        XCTAssertTrue(LocalADBlockRule.isListableTarget(relativePath: "Library/Caches/ad/splash_ad.json"))
        XCTAssertTrue(LocalADBlockRule.isListableTarget(relativePath: "Library/Caches/csj/CSJsplash_CN.plist"))
    }
}

/// LaunchHack 广告配置文件识别：信号门槛决定纯应用设置进不进
/// 候选卡片，空 payload 决定清完留什么。两处都钉住断言。
final class LaunchHackConfigTests: XCTestCase {

    func testSplashConfigWithAdKeysAndMaterialURLIsCandidate() {
        let json = Data(#"{"splash_ad":{"image_url":"https://example.com/a.jpg","click_url":"https://example.com/"}}"#.utf8)
        let result = LaunchHackContentAnalyzer.assessConfig(
            relativePath: "Library/Caches/AdSDK/splash_config.json",
            data: json, inKnownAdDirectory: false)
        XCTAssertNotNil(result)
        XCTAssertTrue(result?.signals.contains("文件名含 splash") ?? false)
        XCTAssertTrue(result?.signals.contains("含广告素材 URL") ?? false)
        // 键名结构只含键名，值一律打码，原文 URL 不能漏出来。
        XCTAssertTrue(result?.keyStructure.contains("image_url") ?? false)
        XCTAssertFalse(result?.keyStructure.contains("example.com") ?? true)
    }

    func testPlainAppSettingsAreNotCandidates() {
        let json = Data(#"{"theme":"dark","language":"zh","fontSize":14}"#.utf8)
        XCTAssertNil(LaunchHackContentAnalyzer.assessConfig(
            relativePath: "Documents/settings.json",
            data: json, inKnownAdDirectory: false))
    }

    func testFilenameAloneIsNotEnough() {
        let json = Data(#"{"enabled":true}"#.utf8)
        XCTAssertNil(LaunchHackContentAnalyzer.assessConfig(
            relativePath: "Documents/splash.json",
            data: json, inKnownAdDirectory: false))
    }

    func testExactKnownConfigNameIsCandidate() {
        let json = Data(#"{"enabled":true}"#.utf8)
        XCTAssertNotNil(LaunchHackContentAnalyzer.assessConfig(
            relativePath: "Documents/splash_ad.json",
            data: json, inKnownAdDirectory: false))
    }

    func testUnparseableConfigIsSkipped() {
        XCTAssertNil(LaunchHackContentAnalyzer.assessConfig(
            relativePath: "Documents/splash_ad.json",
            data: Data("not json".utf8), inKnownAdDirectory: false))
    }

    func testEmptyPayloadsAreValidDocuments() {
        XCTAssertEqual(EmptyConfigPayload.data(for: "a/b.json"), Data("{}".utf8))
        let plist = EmptyConfigPayload.data(for: "a/b.plist")
        XCTAssertNotNil(plist)
        let parsed = plist.flatMap {
            try? PropertyListSerialization.propertyList(from: $0, options: [], format: nil)
        }
        XCTAssertTrue((parsed as? [String: Any])?.isEmpty ?? false)
        XCTAssertNil(EmptyConfigPayload.data(for: "a/b.png"))
    }
}
