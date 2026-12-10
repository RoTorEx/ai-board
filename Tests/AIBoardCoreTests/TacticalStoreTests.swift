@testable import AIBoardCore
import Foundation
import XCTest

final class TacticalStoreTests: XCTestCase {
    func testTacticalCRUDHierarchyAndArchive() throws {
        let tmp = FileManager.default.temporaryDirectory.appending(path: "aiboard-tactical-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = TacticalStore(paths: AIBoardPaths(home: tmp))

        var biz = TacticalUpsertRequest()
        biz.id = "BIZ-1"
        biz.title = "Native macOS Platform"
        biz.level = .business
        biz.project = "platform"
        _ = try store.save(biz, creating: true)

        var feat = TacticalUpsertRequest()
        feat.title = "Swift AI Board"
        feat.project = "ai-board"
        feat.parentID = "BIZ-1"
        feat.status = .ready
        feat.priority = 1
        feat.owner = "codex"
        feat.next = ["Verify swift test"]
        let savedFeat = try store.save(feat, creating: true)
        XCTAssertEqual(savedFeat.id, "B-01")

        let next = try store.nextItem(project: "ai-board", owner: "codex")
        XCTAssertTrue(next.contains("B-01"))

        var doneReq = TacticalUpsertRequest()
        doneReq.id = "B-01"
        doneReq.status = .verified
        doneReq.evidence = ["swift test passes"]
        let verified = try store.save(doneReq, creating: false, actionOverride: "verified")
        XCTAssertEqual(verified.status, .verified)
        XCTAssertNotNil(verified.completedAt)

        let show = try store.render(zoom: "item", itemID: "B-01")
        XCTAssertTrue(show.contains("swift test passes"))

        let archived = try store.archive(ids: ["B-01"], project: nil, before: nil)
        XCTAssertEqual(archived, ["B-01"])
    }
}
