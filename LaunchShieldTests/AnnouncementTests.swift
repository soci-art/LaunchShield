import XCTest
@testable import LaunchShield

/// 公告解析（审查第 7 条）：公告写在发行说明的【公告】…【/公告】一段里，
/// 解析口径（行尾归一、首行是标题、标记行容忍空白）是 2026-11-20
/// 踩过坑后定下来的，断言把这几条钉住。
final class AnnouncementTests: XCTestCase {

    func testParsesTitleAndBody() {
        let notes = """
        LaunchShield 0.3.7 预发行（Nightly）
        构建号：10

        【公告】
        本周规则更新说明
        第一行正文
        第二行正文
        【/公告】

        - 其他更新条目
        """
        let announcement = Announcement.parse(notes: notes, version: "0.3.7", date: "2026-12-03")
        XCTAssertEqual(announcement?.title, "本周规则更新说明")
        XCTAssertEqual(announcement?.body, "第一行正文\n第二行正文")
        XCTAssertEqual(announcement?.version, "0.3.7")
        XCTAssertEqual(announcement?.date, "2026-12-03")
    }

    func testNoMarkersMeansNoAnnouncement() {
        XCTAssertNil(Announcement.parse(notes: "普通发行说明\n没有公告段", version: "0.3.7", date: "2026-12-03"))
    }

    func testCRLFLineEndingsAreNormalized() {
        let notes = "标题行\r\n\r\n【公告】\r\n公告标题\r\n正文\r\n【/公告】\r\n"
        let announcement = Announcement.parse(notes: notes, version: "0.3.7", date: "2026-12-03")
        XCTAssertEqual(announcement?.title, "公告标题")
        XCTAssertEqual(announcement?.body, "正文")
    }

    func testEmptyAnnouncementBlockIsIgnored() {
        XCTAssertNil(Announcement.parse(notes: "【公告】\n【/公告】", version: "0.3.7", date: "2026-12-03"))
        XCTAssertNil(Announcement.parse(notes: "\n\n\n", version: "0.3.7", date: "2026-12-03"))
    }

    func testContentAfterEndMarkerIsExcluded() {
        let notes = "前言\n【公告】\n标题\n【/公告】\n这行不属于公告\n"
        let announcement = Announcement.parse(notes: notes, version: "0.3.7", date: "2026-12-03")
        XCTAssertEqual(announcement?.title, "标题")
        XCTAssertEqual(announcement?.body, "")
    }

    func testStampIsStableAndContentSensitive() {
        let notes = "\n【公告】\n标题\n正文\n【/公告】\n"
        let a = Announcement.parse(notes: notes, version: "0.3.7", date: "2026-12-03")
        let b = Announcement.parse(notes: notes, version: "0.3.7", date: "2026-12-04")
        XCTAssertEqual(a?.stamp, b?.stamp, "同一条公告换一天取回，身份标记不能变")
        let c = Announcement.parse(notes: "\n【公告】\n另一个标题\n正文\n【/公告】\n", version: "0.3.7", date: "2026-12-03")
        XCTAssertNotEqual(a?.stamp, c?.stamp)
    }
}
