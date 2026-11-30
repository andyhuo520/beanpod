import Foundation
import XCTest

final class PersonInteractionRulesTests: XCTestCase {
    func testRenameWritebackDecision() {
        XCTAssertEqual(PersonInteractionRules.renameAction(status: .pending, isMe: false, hasPerson: true), .writePerson)
        XCTAssertEqual(PersonInteractionRules.renameAction(status: .confirmed, isMe: false, hasPerson: true), .writePerson)
        XCTAssertEqual(PersonInteractionRules.renameAction(status: .confirmed, isMe: true, hasPerson: true), .myVoiceHint)
        XCTAssertEqual(PersonInteractionRules.renameAction(status: nil, isMe: false, hasPerson: false), .localOnly)
        XCTAssertEqual(PersonInteractionRules.renameAction(status: .ignored, isMe: false, hasPerson: true), .localOnly)
    }

    func testClaimAsMeDecision() {
        let me = UUID()
        XCTAssertEqual(PersonInteractionRules.claimAction(meID: me, dbReady: true, isPending: true), .mergeInto(me))
        XCTAssertEqual(PersonInteractionRules.claimAction(meID: nil, dbReady: true, isPending: true), .createMeThenMerge)
        XCTAssertEqual(PersonInteractionRules.claimAction(meID: me, dbReady: false, isPending: true), .unavailable)
        XCTAssertEqual(PersonInteractionRules.claimAction(meID: me, dbReady: true, isPending: false), .unavailable)
    }

    func testAvatarKeyRulesAndOrphanCleanup() {
        let id = UUID()
        XCTAssertEqual(AvatarKeyRules.presetIndex(for: id), AvatarKeyRules.presetIndex(for: id))
        XCTAssertTrue((1...12).contains(AvatarKeyRules.presetIndex(for: id)))
        XCTAssertEqual(AvatarKeyRules.managedFileName("file:abc.jpg"), "abc.jpg")
        XCTAssertNil(AvatarKeyRules.managedFileName("preset:03"))
        XCTAssertTrue(AvatarKeyRules.isOrphan("abc.jpg", keys: ["", "preset:04"], mergePayloads: []))
        XCTAssertFalse(AvatarKeyRules.isOrphan("abc.jpg", keys: ["file:abc.jpg"], mergePayloads: []))
        XCTAssertFalse(AvatarKeyRules.isOrphan("abc.jpg", keys: [], mergePayloads: ["{\"primaryOldAvatarKey\":\"file:abc.jpg\"}"]))
    }
}
