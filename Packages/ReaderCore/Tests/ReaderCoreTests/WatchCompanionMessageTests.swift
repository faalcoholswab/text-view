import Foundation
import XCTest
@testable import ReaderCore

final class WatchCompanionMessageTests: XCTestCase {
    func testCommandsSurvivePropertyListRoundTripAndRouteToReader() throws {
        let cases: [(WatchCommand, ReaderRemoteCommand?)] = [
            (.previousPage, .previousPage), (.nextPage, .nextPage), (.addBookmark, .addBookmark),
            (.playTTS, .toggleTTS), (.pauseTTS, .toggleTTS), (.requestProgress, nil),
        ]
        for (command, expected) in cases {
            let message = WatchCompanionMessage.command(command)
            let data = try PropertyListSerialization.data(fromPropertyList: message.dictionary(), format: .binary, options: 0)
            let dictionary = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            XCTAssertEqual(try WatchCompanionMessage(dictionary: dictionary), message)
            XCTAssertEqual(command.readerCommand, expected)
        }
    }

    func testTTSCommandsFollowPlaybackIntentIncludingPreparation() {
        let status = ReaderRemoteStatus(hasActiveReader: true, isSpeaking: false)
        XCTAssertEqual(WatchCommandRouter.route(.playTTS, status: status, playbackRequested: false), .perform(.toggleTTS))
        XCTAssertEqual(WatchCommandRouter.route(.playTTS, status: status, playbackRequested: true), .respond(.performed))
        XCTAssertEqual(WatchCommandRouter.route(.pauseTTS, status: status, playbackRequested: false), .respond(.performed))
        XCTAssertEqual(WatchCommandRouter.route(.pauseTTS, status: status, playbackRequested: true), .perform(.toggleTTS))
        XCTAssertEqual(WatchCommandRouter.route(.playTTS, status: status, playbackRequested: nil), .respond(.unavailable))
    }

    func testWatchCommandsCannotActOnAnIdleOrPrivateReader() {
        let privateStatus = ReaderRemoteStatus(hasActiveReader: true, isSecretVault: true, title: "Secret")
        for status in [.idle, privateStatus] {
            XCTAssertEqual(WatchCommandRouter.route(.nextPage, status: status, playbackRequested: true), .respond(.noActiveReader))
            XCTAssertEqual(WatchCommandRouter.route(.requestProgress, status: status, playbackRequested: true), .snapshotOnly)
        }
        XCTAssertEqual(
            WatchCommandRouter.route(.addBookmark, status: .init(hasActiveReader: true), playbackRequested: nil),
            .perform(.addBookmark)
        )
    }

    func testNewerApplicationContextWinsOverLateReplyWithoutDroppingItsOutcome() throws {
        var arbiter = WatchSnapshotArbiter()
        let sentAt = arbiter.contextEpoch
        var visible = WatchProgressSnapshot(status: .init(hasActiveReader: true, title: "Open book"))
        arbiter.receivedContext()
        visible = WatchProgressSnapshot(status: .idle)
        let reply = try WatchCompanionMessage(data: Data("""
        {"version":1,"progress":{"hasActiveReader":true,"title":"Open book"},"outcome":"unavailable"}
        """.utf8))
        guard case let .progress(progress, outcome) = reply else { return XCTFail("Expected a reply") }
        if arbiter.acceptsReply(sentAt: sentAt) { visible = progress }
        XCTAssertFalse(visible.hasActiveReader)
        XCTAssertEqual(outcome, .unavailable)
        XCTAssertTrue(arbiter.acceptsReply(sentAt: arbiter.contextEpoch))
    }

    func testProgressRefreshesDuringASendCoalesceAndCanQueueAgain() {
        var arbiter = WatchSnapshotArbiter()
        XCTAssertFalse(arbiter.takeQueuedProgressRefresh())
        arbiter.queueProgressRefresh()
        arbiter.queueProgressRefresh()
        XCTAssertTrue(arbiter.takeQueuedProgressRefresh())
        XCTAssertFalse(arbiter.takeQueuedProgressRefresh())
        arbiter.queueProgressRefresh()
        XCTAssertTrue(arbiter.takeQueuedProgressRefresh())
    }

    func testPrivateNowPlayingHidesBookAndSectionButKeepsLocalCommandsAvailable() {
        let hidden = NowPlayingMetadata.make(bookTitle: "Book", sectionTitle: "Section", privateTitle: "Private", isPrivate: true)
        XCTAssertEqual(hidden.title, "Private")
        XCTAssertNil(hidden.albumTitle)
        let visible = NowPlayingMetadata.make(bookTitle: "Book", sectionTitle: "Section", privateTitle: "Private", isPrivate: false)
        XCTAssertEqual(visible.title, "Section")
        XCTAssertEqual(visible.albumTitle, "Book")
        let untitled = NowPlayingMetadata.make(bookTitle: "Book", sectionTitle: "", privateTitle: "Private", isPrivate: false)
        XCTAssertEqual(untitled.title, "Book")
        XCTAssertTrue(ReaderCommandPolicy.allows(isExternalRemote: false, isRedacted: true))
        XCTAssertTrue(ReaderCommandPolicy.allows(isExternalRemote: true, isRedacted: false))
        XCTAssertFalse(ReaderCommandPolicy.allows(isExternalRemote: true, isRedacted: true))
    }

    func testPublicProgressReplyRoundTrips() throws {
        let snapshot = WatchProgressSnapshot(status: .init(hasActiveReader: true, title: "Public", progress: 2, isSpeaking: true))
        let message = WatchCompanionMessage.progress(snapshot, outcome: .performed)
        XCTAssertEqual(try WatchCompanionMessage(data: message.encode()), message)
        XCTAssertEqual(snapshot.progress, 1)
    }

    func testPhoneAcceptsExistingWatchV1CommandAndReturnsReadableOutcome() throws {
        let command = Data(#"{"version":1,"command":"requestProgress"}"#.utf8)
        XCTAssertEqual(try WatchCompanionMessage(dictionary: ["textview.watch": command]), .command(.requestProgress))
        let response = WatchCompanionMessage.progress(.init(status: .idle), outcome: .noActiveReader)
        let data = try XCTUnwrap(response.dictionary()["textview.watch"] as? Data)
        let packet = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(packet["version"] as? Int, 1)
        XCTAssertEqual(packet["outcome"] as? String, "noActiveReader")
        XCTAssertEqual((packet["progress"] as? [String: Any])?["hasActiveReader"] as? Bool, false)
    }

    func testVaultProgressIsIndistinguishableFromIdleOnWireAndOnDecode() throws {
        let idle = WatchProgressSnapshot(status: .idle)
        let vault = WatchProgressSnapshot(status: .init(
            hasActiveReader: true, isSecretVault: true, title: "Hidden", progress: 0.9, isSpeaking: true
        ))
        XCTAssertEqual(vault, idle)
        let injected = Data("""
        {"version":1,"progress":{"hasActiveReader":true,"isRedacted":true,"title":"Hidden","progress":0.9,"isSpeaking":true}}
        """.utf8)
        XCTAssertEqual(try WatchCompanionMessage(data: injected), .progress(idle))
    }

    func testMalformedOrUnsupportedMessagesAreRejected() {
        XCTAssertThrowsError(try WatchCompanionMessage(dictionary: ["textview.watch": "nextPage"]))
        XCTAssertThrowsError(try WatchCompanionMessage(data: Data(#"{"version":2,"command":"nextPage"}"#.utf8)))
        XCTAssertThrowsError(try WatchCompanionMessage(data: Data(#"{"version":1,"command":"nextPage","progress":{"hasActiveReader":false}}"#.utf8)))
    }
}
