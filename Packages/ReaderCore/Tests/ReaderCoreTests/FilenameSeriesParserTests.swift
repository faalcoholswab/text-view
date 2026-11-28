import ReaderCore
import XCTest

final class FilenameSeriesParserTests: XCTestCase {
    private func assertSeries(
        _ filename: String, _ title: String, _ number: Double, _ label: String, rangeEnd: Double? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(
            FilenameSeriesParser.parse(filename),
            SeriesInfo(seriesTitle: title, volumeNumber: number, volumeLabel: label, volumeRangeEnd: rangeEnd),
            filename, file: file, line: line
        )
    }

    func testKoreanVolumesAndEpisodes() {
        assertSeries("나 혼자만 레벨업 03권.cbz", "나 혼자만 레벨업", 3, "03권")
        assertSeries("[작가] 제목 제12권 완결.txt", "제목", 12, "제12권")
        assertSeries("전지적 독자 시점 125화.txt", "전지적 독자 시점", 125, "125화")
        assertSeries("전지적 독자 시점 제7화.txt", "전지적 독자 시점", 7, "제7화")
        assertSeries("나 혼자만 레벨업 12.5권.txt", "나 혼자만 레벨업", 12.5, "12.5권")
        assertSeries("제목 12권완결.txt", "제목", 12, "12권")
        // `제` inside a word is part of the title, not the 제N권 prefix.
        assertSeries("황제 3권.txt", "황제", 3, "3권")
        assertSeries("[원피스] 01권.zip", "원피스", 1, "01권")
    }

    func testRangesAndOmnibus() {
        assertSeries("시리즈명 1-5권 합본.txt", "시리즈명", 1, "1-5권", rangeEnd: 5)
        assertSeries("시리즈명 1~5권.txt", "시리즈명", 1, "1~5권", rangeEnd: 5)
        assertSeries("시리즈명 1권-5권 합본.txt", "시리즈명", 1, "1권-5권", rangeEnd: 5)
        assertSeries("제목 (1~200화).txt", "제목", 1, "1~200화", rangeEnd: 200)
        assertSeries("Title Vol.1-3.epub", "Title", 1, "Vol.1-3", rangeEnd: 3)
        // A prefixed range keeps its end when the unit repeats.
        assertSeries("시리즈명 제1권-5권 합본.txt", "시리즈명", 1, "제1권-5권", rangeEnd: 5)
        assertSeries("シリーズ 第1巻-5巻.zip", "シリーズ", 1, "第1巻-5巻", rangeEnd: 5)
        assertSeries("シリーズ 第1巻~第5巻.zip", "シリーズ", 1, "第1巻~第5巻", rangeEnd: 5)
        assertSeries("시리즈명 제1-5권.txt", "시리즈명", 1, "제1-5권", rangeEnd: 5)
        // A reversed range keeps its first number only.
        assertSeries("시리즈명 5-1권.txt", "시리즈명", 5, "5-1권")
    }

    func testJapaneseAndChineseMarkers() {
        assertSeries("進撃の巨人 第34巻.zip", "進撃の巨人", 34, "第34巻")
        assertSeries("ワンピース 105巻 完.cbz", "ワンピース", 105, "105巻")
        assertSeries("魔法少女 第05話.cbz", "魔法少女", 5, "第05話")
        assertSeries("【完結】転生したらスライム 第3巻.epub", "転生したらスライム", 3, "第3巻")
        assertSeries("斗破苍穹 第12卷.txt", "斗破苍穹", 12, "第12卷")
        // Full-width digits and letters are read through NFKC.
        assertSeries("ＦＵＬＬ ３巻.cbz", "FULL", 3, "3巻")
    }

    func testEnglishMarkers() {
        assertSeries("Title Vol.02.epub", "Title", 2, "Vol.02")
        assertSeries("Title_v14.cbz", "Title", 14, "v14")
        assertSeries("TITLE VOL 4.cbz", "TITLE", 4, "VOL 4")
        assertSeries("Title Volume 7 - The Subtitle.epub", "Title", 7, "Volume 7")
        assertSeries("Solo Leveling Ch.110.cbz", "Solo Leveling", 110, "Ch.110")
        assertSeries("Solo Leveling Chapter 12.5.txt", "Solo Leveling", 12.5, "Chapter 12.5")
        assertSeries("Some Show Ep 3.txt", "Some Show", 3, "Ep 3")
        assertSeries("[Group] Some Manga - Vol.03 [END].cbz", "Some Manga", 3, "Vol.03")
        assertSeries("Some Manga v05 (2019) (Digital) (Scanlator).cbz", "Some Manga", 5, "v05")
    }

    func testVolumeMarkerWinsOverEpisodeAndLeftmostWinsWithinAKind() {
        assertSeries("제목 3권 12화.txt", "제목", 3, "3권")
        assertSeries("Title Ch.5 Vol.2.cbz", "Title", 2, "Vol.2")
        assertSeries("Title Vol.2 Vol.9.cbz", "Title", 2, "Vol.2")
    }

    func testTitleFallsBackToTextAfterTheMarkerAndPathsAreIgnored() {
        assertSeries("03권 제목.txt", "제목", 3, "03권")
        assertSeries("Downloads/만화/제목 2권.zip", "제목", 2, "2권")
        assertSeries("제목 3권 END.txt", "제목", 3, "3권")
    }

    func testReturnsNilWithoutAVolumeSignal() {
        for name in [
            "", "Fahrenheit 451.epub", "1984.txt", "그냥 소설.txt", "Chapter House.epub", "Volvo 240 manual.pdf",
            "Covid19 notes.txt", "Steins;Gate 0.epub", "제목 완결.txt", "[작가] 제목 (2020).txt",
            "Report v.final.pdf", "제목 3부작.txt",
        ] {
            XCTAssertNil(FilenameSeriesParser.parse(name), name)
        }
    }

    func testReturnsNilWhenOnlyAMarkerRemains() {
        XCTAssertNil(FilenameSeriesParser.parse("03권.txt"))
        XCTAssertNil(FilenameSeriesParser.parse("Vol.2 완결.cbz"))
    }

    func testParsingIsDeterministic() {
        let name = "[작가] 제목 제12권 완결.txt"
        XCTAssertEqual(Set((0..<20).map { _ in FilenameSeriesParser.parse(name) }).count, 1)
    }
}
