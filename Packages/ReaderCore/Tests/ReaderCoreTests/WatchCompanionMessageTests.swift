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
        XCTAssertTrue(WatchCommand.playTTS.needsReaderAction(playbackRequested: false))
        XCTAssertFalse(WatchCommand.playTTS.needsReaderAction(playbackRequested: true))
        XCTAssertFalse(WatchCommand.pauseTTS.needsReaderAction(playbackRequested: false))
        XCTAssertTrue(WatchCommand.pauseTTS.needsReaderAction(playbackRequested: true))
    }

    func testPublicProgressReplyRoundTrips() throws {
        let snapshot = WatchProgressSnapshot(status: .init(hasActiveReader: true, title: "Public", progress: 2, isSpeaking: true))
        let message = WatchCompanionMessage.progress(snapshot, outcome: .performed)
        XCTAssertEqual(try WatchCompanionMessage(data: message.encode()), message)
        XCTAssertEqual(snapshot.progress, 1)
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
