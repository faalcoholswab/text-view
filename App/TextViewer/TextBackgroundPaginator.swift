import CoreText
import CryptoKit
import Foundation
import ReaderCore
import TextEngine
import UIKit

enum TextPaginationDiskCache {
    static let shared: TextPaginationCache = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return TextPaginationCache(directory: caches.appendingPathComponent("TextPagination", isDirectory: true))
    }()

    // OS updates can change page breaks without changing the document or its settings.
    static var osVersionSalt: String { ProcessInfo.processInfo.operatingSystemVersionString }
}

enum TextPageCutter: String, Sendable {
    case textKit = "textkit1"
    case coreTextVertical = "coretext-vertical"
}

struct TextPageColors: Equatable {
    let text: UIColor
    let tint: UIColor
    let paper: UIColor

    var dialogue: UIColor {
        let text = text
        let tint = tint
        let paper = paper
        return UIColor { traits in
            Self.dialogue(
                text: text.resolvedColor(with: traits), tint: tint.resolvedColor(with: traits),
                paper: paper.resolvedColor(with: traits)
            )
        }
    }

    private static func dialogue(text: UIColor, tint: UIColor, paper: UIColor) -> UIColor {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        var tintRed: CGFloat = 0
        var tintGreen: CGFloat = 0
        var tintBlue: CGFloat = 0
        guard text.getRed(&red, green: &green, blue: &blue, alpha: &alpha),
              tint.getRed(&tintRed, green: &tintGreen, blue: &tintBlue, alpha: nil) else { return tint }
        let paperLum = relativeLuminance(paper)
        let textLum = relativeLuminance(text)
        let initialShare: CGFloat = paperLum < textLum ? 0.8 : 0.85
        let target = min(4.5, contrastRatio(textLum, paperLum))
        for step in stride(from: 10, through: 0, by: -1) {
            let share = initialShare * CGFloat(step) / 10
            let r = tintRed * share + red * (1 - share)
            let g = tintGreen * share + green * (1 - share)
            let b = tintBlue * share + blue * (1 - share)
            if contrastRatio(relativeLuminance(red: r, green: g, blue: b), paperLum) >= target {
                return UIColor(red: r, green: g, blue: b, alpha: alpha)
            }
        }
        return text
    }

    private static func relativeLuminance(_ color: UIColor) -> CGFloat {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: nil) else { return 0 }
        return relativeLuminance(red: red, green: green, blue: blue)
    }

    private static func relativeLuminance(red: CGFloat, green: CGFloat, blue: CGFloat) -> CGFloat {
        func linear(_ value: CGFloat) -> CGFloat {
            let clamped = min(max(value, 0), 1)
            return clamped <= 0.04045 ? clamped / 12.92 : pow((clamped + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    private static func contrastRatio(_ first: CGFloat, _ second: CGFloat) -> CGFloat {
        (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }
}

// Off-main measurement shares only the immutable font and copied paragraph styles.
struct TextPageTypesetting: @unchecked Sendable, Equatable {
    static let contextLimit = 1_200
    private static let dialogueKey = NSAttributedString.Key("ReaderDialogue")
    private static let fallbackStrokeWidth: CGFloat = -2.8
    private static let coreTextForeground = NSAttributedString.Key(kCTForegroundColorAttributeName as String)

    let cutter: TextPageCutter
    let pageSize: CGSize
    let font: UIFont
    let paragraph: NSParagraphStyle
    let continuation: NSParagraphStyle
    let kern: CGFloat?
    let wordKern: CGFloat?
    let highlightDialogue: Bool
    let bionicReadingEnabled: Bool
    let boldFont: UIFont?
    let key: TextPageTypesettingKey

    @MainActor
    init(style: TextViewportStyle, vertical: Bool, pageSize: CGSize) {
        let attributes = style.attributes
        let font = attributes[.font] as? UIFont ?? UIFont.systemFont(ofSize: CGFloat(style.settings.fontSize) * style.scale)
        let source = attributes[.paragraphStyle] as? NSParagraphStyle ?? .default
        let paragraph = source.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
        // In vertical Core Text layout, left alignment starts the column at the top.
        if vertical, paragraph.alignment == .right { paragraph.alignment = .left }
        let unindented = paragraph.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
        unindented.firstLineHeadIndent = 0
        self.cutter = vertical ? .coreTextVertical : .textKit
        self.pageSize = pageSize
        self.font = font
        self.paragraph = paragraph.copy() as? NSParagraphStyle ?? .default
        self.continuation = unindented.copy() as? NSParagraphStyle ?? .default
        kern = attributes[.kern] as? CGFloat
        wordKern = style.wordSpacingPoints
        highlightDialogue = style.highlightDialogue
        bionicReadingEnabled = style.bionicReadingEnabled
        boldFont = style.hasTextStyling ? Self.distinctBold(of: font) : nil
        let styling = (style.highlightDialogue ? "|dialogue" : "") + (style.bionicReadingEnabled ? "|bionic" : "")
        let fontKey = (style.importedFontID.map {
            "\(font.fontName)|\($0.uuidString)|\(style.settings.fontWeight.rawValue)"
        } ?? font.fontName) + styling
        key = TextPageTypesettingKey(
            cutter: cutter.rawValue, pageWidth: Double(pageSize.width), pageHeight: Double(pageSize.height),
            fontName: fontKey, fontSize: Double(font.pointSize),
            lineHeightMultiple: Double(paragraph.lineHeightMultiple), kern: Double(kern ?? 0),
            paragraphSpacing: Double(paragraph.paragraphSpacing), firstLineIndent: Double(paragraph.firstLineHeadIndent),
            alignment: paragraph.alignment.rawValue, hyphenationFactor: Double(paragraph.hyphenationFactor),
            wordSpacing: Double(wordKern ?? 0)
        )
    }

    private static let wordSeparators = CharacterSet(charactersIn: " \u{00A0}")

    static func widenWordSpaces(_ string: NSMutableAttributedString, by extra: CGFloat, kern: CGFloat?) {
        let text = string.mutableString
        let value = (kern ?? 0) + extra
        var location = 0
        while location < text.length {
            let found = text.rangeOfCharacter(
                from: wordSeparators, options: [], range: NSRange(location: location, length: text.length - location)
            )
            guard found.location != NSNotFound else { break }
            string.addAttribute(.kern, value: value, range: found)
            location = NSMaxRange(found)
        }
    }

    static func == (lhs: TextPageTypesetting, rhs: TextPageTypesetting) -> Bool { lhs.key == rhs.key }

    var vertical: Bool { cutter == .coreTextVertical }
    var hasTextStyling: Bool { highlightDialogue || bionicReadingEnabled }

    private static func distinctBold(of font: UIFont) -> UIFont? {
        let descriptor = font.fontDescriptor
        guard let bold = descriptor.withSymbolicTraits(descriptor.symbolicTraits.union(.traitBold)) else { return nil }
        let candidate = UIFont(descriptor: bold, size: font.pointSize)
        return candidate.fontName != font.fontName ? candidate : nil
    }

    func attributedString(
        _ text: String, beginsParagraph: Bool, leadingContext: String = "", colors: TextPageColors? = nil
    ) -> NSAttributedString {
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: paragraph]
        if let kern { attributes[.kern] = kern }
        if vertical { attributes[NSAttributedString.Key(kCTVerticalFormsAttributeName as String)] = true }
        if let color = colors?.text {
            attributes[.foregroundColor] = color
            if vertical { attributes[Self.coreTextForeground] = color.cgColor }
        }
        let string = NSMutableAttributedString(string: text, attributes: attributes)
        if let wordKern { Self.widenWordSpaces(string, by: wordKern, kern: kern) }
        if !beginsParagraph, string.length > 0 {
            let first = (text as NSString).paragraphRange(for: NSRange(location: 0, length: 0))
            string.addAttribute(.paragraphStyle, value: continuation, range: first)
        }
        applyTextStyling(to: string, leadingContext: leadingContext, colors: colors)
        return string
    }

    func applyTextStyling(to string: NSMutableAttributedString, leadingContext: String, colors: TextPageColors?) {
        guard hasTextStyling, string.length > 0 else { return }
        let shift = leadingContext.utf16.count
        let length = string.length
        let output = TextDisplayTransform.apply(
            to: leadingContext + string.string,
            options: .init(highlightDialogue: highlightDialogue, bionicReadingEnabled: bionicReadingEnabled)
        )
        func ranges(_ spans: [TextDisplayTransform.UTF16Span]) -> [NSRange] {
            spans.compactMap { span -> NSRange? in
                let lower = max(0, span.location - shift)
                let upper = min(length, span.location + span.length - shift)
                return lower < upper ? NSRange(location: lower, length: upper - lower) : nil
            }
        }
        let dialogue = ranges(output.dialogueSpans)
        let emphasized = bionicReadingEnabled ? ranges(output.bionicBoldSpans) : dialogue
        for range in emphasized {
            if let boldFont {
                string.addAttribute(.font, value: boldFont, range: range)
            } else {
                string.addAttribute(.strokeWidth, value: Self.fallbackStrokeWidth, range: range)
                if let color = colors?.text { string.addAttribute(.strokeColor, value: ink(color), range: range) }
            }
        }
        let tint = colors?.dialogue
        for range in dialogue {
            string.addAttribute(Self.dialogueKey, value: true, range: range)
            guard let tint else { continue }
            string.addAttribute(.foregroundColor, value: tint, range: range)
            if vertical { string.addAttribute(Self.coreTextForeground, value: tint.cgColor, range: range) }
            if boldFont == nil { string.addAttribute(.strokeColor, value: ink(tint), range: range) }
        }
    }

    private func ink(_ color: UIColor) -> Any { vertical ? color.cgColor : color }

    static func recolor(_ string: NSMutableAttributedString, colors: TextPageColors) {
        let full = NSRange(location: 0, length: string.length)
        guard full.length > 0 else { return }
        string.addAttribute(.foregroundColor, value: colors.text, range: full)
        string.addAttribute(.strokeColor, value: colors.text, range: full)
        let tint = colors.dialogue
        string.enumerateAttribute(dialogueKey, in: full) { value, range, _ in
            guard value != nil else { return }
            string.addAttribute(.foregroundColor, value: tint, range: range)
            string.addAttribute(.strokeColor, value: tint, range: range)
        }
    }

    static func leadingContext(in units: [UInt16], before end: Int, prefix: [UInt16] = []) -> String {
        let total = prefix.count + end
        func unit(_ index: Int) -> UInt16 { index < prefix.count ? prefix[index] : units[index - prefix.count] }
        var start = max(0, total - contextLimit)
        var index = total
        var closedLine = false
        var blankLine = true
        while index > start {
            var lineBreak = index - 1
            let current = unit(lineBreak)
            guard current == 0x0A || current == 0x0D || current == 0x2028 || current == 0x2029 else {
                if !isHorizontalSpace(current) { blankLine = false }
                index = lineBreak
                continue
            }
            if current == 0x2029 || (closedLine && blankLine) {
                start = index
                break
            }
            if current == 0x0A, lineBreak > start, unit(lineBreak - 1) == 0x0D { lineBreak -= 1 }
            closedLine = true
            blankLine = true
            index = lineBreak
        }
        if start < total, UTF16.isTrailSurrogate(unit(start)) { start += 1 }
        return String(decoding: (start..<total).map { unit($0) }, as: UTF16.self)
    }

    private static func isHorizontalSpace(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x0009, 0x0020, 0x00A0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000: return true
        default: return false
        }
    }

    struct VerticalPage {
        let frame: CTFrame
        let length: Int
        var scale: CGFloat = 1
        var anchor: CGPoint = .zero
    }

    private var verticalFrameAttributes: CFDictionary {
        [kCTFrameProgressionAttributeName as String: NSNumber(value: CTFrameProgression.rightToLeft.rawValue)] as CFDictionary
    }

    func verticalPage(_ string: NSAttributedString, origin: CGPoint) -> VerticalPage {
        let framesetter = CTFramesetterCreateWithAttributedString(string as CFAttributedString)
        let rect = CGRect(origin: origin, size: pageSize)
        let frame = CTFramesetterCreateFrame(
            framesetter, CFRange(location: 0, length: 0), CGPath(rect: rect, transform: nil), verticalFrameAttributes
        )
        let visible = CTFrameGetVisibleStringRange(frame).length
        guard visible == 0, string.length > 0 else { return VerticalPage(frame: frame, length: visible) }
        let typesetter = CTFramesetterGetTypesetter(framesetter)
        var count = max(1, CTTypesetterSuggestLineBreak(typesetter, 0, Double(pageSize.height)))
        count = NSMaxRange((string.string as NSString).rangeOfComposedCharacterSequence(at: min(count, string.length) - 1))
        let line = CTTypesetterCreateLine(typesetter, CFRange(location: 0, length: count))
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let length = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let thickness = (ascent + descent + leading).rounded(.up)
        let part = string.attributedSubstring(from: NSRange(location: 0, length: count))
        let partSetter = CTFramesetterCreateWithAttributedString(part as CFAttributedString)
        let anchor = CGPoint(x: rect.maxX, y: rect.maxY)
        var column = VerticalPage(frame: frame, length: 0)
        // Core Text can round line metrics up, so the measured column needs slack.
        for slack: CGFloat in [1.25, 2, 4, 16] {
            let size = CGSize(
                width: max(pageSize.width, thickness * slack + 2), height: max(pageSize.height, length.rounded(.up) * slack + 2)
            )
            let area = CGRect(x: anchor.x - size.width, y: anchor.y - size.height, width: size.width, height: size.height)
            let columnFrame = CTFramesetterCreateFrame(
                partSetter, CFRange(location: 0, length: 0), CGPath(rect: area, transform: nil), verticalFrameAttributes
            )
            let scale = min(1, pageSize.width / size.width, pageSize.height / size.height)
            column = VerticalPage(
                frame: columnFrame, length: CTFrameGetVisibleStringRange(columnFrame).length, scale: scale, anchor: anchor
            )
            if column.length > 0 { break }
        }
        return column
    }

    static func textKitPageLength(_ manager: NSLayoutManager, height: CGFloat) -> (length: Int, oversized: Bool) {
        let glyphCount = manager.numberOfGlyphs
        guard glyphCount > 0 else { return (0, false) }
        var line = NSRange()
        let first = manager.lineFragmentRect(forGlyphAt: 0, effectiveRange: &line)
        let top = first.minY
        var end = max(NSMaxRange(line), 1)
        while end < glyphCount {
            let rect = manager.lineFragmentRect(forGlyphAt: end, effectiveRange: &line)
            guard rect.maxY <= top + height else { break }
            end = max(NSMaxRange(line), end + 1)
        }
        let length = end < glyphCount ? manager.characterIndexForGlyph(at: end) : (manager.textStorage?.length ?? 0)
        return (length, first.maxY > top + height)
    }
}

struct TextKitPageFitter: TextPageFitting, Sendable {
    let typesetting: TextPageTypesetting
    var leadingContext = ""

    func pageLength(of text: String, beginsParagraph: Bool) throws -> Int {
        let storage = NSTextStorage(attributedString: typesetting.attributedString(
            text, beginsParagraph: beginsParagraph, leadingContext: leadingContext
        ))
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: typesetting.pageSize.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        return TextPageTypesetting.textKitPageLength(manager, height: typesetting.pageSize.height).length
    }
}

struct CoreTextPageFitter: TextPageFitting, Sendable {
    let typesetting: TextPageTypesetting
    var leadingContext = ""

    func pageLength(of text: String, beginsParagraph: Bool) throws -> Int {
        typesetting.verticalPage(
            typesetting.attributedString(text, beginsParagraph: beginsParagraph, leadingContext: leadingContext),
            origin: .zero
        ).length
    }
}

extension TextPageTypesetting {
    func fitter(leadingContext: String = "") -> any TextPageFitting & Sendable {
        switch cutter {
        case .textKit: return TextKitPageFitter(typesetting: self, leadingContext: leadingContext)
        case .coreTextVertical: return CoreTextPageFitter(typesetting: self, leadingContext: leadingContext)
        }
    }
}

@MainActor
final class TextBackgroundPaginator {
    struct Job: Sendable {
        let generation: Int
        let documentID: String
        let fileURL: URL
        let encoding: TextEncodingKind
        let reflow: TextReflow.Plan
        let typesetting: TextPageTypesetting
        let cleanup: TextReaderCleanup
        let persistsToDisk: Bool
        let diskLease: TextPaginationCache.ReaderLease?
        let content: @Sendable () async throws -> (size: UInt64, sha256: String)

        init(
            generation: Int, documentID: String, fileURL: URL, encoding: TextEncodingKind,
            reflow: TextReflow.Plan, typesetting: TextPageTypesetting, cleanup: TextReaderCleanup,
            persistsToDisk: Bool = true,
            diskLease: TextPaginationCache.ReaderLease? = nil,
            content: @escaping @Sendable () async throws -> (size: UInt64, sha256: String)
        ) {
            self.generation = generation
            self.documentID = documentID
            self.fileURL = fileURL
            self.encoding = encoding
            self.reflow = reflow
            self.typesetting = typesetting
            self.cleanup = cleanup
            self.persistsToDisk = persistsToDisk
            self.diskLease = diskLease
            self.content = content
        }
    }

    struct CleanupSegment: Sendable {
        let bytes: Range<UInt64>
        let previousUnit: UInt16?
        let initialState: TextDisplayTransform.LineFormatState?
        let isFinal: Bool
        let fingerprint: Data

        static func read(
            _ bytes: Range<UInt64>, from loader: FileTextChunkLoader, reflow: TextReflow.Plan,
            options: TextDisplayTransform.Options,
            lineState: inout TextDisplayTransform.LineFormatState, isFinal: Bool
        ) async throws -> TextDisplayWindow {
            let raw = try await TextDisplayWindow.read(
                loader: loader, reflow: reflow, from: bytes.lowerBound, to: bytes.upperBound
            )
            guard options.mutatesText else { return raw }
            let mapped = TextDisplayTransform.apply(
                units: raw.units, byteOffsets: raw.offsets, navigableCount: raw.navigableCount,
                fallbackByte: raw.firstByte, anchorBounds: true, options: options,
                lineState: &lineState, isFinal: isFinal
            )
            return TextDisplayWindow(
                units: mapped.units, offsets: mapped.offsets, beginsParagraph: raw.beginsParagraph,
                firstByte: raw.firstByte, endByte: raw.endByte, navigableCount: mapped.navigableCount
            )
        }

        static func fingerprint(of window: TextDisplayWindow) -> Data {
            var hash = SHA256()
            window.units.withUnsafeBytes { hash.update(bufferPointer: $0) }
            window.offsets.withUnsafeBytes { hash.update(bufferPointer: $0) }
            return Data(hash.finalize())
        }
    }

    enum CleanupReplayError: Error { case changedOutput }

    struct Result: Sendable {
        let index: TextPaginationIndex
        var cleanupSegments: [CleanupSegment] = []
    }

    private var task: Task<Void, Never>?
    private(set) var runningGeneration: Int?
    private var publication: TextPaginationCache.PublicationToken?

    func run(_ job: Job, completion: @escaping @MainActor (Int, Result) -> Void) {
        guard runningGeneration != job.generation else { return }
        cancel()
        let generation = job.generation
        runningGeneration = generation
        // The disk format stores page breaks but not the source windows needed to replay cleanup.
        let token = job.persistsToDisk && !job.cleanup.options.mutatesText
            ? job.diskLease.flatMap { TextPaginationDiskCache.shared.publicationToken(for: $0) }
            : nil
        publication = token
        task = Task { [weak self] in
            let worker = Task.detached(priority: .utility) { () -> Result? in
                try await Self.index(job, token: token)
            }
            let index = try? await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            if let token { TextPaginationDiskCache.shared.revoke(token) }
            guard let self, !Task.isCancelled, runningGeneration == generation else { return }
            runningGeneration = nil
            task = nil
            publication = nil
            if let index { completion(generation, index) }
        }
    }

    func cancel() {
        // Revocation closes the race between the last cancellation check and the cache write.
        if let publication { TextPaginationDiskCache.shared.revoke(publication) }
        publication = nil
        task?.cancel()
        task = nil
        runningGeneration = nil
    }

    nonisolated static func reflowID(_ plan: TextReflow.Plan) -> String {
        switch plan {
        case .preserve: return "preserve"
        case .hardWrapped(let width): return "hardWrapped:\(width)"
        case .removeBreaks: return "removeBreaks"
        }
    }

    private nonisolated static func index(
        _ job: Job, token: TextPaginationCache.PublicationToken?
    ) async throws -> Result? {
        let content = try await job.content()
        try Task.checkCancellation()
        let fingerprint = TextPaginationFingerprint(
            documentID: job.documentID, fileSize: content.size, contentIdentity: "sha256:\(content.sha256)",
            encodingID: job.encoding.rawValue, lineBreakMode: reflowID(job.reflow) + job.cleanup.cacheSuffix,
            typesetting: job.typesetting.key,
            osVersionSalt: TextPaginationDiskCache.osVersionSalt
        )
        let cache = TextPaginationDiskCache.shared
        let saved = token.flatMap { cache.loadForPagination(fingerprint, token: $0) }
        if let saved, saved.isComplete { return Result(index: saved) }
        // Styled pages need the preceding text, which the streaming paginator does not hand to its fitter.
        if job.cleanup.options.mutatesText || job.typesetting.hasTextStyling {
            let loader = try FileTextChunkLoader(fileURL: job.fileURL, encodingOverride: job.encoding)
            let result: Result?
            do {
                result = try await cleanedIndex(job, loader: loader, fingerprint: fingerprint)
                await loader.close()
            } catch {
                await loader.close()
                throw error
            }
            if let token, let index = result?.index { _ = try? cache.store(index, token: token) }
            return result
        }
        var lastCheckpoint = saved?.pageCount ?? 0
        let index = try await TextStreamingPaginator.paginate(
            fileURL: job.fileURL, encoding: job.encoding, reflow: job.reflow, fingerprint: fingerprint,
            fitter: job.typesetting.fitter(), resumeFrom: saved, checkpoint: { prefix in
                let interval = max(64, lastCheckpoint / 32)
                guard let token, lastCheckpoint == 0 || prefix.pageCount - lastCheckpoint >= interval else { return }
                lastCheckpoint = prefix.pageCount
                _ = try? cache.storeCheckpoint(prefix, token: token)
            }, pace: pace
        )
        try Task.checkCancellation()
        guard index.isComplete else { return nil }
        if let token { _ = try? cache.store(index, token: token) }
        return Result(index: index)
    }

    private nonisolated static func cleanedIndex(
        _ job: Job, loader: FileTextChunkLoader, fingerprint: TextPaginationFingerprint
    ) async throws -> Result? {
        let size = loader.fileSize
        let contentStart = await loader.contentRange.lowerBound
        var index = TextPaginationIndex(fingerprint: fingerprint, fileSize: size, contentStartByteOffset: contentStart)
        var segments: [CleanupSegment] = []
        var sourceStart = contentStart
        var previousUnit: UInt16?
        var lineState = TextDisplayTransform.LineFormatState()
        var previousEndedWithLineBreak = true
        var consecutiveUnbroken = 0
        var units: [UInt16] = []
        var offsets: [UInt64] = []
        var cursor = 0
        var pageStart = contentStart
        var beginsParagraph = true
        var totalUnits = 0
        let typesetting = job.typesetting
        let mutatesText = job.cleanup.options.mutatesText
        let span = TextStreamingPaginator.maximumSpanUnits

        func refill() async throws {
            guard let chunk = try await loader.chunk(startingAt: sourceStart) else { throw TextLoadingError.readFailed }
            let limit = chunk.byteRange.upperBound
            let lineStart = chunk.lineStarts.last(where: { $0.byteOffset > sourceStart })?.byteOffset
            let end = limit == size ? limit : lineStart ?? limit
            let bytes = sourceStart..<end
            let endedWithLineBreak = end == size || lineStart != nil
            let checkpoint: TextDisplayTransform.LineFormatState? = previousEndedWithLineBreak ? lineState : nil
            let isFinal = end == size
            let window = try await CleanupSegment.read(
                bytes, from: loader, reflow: job.reflow, options: job.cleanup.options,
                lineState: &lineState, isFinal: isFinal
            )
            units += window.units
            offsets += window.offsets
            if mutatesText {
                segments.append(CleanupSegment(
                    bytes: bytes, previousUnit: previousUnit, initialState: checkpoint,
                    isFinal: isFinal, fingerprint: CleanupSegment.fingerprint(of: window)
                ))
                consecutiveUnbroken = endedWithLineBreak ? 0 : consecutiveUnbroken + 1
            }
            previousEndedWithLineBreak = endedWithLineBreak
            previousUnit = window.units.last ?? previousUnit
            sourceStart = end
            try await pace(index.pageCount)
        }

        while pageStart < size {
            try Task.checkCancellation()
            while units.count - cursor <= span, sourceStart < size {
                try await refill()
                if consecutiveUnbroken > 16 { return nil }
            }
            guard cursor < units.count else {
                index.append(startByteOffset: pageStart, endByteOffset: size)
                break
            }
            let context = typesetting.hasTextStyling
                ? TextPageTypesetting.leadingContext(in: units, before: cursor) : ""
            let length = try TextStreamingPaginator.pageLength(
                in: units, from: cursor, beginsParagraph: beginsParagraph,
                estimate: index.pageCount > 0 ? max(64, totalUnits / index.pageCount) : 1024,
                fitter: typesetting.fitter(leadingContext: context)
            )
            var next = cursor + length
            if next < units.count, offsets[next] == offsets[next - 1] {
                var runStart = next
                while runStart > cursor, offsets[runStart] == offsets[runStart - 1] { runStart -= 1 }
                if runStart > cursor, UTF16.isTrailSurrogate(units[runStart]) { runStart -= 1 }
                if runStart > cursor {
                    next = runStart
                } else {
                    // Fall back to window pagination rather than packing an overflowing equal-byte run onto one page.
                    return nil
                }
            }
            let end = next < units.count ? offsets[next] : size
            index.append(startByteOffset: pageStart, endByteOffset: end)
            totalUnits += next - cursor
            beginsParagraph = TextStreamingPaginator.beginsParagraph(after: next, in: units)
            pageStart = end
            cursor = next
            if cursor >= span {
                let dropped = cursor - TextPageTypesetting.contextLimit
                units.removeFirst(dropped)
                offsets.removeFirst(dropped)
                cursor -= dropped
            }
            try await pace(index.pageCount)
        }
        index.markComplete()
        return index.isComplete ? Result(index: index, cleanupSegments: segments) : nil
    }

    nonisolated static func readCleanedWindow(
        from loader: FileTextChunkLoader, reflow: TextReflow.Plan, options: TextDisplayTransform.Options,
        segments: [CleanupSegment], bytes: Range<UInt64>, layoutPageStart: UInt64
    ) async throws -> TextDisplayWindow {
        var low = 0
        var high = segments.count
        while low < high {
            let mid = low + (high - low) / 2
            if segments[mid].bytes.upperBound <= bytes.lowerBound { low = mid + 1 } else { high = mid }
        }
        guard low < segments.count else { throw CleanupReplayError.changedOutput }
        while low > 0, segments[low].initialState == nil { low -= 1 }
        var previousUnit = segments[low].previousUnit
        var lineState = segments[low].initialState ?? TextDisplayTransform.LineFormatState()
        var units: [UInt16] = []
        var offsets: [UInt64] = []
        for segment in segments[low...] {
            if let checkpoint = segment.initialState { lineState = checkpoint }
            let window = try await CleanupSegment.read(
                segment.bytes, from: loader, reflow: reflow, options: options,
                lineState: &lineState, isFinal: segment.isFinal
            )
            guard CleanupSegment.fingerprint(of: window) == segment.fingerprint else {
                throw CleanupReplayError.changedOutput
            }
            let first = window.offsets.firstIndex { $0 >= bytes.lowerBound } ?? window.units.count
            if first > 0 { previousUnit = window.units[first - 1] }
            units.append(contentsOf: window.units[first...])
            offsets.append(contentsOf: window.offsets[first...])
            guard let end = offsets.firstIndex(where: { $0 >= bytes.upperBound }) else { continue }
            let start = offsets.firstIndex { $0 >= layoutPageStart } ?? end
            if TextStreamingPaginator.beginsParagraph(after: end, in: units)
                || TextStreamingPaginator.paragraphEnd(in: units, atOrAfter: end) != nil
                || units.count >= start + TextStreamingPaginator.maximumSpanUnits { break }
        }
        let end = offsets.firstIndex { $0 >= bytes.upperBound } ?? units.count
        let start = offsets.firstIndex { $0 >= layoutPageStart } ?? end
        let keep = TextStreamingPaginator.layoutEnd(in: units, pageStart: start, pageEnd: end)
        units.removeSubrange(keep...)
        offsets.removeSubrange(keep...)
        let beginsParagraph = previousUnit.map {
            TextStreamingPaginator.beginsParagraph(after: 1, in: [$0, units.first ?? 0])
        } ?? true
        return TextDisplayWindow(
            units: units, offsets: offsets, beginsParagraph: beginsParagraph, firstByte: bytes.lowerBound,
            endByte: bytes.upperBound, navigableCount: end
        )
    }

    nonisolated static func pace(_ step: Int) async throws {
        try Task.checkCancellation()
        let power = ReaderPowerPolicy.current
        if power.critical {
            try await Task.sleep(for: .milliseconds(400))
        } else if power.reduced {
            if step % 4 == 0 { try await Task.sleep(for: .milliseconds(80)) }
        } else if step % 16 == 0 {
            await Task.yield()
        }
        try Task.checkCancellation()
    }
}
