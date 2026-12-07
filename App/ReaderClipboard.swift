import Foundation
import UIKit
import UniformTypeIdentifiers

@MainActor
enum ReaderClipboard {
    static func copy(_ text: String, isSensitive: Bool, expiration: TimeInterval = 60) {
        if isSensitive {
            UIPasteboard.general.setItems(
                [[UTType.utf8PlainText.identifier: text]],
                options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(expiration)]
            )
        } else {
            UIPasteboard.general.string = text
        }
    }
}
