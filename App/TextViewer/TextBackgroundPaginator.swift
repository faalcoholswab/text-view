import CoreText
import Foundation
import ReaderCore
import TextEngine
import UIKit

/// Derived TXT data on disk, shared by every reader (and by the library when a book is deleted
/// or its file is replaced).
enum TextPaginationDiskCache {
    static let shared: TextPaginationCache = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return TextPaginationCache(directory: caches.appendingPathComponent("TextPagination", isDirectory: true))
    }()

    /// A text-system update can typeset the same text differently, so cached cuts are per OS build.
    static var osVersionSalt: String { ProcessInfo.processInfo.operatingSystemVersionString }
}

/// Which cutter measures and lays out pages. Both the background index and the page views use it,
/// so a page is cut and shown by the same layout.
enum TextPageCutter: String, Sendable {
    /// TextKit 1 line fragments, as `UITextView` lays them out (horizontal pages, which keep
    /// selection, copy, look up and the read-aloud highlight).
    case textKit = "textkit1"
    /// Core Text vertical columns stacked right to left.
    case coreTextVertical = "coretext-vertical"
}

/// The reader's typesetting for one page area, made available off the main thread. It holds only
/// immutable objects: the resolved `UIFont` (immutable and documented as safe on any thread) and
/// immutable `NSParagraphStyle` copies; colors are applied when drawing and never measured.
/// Equality is its `key`, the exact values the cutter consumes.
struct TextPageTypesetting: @unchecked Sendable, Equatable {
    let cutter: TextPageCutter
    /// The page's text area, exactly as the page view lays it out.
    let pageSize: CGSize
    let font: UIFont
    let paragraph: NSParagraphStyle
    /// `paragraph` without a first-line indent, for text that continues a paragraph.
    let continuation: NSParagraphStyle
    let kern: CGFloat?
    /// Extra points after each word-separating space; see `widenWordSpaces`.
    let wordKern: CGFloat?
    let key: TextPageTypesettingKey

    @MainActor
    init(style: TextViewportStyle, vertical: Bool, pageSize: CGSize) {
        let attributes = style.attributes
        let font = attributes[.font] as? UIFont ?? UIFont.systemFont(ofSize: CGFloat(style.settings.fontSize) * style.scale)
        let source = attributes[.paragraphStyle] as? NSParagraphStyle ?? .default
        let paragraph = source.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
        // Columns start at the top whatever the interface direction.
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
        // An import can replace a deleted file with the same PostScript name; variable weight can
        // also change glyph widths without changing that name.
        let fontKey = style.importedFontID.map {
            "\(font.fontName)|\($0.uuidString)|\(style.settings.fontWeight.rawValue)"
        } ?? font.fontName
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

    /// Adds `extra` points (on top of `kern`) after every space and no-break space, the characters
    /// CSS `word-spacing` widens. Only attributes change, so character and byte offsets stay exact.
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

    /// The page text with the reader's attributes. A page inside a paragraph has no first-line
    /// indent on its first line. `color` changes drawing only, never the layout.
    func attributedString(_ text: String, beginsParagraph: Bool, color: UIColor? = nil) -> NSAttributedString {
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: paragraph]
        if let kern { attributes[.kern] = kern }
        if vertical { attributes[NSAttributedString.Key(kCTVerticalFormsAttributeName as String)] = true }
        if let color {
            attributes[.foregroundColor] = color
            // Core Text draws with its own color key.
            if vertical { attributes[NSAttributedString.Key(kCTForegroundColorAttributeName as String)] = color.cgColor }
        }
        let string = NSMutableAttributedString(string: text, attributes: attributes)
        if let wordKern { Self.widenWordSpaces(string, by: wordKern, kern: kern) }
        if !beginsParagraph, string.length > 0 {
            let first = (text as NSString).paragraphRange(for: NSRange(location: 0, length: 0))
            string.addAttribute(.paragraphStyle, value: continuation, range: first)
        }
        return string
    }

    // MARK: Core Text vertical pages

    /// One vertical page: the frame to draw and how many UTF-16 units of `string` it shows.
    struct VerticalPage {
        let frame: CTFrame
        let length: Int
        /// Drawn scaled by this about `anchor` (Core Text coordinates, the page's top-right
        /// corner): 1 for an ordinary page. A column that does not fit the page is laid out in a
        /// larger area and drawn scaled down into the page, so all of it is visible.
        var scale: CGFloat = 1
        var anchor: CGPoint = .zero
    }

    private var verticalFrameAttributes: CFDictionary {
        [kCTFrameProgressionAttributeName as String: NSNumber(value: CTFrameProgression.rightToLeft.rawValue)] as CFDictionary
    }

    /// Lays `string` out as one vertical page whose text area has its bottom-left corner (Core
    /// Text coordinates) at `origin`. Both the index (measuring) and the page view (drawing) call
    /// this, so a page shows exactly the text it was cut for. A first column that does not fit
    /// the page gets a page of its own: laid out in an area grown to hold that column (anchored at
    /// the page's top-right corner) and scaled down by the same factor when drawn, so the page
    /// counts exactly the text it draws, all of it inside the page.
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
        // The smallest grown area that shows the column (a slack factor covers line metrics
        // Core Text rounds up).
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

    // MARK: TextKit horizontal pages

    /// How many UTF-16 units of a laid-out page text fill the page: every line whose bottom is
    /// within the page height from the first line's top, and always the first line. The index
    /// measures with this and the page view shows exactly those lines of its own layout.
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

/// Measures a horizontal page with its own TextKit objects, configured like the page view's
/// `UITextView` (no line fragment padding, the page width, unbounded height). Each call creates
/// and uses them on the calling thread only.
struct TextKitPageFitter: TextPageFitting, Sendable {
    let typesetting: TextPageTypesetting

    func pageLength(of text: String, beginsParagraph: Bool) throws -> Int {
        let storage = NSTextStorage(attributedString: typesetting.attributedString(text, beginsParagraph: beginsParagraph))
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: typesetting.pageSize.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        return TextPageTypesetting.textKitPageLength(manager, height: typesetting.pageSize.height).length
    }
}

/// Measures a vertical page with `TextPageTypesetting.verticalPage`, as the page view draws it.
struct CoreTextPageFitter: TextPageFitting, Sendable {
    let typesetting: TextPageTypesetting

    func pageLength(of text: String, beginsParagraph: Bool) throws -> Int {
        typesetting.verticalPage(typesetting.attributedString(text, beginsParagraph: beginsParagraph), origin: .zero).length
    }
}

extension TextPageTypesetting {
    /// The cutter for this typesetting, measuring pages exactly as the page views lay them out.
    var fitter: any TextPageFitting & Sendable {
        switch cutter {
        case .textKit: return TextKitPageFitter(typesetting: self)
        case .coreTextVertical: return CoreTextPageFitter(typesetting: self)
        }
    }
}

/// Indexes a whole TXT file into exact pages in the background, reading it as a stream through
/// `TextStreamingPaginator` and measuring with the page views' own cutter. Only jobs that allow
/// persistence reuse or publish an index in `TextPaginationDiskCache`.
@MainActor
final class TextBackgroundPaginator {
    struct Job: Sendable {
        /// The reader's layout generation the job was started for; results of any other are dropped.
        let generation: Int
        let documentID: String
        let fileURL: URL
        let encoding: TextEncodingKind
        let reflow: TextReflow.Plan
        let typesetting: TextPageTypesetting
        let persistsToDisk: Bool
        let diskLease: TextPaginationCache.ReaderLease?
        /// The size and SHA-256 of the exact bytes at `fileURL` (the reader's snapshot, which the
        /// closure also keeps alive while it is read), hashed in blocks paced by `pace`.
        let content: @Sendable () async throws -> (size: UInt64, sha256: String)

        init(
            generation: Int, documentID: String, fileURL: URL, encoding: TextEncodingKind,
            reflow: TextReflow.Plan, typesetting: TextPageTypesetting, persistsToDisk: Bool = true,
            diskLease: TextPaginationCache.ReaderLease? = nil,
            content: @escaping @Sendable () async throws -> (size: UInt64, sha256: String)
        ) {
            self.generation = generation
            self.documentID = documentID
            self.fileURL = fileURL
            self.encoding = encoding
            self.reflow = reflow
            self.typesetting = typesetting
            self.persistsToDisk = persistsToDisk
            self.diskLease = diskLease
            self.content = content
        }
    }

    private var task: Task<Void, Never>?
    private(set) var runningGeneration: Int?
    /// The running job's disk-cache publication token; revoked on cancel, so a job cancelled
    /// after its last cancellation check still never stores its index.
    private var publication: TextPaginationCache.PublicationToken?

    /// Runs `job`, cancelling any other. `completion` gets only an index for the job's generation.
    func run(_ job: Job, completion: @escaping @MainActor (Int, TextPaginationIndex) -> Void) {
        guard runningGeneration != job.generation else { return }
        cancel()
        let generation = job.generation
        runningGeneration = generation
        // A stale reader cannot get another token when a conversion or layout change restarts a job.
        let token = job.persistsToDisk
            ? job.diskLease.flatMap { TextPaginationDiskCache.shared.publicationToken(for: $0) }
            : nil
        publication = token
        task = Task { [weak self] in
            let worker = Task.detached(priority: .utility) { () -> TextPaginationIndex? in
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
    ) async throws -> TextPaginationIndex? {
        let content = try await job.content()
        try Task.checkCancellation()
        let fingerprint = TextPaginationFingerprint(
            documentID: job.documentID, fileSize: content.size, contentIdentity: "sha256:\(content.sha256)",
            encodingID: job.encoding.rawValue, lineBreakMode: reflowID(job.reflow), typesetting: job.typesetting.key,
            osVersionSalt: TextPaginationDiskCache.osVersionSalt
        )
        let cache = TextPaginationDiskCache.shared
        let saved = token.flatMap { cache.loadForPagination(fingerprint, token: $0) }
        if let saved, saved.isComplete { return saved }
        var lastCheckpoint = saved?.pageCount ?? 0
        let index = try await TextStreamingPaginator.paginate(
            fileURL: job.fileURL, encoding: job.encoding, reflow: job.reflow, fingerprint: fingerprint,
            fitter: job.typesetting.fitter, resumeFrom: saved, checkpoint: { prefix in
                // Prefix writes grow with the index; proportional spacing keeps their total cost linear.
                let interval = max(64, lastCheckpoint / 32)
                guard let token, lastCheckpoint == 0 || prefix.pageCount - lastCheckpoint >= interval else { return }
                lastCheckpoint = prefix.pageCount
                _ = try? cache.storeCheckpoint(prefix, token: token)
            }, pace: pace
        )
        try Task.checkCancellation()
        guard index.isComplete else { return nil }
        if let token { _ = try? cache.store(index, token: token) }
        return index
    }

    /// Called after every page, every file read and every hashed block (`step` counts them):
    /// yields regularly; under thermal pressure or Low Power Mode works in small, spaced batches.
    /// Throws once the run is cancelled.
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
