import XCTest
@testable import LaunchShield

/// 版本号比较（审查第 7 条）：强制更新锁和检测更新都靠它判新旧，
/// 判反了不是锁错人就是漏更新。口径：按点分段逐段比数字，
/// 缺段算 0，相等不算更新。
final class VersionCompareTests: XCTestCase {

    func testNewerVersions() {
        XCTAssertTrue(AppState.isVersion("0.3.7", newerThan: "0.3.5"))
        XCTAssertTrue(AppState.isVersion("0.4", newerThan: "0.3.9"))
        XCTAssertTrue(AppState.isVersion("0.3.10", newerThan: "0.3.9"), "逐段比数字，不是比字符串")
        XCTAssertTrue(AppState.isVersion("2", newerThan: "1.9.9"))
        XCTAssertTrue(AppState.isVersion("1.0.1", newerThan: "1.0"))
    }

    func testOlderOrEqualVersionsAreNotNewer() {
        XCTAssertFalse(AppState.isVersion("0.3.5", newerThan: "0.3.7"))
        XCTAssertFalse(AppState.isVersion("0.3.5", newerThan: "0.3.5"))
        XCTAssertFalse(AppState.isVersion("1.0.0", newerThan: "1.0"), "缺段算 0，1.0.0 与 1.0 相等")
        XCTAssertFalse(AppState.isVersion("0.3", newerThan: "0.3.1"))
    }
}
