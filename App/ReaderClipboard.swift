import Foundation
import UIKit
import UniformTypeIdentifiers

@MainActor
enum ReaderClipboard {
    static func copyLocal(_ text: String, expiringAfter expiration: TimeInterval?) {
        var options: [UIPasteboard.OptionsKey: Any] = [.localOnly: true]
        if let expiration {
            options[.expirationDate] = Date().addingTimeInterval(expiration)
        }
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: text]], options: options)
    }

    static func copy(_ text: String, isSensitive: Bool, expiration: TimeInterval = 60) {
        if isSensitive {
            copyLocal(text, expiringAfter: expiration)
        } else {
            UIPasteboard.general.string = text
        }
    }
}
