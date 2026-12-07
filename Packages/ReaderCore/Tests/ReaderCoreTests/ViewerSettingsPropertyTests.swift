import Foundation
import ReaderCore
import XCTest

final class ViewerSettingsPropertyTests: XCTestCase {
    func testSparseLayersComposeWithoutLosingSiblingsAndKeepSharedEditsGlobal() throws {
        try readerPropertyCases(seed: 0x51de_71a0, count: 24) { random, _ in
            let font = Double(random.int(14...21)), margin = Double(random.int(14...36))
            let newFont = Double(random.int(22...32)), newMargin = Double(random.int(37...60))
            var defaults = ViewerSettings(text: .init(fontSize: font, horizontalMargin: margin))
            var group = defaults
            group.text.fontSize = newFont
            group.text.customFontName = "Font\(random.int(1...8))"
            var book = group
            book.text.horizontalMargin = newMargin
            book.text.customFontName = nil
            let groupLayer = try readerPropertyReload(ViewerSettingsOverride(capturing: group, over: defaults))
            let bookLayer = try readerPropertyReload(ViewerSettingsOverride(capturing: book, over: group))
            let scope: ViewerSettingsScope = random.int(0...1) == 0 ? .series("series") : .folder(readerPropertyID(2))
            var resolution = ViewerSettingsResolution(defaults: defaults, layers: [
                .init(scope: scope, override: groupLayer), .init(scope: .book(readerPropertyID(1)), override: bookLayer),
            ])
            try requireReaderProperty(resolution.effective == book && resolution.inherited == group, "precedence and explicit nil")
            try requireReaderProperty(groupLayer.merging(bookLayer).applied(to: defaults) == book, "composed patch lost siblings")
            var edited = resolution.effective
            edited.text.fontSize = font
            edited.reader.keepScreenAwake.toggle()
            resolution.apply(edited)
            try requireReaderProperty(resolution.effective == edited
                                      && resolution.defaults.reader.keepScreenAwake == edited.reader.keepScreenAwake
                                      && resolution.inherited.text.fontSize == newFont,
                                      "book typography and globally shared behavior should write to different scopes")
            defaults = resolution.defaults
            defaults.text.fontSize = newFont + 1
            defaults.text.wordSpacing = 0.25
            resolution.defaults = defaults
            edited.text.wordSpacing = 0.25
            try requireReaderProperty(resolution.effective == edited,
                                      "explicit font must stay fixed while unrelated defaults flow through")
            var widened = resolution
            widened.removeEditedLayer(keepingChanges: true)
            try requireReaderProperty(widened.effective == edited, "moving edits to the broader layer changed the view")
            var discarded = resolution
            discarded.removeEditedLayer(keepingChanges: false)
            try requireReaderProperty(discarded.effective == resolution.inherited, "dropping edit did not restore inheritance")
            resolution.promoteEditedLayerToDefaults()
            try requireReaderProperty(resolution.effective == edited && resolution.defaults.text == edited.text,
                                      "promoting the active look changed it")
        }
    }

    func testSeriesRenamePreservesPendingEditsOnlyForAnUnambiguousLiveScope() throws {
        try readerPropertyCases(seed: 0xbb36_d0d4, count: 140) { random, _ in
            typealias Placement = ViewerSettingsLayerLifecycle.BookPlacement
            let from = ViewerSettingsScope.series("old").storageKey
            let to = ViewerSettingsScope.series("new").storageKey
            let split = ViewerSettingsScope.series("split").storageKey
            let folderID = readerPropertyID(100)
            let folder = ViewerSettingsScope.folder(folderID).storageKey
            let members = (1...random.int(2...8)).map(readerPropertyID)
            let placements: [Placement] = members.compactMap { id in
                let choices: [String?] = [" ＯＬＤ ", " New ", "n e w", "Split", "", nil]
                let choice = choices[random.int(0...5)]
                if choice == nil { return nil }
                return Placement(bookID: id, seriesTitle: choice, folderID: folderID)
            }
            let expectedMiddle = placements.map {
                $0.seriesTitle == " ＯＬＤ " ? from : $0.seriesTitle == "Split" ? split : $0.seriesTitle == "" ? folder : to
            }
            let occupied = random.int(0...1) == 0
            let saved = occupied ? [from: Set(members), to: [readerPropertyID(101)]] : [from: Set(members)]
            let plan = ViewerSettingsLayerLifecycle.plan(layers: saved, books: random.shuffled(placements))
            let remains = expectedMiddle.contains(from)
            let target = Set(expectedMiddle).count == 1 && !expectedMiddle.contains(folder)
                ? expectedMiddle.first : nil
            let move = !remains && target != nil && saved[target!] == nil ? target : nil
            try requireReaderProperty(plan.moves[from] == move
                                      && plan.removals.contains(from) == (!remains && move == nil),
                                      "placements=\(placements) destination occupied=\(occupied)")
            let defaults = ViewerSettings()
            var before = defaults, newer = defaults
            before.text.fontSize = 23
            newer.text.fontSize = 31
            let oldEdit = ViewerSettingsOverride(capturing: before, over: defaults)
            let newEdit = ViewerSettingsOverride(capturing: newer, over: defaults)
            let live = Set(expectedMiddle).union(placements.map { ViewerSettingsScope.book($0.bookID).storageKey })
            try requireReaderProperty(ViewerSettingsLayerLifecycle.liveKeys(placements) == live, "wrong library scope")
            let dead = ViewerSettingsScope.book(readerPropertyID(250)).storageKey
            let restore = ViewerSettingsLayerLifecycle.restorableGroups(
                [from: oldEdit, to: newEdit, split: oldEdit, folder: oldEdit], usedBy: placements
            )
            try requireReaderProperty(Set(restore.keys) == Set(expectedMiddle), "unrelated backup scope became restorable")
            for hasNewEdit in [false, true] {
                var layers = [from: oldEdit, dead: oldEdit]
                var pending: Set<String> = [from, dead]
                if let move, hasNewEdit { layers[move] = newEdit; pending.insert(move) }
                let result = ViewerSettingsLayerChanges.following(plan, liveKeys: live, layers: layers, pending: pending)
                try requireReaderProperty(result.layers[dead] == nil && result.pending.contains(dead) == false,
                                          "orphaned edit survived")
                if let move {
                    try requireReaderProperty(result.layers[move] == (hasNewEdit ? newEdit : oldEdit)
                                              && result.pending == [move] && result.layers[from] == nil,
                                              "pending edit attached to wrong series after rename")
                } else {
                    try requireReaderProperty(result.layers[from] == (remains ? oldEdit : nil)
                                              && result.pending == (remains ? [from] : []), "unexpected retained layer")
                }
            }
        }
    }

    func testSettingsDecodingIsolatesCorruptionAndMigratesOnlyLegacySlide() throws {
        try readerPropertyCases(seed: 0x1e9a_c151, count: 125) { random, _ in
            let font = random.int(12...38)
            let transition = ViewerSettings.ReaderBehavior.PageTransition.allCases[random.int(0...2)]
            let revision: Any? = [nil, 0, 1, 2, "bad"][random.int(0...4)]
            let corrupt: Any = ["invalid", [1, 2], ["x": false], NSNull()][random.int(0...3)]
            var reader: [String: Any] = ["pageTransition": transition.rawValue, "keepScreenAwake": true]
            reader["pageTransitionRevision"] = revision
            let hash = String(format: "%06x", random.int(0...0xffffff))
            let document: [String: Any] = [
                "theme": "custom", "text": ["fontSize": font, "chapterKeywords": corrupt], "reader": reader,
                "comic": corrupt, "customColors": ["backgroundHex": " #\(hash)\n", "textHex": corrupt],
            ]
            let decoded = try JSONDecoder().decode(ViewerSettings.self, from: JSONSerialization.data(withJSONObject: document))
            let expected: ViewerSettings.ReaderBehavior.PageTransition =
                transition == .slide && (revision as? Int ?? 0) < 1 ? .instant : transition
            try requireReaderProperty(decoded.text.fontSize == Double(font) && decoded.reader.keepScreenAwake
                                      && decoded.reader.pageTransition == expected, "legacy transition or good sibling lost")
            try requireReaderProperty(decoded.customColors.backgroundHex == "#\(hash.uppercased())"
                                      && decoded.customColors.textHex == "#26221F", "invalid sibling poisoned valid color")
            try requireReaderProperty(try readerPropertyReload(decoded) == decoded, "migration did not stabilize on re-encode")
        }
    }

    func testTapReversalPreservesChromeAndDedicatedNextZones() throws {
        let coordinates = [-1.0, 0, 0.22, 0.30, 0.33, 0.5, 0.67, 0.70, 0.78, 1, 2, .nan, .infinity]
        for layout in ViewerSettings.ReaderBehavior.TapZoneLayout.allCases {
            for x in coordinates {
                for y in coordinates {
                    let label = "\(layout) \(x),\(y)"
                    let normal = layout.action(x: x, y: y, reversed: false)
                    let reversed = layout.action(x: x, y: y, reversed: true)
                    let cx = x.isFinite ? min(max(x, 0), 1) : 0.5
                    let cy = y.isFinite ? min(max(y, 0), 1) : 0.5
                    try requireReaderProperty(normal == layout.action(x: cx, y: cy, reversed: false), label)
                    if layout == .diagonal {
                        let sharesCenter = layout.action(x: cx, y: cy, reversed: true) == .toggleChrome
                        let topBottomCenter = ViewerSettings.ReaderBehavior.TapZoneLayout.topBottom
                            .action(x: cx, y: cy, reversed: false) == .toggleChrome
                        try requireReaderProperty(sharesCenter == topBottomCenter, "diagonal center: \(label)")
                    }
                    if layout == .allNext || (layout == .leftRight && cy >= 0.78) || normal == .toggleChrome {
                        try requireReaderProperty(reversed == normal, label)
                    } else {
                        try requireReaderProperty(reversed == (normal == .next ? .previous : .next), label)
                    }
                }
            }
        }
    }
}
