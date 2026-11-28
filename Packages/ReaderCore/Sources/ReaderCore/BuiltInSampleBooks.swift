import Foundation

/// Original sample stories, not localized UI. Filenames and bytes stay stable across app languages.
public enum BuiltInSampleBooks {
    public struct File: Sendable, Equatable {
        public let filename: String
        public let data: Data
    }

    public static func generate() -> [File] {
        stories.flatMap { story in
            [
                File(filename: "\(story.title).txt", data: story.text),
                File(filename: "\(story.title).epub", data: story.epub),
            ]
        }
    }

    private struct Chapter {
        let heading: String
        let paragraphs: [String]

        init(_ heading: String, _ paragraphs: String...) {
            self.heading = heading
            self.paragraphs = paragraphs
        }
    }

    private struct Story {
        let language: String
        let title: String
        let chapters: [Chapter]

        var text: Data {
            let sections = chapters.map { ([$0.heading] + $0.paragraphs).joined(separator: "\n\n") }
            return Data(([title] + sections).joined(separator: "\n\n\n").appending("\n").utf8)
        }

        var epub: Data {
            let id = "urn:textview:sample:\(language):1"
            let vertical = language == "ja"
            let links = chapters.enumerated().map { index, chapter in
                "<li><a href=\"chapter-\(index + 1).xhtml\">\(xml(chapter.heading))</a></li>"
            }.joined()
            let points = chapters.enumerated().map { index, chapter in
                let n = index + 1
                return """
                <navPoint id="c\(n)" playOrder="\(n)"><navLabel><text>\(xml(chapter.heading))</text></navLabel><content src="chapter-\(n).xhtml"/></navPoint>
                """
            }.joined()
            let manifest = chapters.indices.map { index in
                let n = index + 1
                return "<item id=\"c\(n)\" href=\"chapter-\(n).xhtml\" media-type=\"application/xhtml+xml\"/>"
            }.joined()
            let spine = chapters.indices.map { "<itemref idref=\"c\($0 + 1)\"/>" }.joined()
            let direction = vertical ? "rtl" : "ltr"

            var zip = SampleZIP()
            zip.add("mimetype", "application/epub+zip")
            zip.add("META-INF/container.xml", """
                <?xml version="1.0" encoding="UTF-8"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles><rootfile full-path="EPUB/book.opf" media-type="application/oebps-package+xml"/></rootfiles>
                </container>
                """)
            zip.add("EPUB/book.opf", """
                <?xml version="1.0" encoding="UTF-8"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="book-id" xml:lang="\(language)">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:identifier id="book-id">\(id)</dc:identifier>
                    <dc:title>\(xml(title))</dc:title><dc:language>\(language)</dc:language>
                    <meta property="dcterms:modified">2025-01-01T00:00:00Z</meta>
                  </metadata>
                  <manifest>
                    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
                    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
                    \(manifest)
                  </manifest>
                  <spine toc="ncx" page-progression-direction="\(direction)">\(spine)</spine>
                </package>
                """)
            zip.add("EPUB/nav.xhtml", xhtml(
                title: title,
                body: "<nav epub:type=\"toc\" id=\"toc\"><h1>\(xml(title))</h1><ol>\(links)</ol></nav>"
            ))
            zip.add("EPUB/toc.ncx", """
                <?xml version="1.0" encoding="UTF-8"?>
                <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1" xml:lang="\(language)">
                  <head><meta name="dtb:uid" content="\(id)"/><meta name="dtb:depth" content="1"/>
                    <meta name="dtb:totalPageCount" content="0"/><meta name="dtb:maxPageNumber" content="0"/></head>
                  <docTitle><text>\(xml(title))</text></docTitle><navMap>\(points)</navMap>
                </ncx>
                """)
            for (index, chapter) in chapters.enumerated() {
                let paragraphs = chapter.paragraphs.map { "<p>\(xml($0))</p>" }.joined(separator: "\n")
                let heading = "<h1>\(xml(chapter.heading))</h1>"
                zip.add("EPUB/chapter-\(index + 1).xhtml", xhtml(
                    title: chapter.heading, body: "\(heading)\n\(paragraphs)", vertical: vertical
                ))
            }
            return zip.finish()
        }

        private func xhtml(title: String, body: String, vertical: Bool = false) -> String {
            let style = vertical ? "<style>html { writing-mode: vertical-rl; text-orientation: mixed; }</style>" : ""
            return """
                <?xml version="1.0" encoding="UTF-8"?>
                <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" xml:lang="\(language)" lang="\(language)">
                  <head><title>\(xml(title))</title>\(style)</head>
                  <body>\(body)</body>
                </html>
                """
        }

        private func xml(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
        }
    }

    private static let stories = [
        Story(language: "ko", title: "골목 끝의 우체통", chapters: [
            Chapter("첫째 장 · 비 오는 오후",
                    "비가 그친 골목에는 젖은 돌 냄새가 남아 있었다. 유나는 처마에서 떨어지는 물방울을 세다가 골목 끝으로 걸음을 옮겼다. 오래된 우체통은 아직도 어제와 같은 자리에 있었다.",
                    "우체통에 우편물이 들어온 지는 오래되었다. 그런데 그날은 얇은 봉투 한 장이 입구에 걸려 있었다. 봉투에는 이름 대신 푸른 연필로 조그만 달이 그려져 있었다."),
            Chapter("둘째 장 · 푸른 달",
                    "유나는 봉투를 열지 않고 빵집으로 가져갔다. 빵집 주인은 푸른 달을 보자 밀가루 묻은 손을 털며 웃었다. 옛날에는 골목 사람들이 서로 빌린 물건을 돌려줄 때 이런 표시를 했다고 했다.",
                    "봉투에는 빵집 주인이 잃어버렸던 작은 열쇠가 들어 있었다. 열쇠를 두 손에 올려놓자 오래전 겨울 이야기가 하나씩 돌아왔다. 유나는 해가 지도록 그 이야기를 듣고 있었다."),
            Chapter("셋째 장 · 내일의 편지",
                    "다음 날 유나는 편지지에 골목의 지도를 그렸다. 가로등 밑에 고양이, 우체통 옆에는 빵 한 조각을 그려 넣었다. 지도 맨 아래에는 ‘여기서 기다릴게요’라고 썼다.",
                    "이번 봉투에는 누구의 이름도 적지 않았다. 막 골목을 돌아 나오는 아이가 그것을 발견했다. 한동안 아무도 쓰지 않던 우체통에 두 번째 이야기가 찾아온 순간이었다."),
        ]),
        Story(language: "en", title: "A Lantern for the Tide", chapters: [
            Chapter("Chapter One · The Shore",
                    "At low tide, Ada took the path that only existed twice a day. The sea left copper ribbons of weed on the stones, and the gulls watched from the roof of the old ferry house.",
                    "There was a lantern on the steps. It had no candle, but a slip of paper curled inside the glass. On one side someone had drawn a doorway. On the other were the words: leave a light."),
            Chapter("Chapter Two · The Ferry House",
                    "The keeper's log was still on the desk. In winter the ferry ran after dark, and a lantern in the eastern window meant that there was room aboard. Ada wondered how many people had crossed because someone remembered to lift a match.",
                    "Her own torch was small, and its beam looked thin in daylight. She set it inside the lantern anyway. Through the uneven glass it scattered into three separate stars."),
            Chapter("Chapter Three · High Water",
                    "When the last of the path went under, a boat came round the headland. Its pilot waved once and steered for the steps. Ada had expected the lantern to be a signal; she had not expected it to be a greeting.",
                    "The pilot brought two cups of tea. They sat under the roof and listened to the water climb. Tomorrow, Ada thought, she would bring a candle and leave the torch in her pocket."),
        ]),
        Story(language: "ja", title: "雨あがりの駅", chapters: [
            Chapter("第一章　白い切符",
                    "雨がやむと、無人駅の屋根から落ちる雫の間隔が少しずつ長くなった。凛はベンチの隅に座り、線路の向こうで光る田んぼを見ていた。",
                    "足もとには、白い切符が一枚落ちていた。行き先の欄には何も書かれていない。裏返すと、小さな字で「次の晴れの日まで」とあった。"),
            Chapter("第二章　待合室",
                    "待合室の壁には、古い写真が掛かっていた。写っているのは同じ駅なのに、ホームの端に一本の桜がある。凛が見上げた窓の外には、その木の切り株だけが残っていた。",
                    "通りかかったおばあさんは写真の前で立ち止まった。「春になると、列車が来なくても、みんなここに集まったよ。」そう言って、濡れた傘を静かにたたんだ。"),
            Chapter("第三章　晴れの予感",
                    "雲の切れ目から日が差し、二本の線路が遠くまで光った。凛は切符の余白に、小さな桜を描いた。根も枝も、木の下で誰かを待つ人も描いた。",
                    "列車が来る音がした。凛は切符を写真の下に置いてホームに出た。振り向くと、おばあさんが窓辺でそれを手に取り、ゆっくり笑っていた。"),
        ]),
    ]
}

/// A stored ZIP for fixed, tiny, ASCII-named resources; no data descriptors, extras or ZIP64.
private struct SampleZIP {
    private var local = Data()
    private var central = Data()
    private var count: UInt16 = 0

    mutating func add(_ path: String, _ text: String) {
        let name = Data(path.utf8)
        let contents = Data(text.utf8)
        let size = UInt32(contents.count)
        let offset = UInt32(local.count)
        let crc = contents.reduce(UInt32.max) { checksum, byte in
            var word = checksum ^ UInt32(byte)
            for _ in 0..<8 {
                word = (word >> 1) ^ (word & 1 == 0 ? 0 : 0xEDB88320)
            }
            return word
        } ^ UInt32.max

        var header = Data()
        header.le(UInt16(20))   // extraction version 2.0
        header.le(UInt16(0))    // flags
        header.le(UInt16(0))    // stored
        header.le(UInt16(0))    // midnight
        header.le(UInt16(0x5A21)) // 2025-01-01 in MS-DOS date format
        header.le(crc)
        header.le(size)
        header.le(size)
        header.le(UInt16(name.count))
        header.le(UInt16(0))    // no extra field

        local.le(UInt32(0x04034B50))
        local.append(header)
        local.append(name)
        local.append(contents)

        central.le(UInt32(0x02014B50))
        central.le(UInt16(20)) // MS-DOS, version 2.0
        central.append(header)
        central.le(UInt16(0))  // no comment
        central.le(UInt16(0))  // single disk
        central.le(UInt16(0))  // internal attributes
        central.le(UInt32(0))  // external attributes
        central.le(offset)
        central.append(name)
        count += 1
    }

    func finish() -> Data {
        var zip = local
        zip.append(central)
        zip.le(UInt32(0x06054B50))
        zip.le(UInt16(0))
        zip.le(UInt16(0))
        zip.le(count)
        zip.le(count)
        zip.le(UInt32(central.count))
        zip.le(UInt32(local.count))
        zip.le(UInt16(0))
        return zip
    }
}

private extension Data {
    mutating func le<T: FixedWidthInteger>(_ value: T) {
        var bytes = value.littleEndian
        Swift.withUnsafeBytes(of: &bytes) { append(contentsOf: $0) }
    }
}
