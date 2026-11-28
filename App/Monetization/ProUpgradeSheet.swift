import DesignSystem
import MonetizationKit
import SwiftUI

/// The contextual upgrade sheet for one Pro feature, shown only after the user taps a Pro control.
/// It explains the feature with a live preview and leads to the full paywall.
@MainActor
struct ProUpgradeSheet: View {
    let feature: ProFeature
    @Environment(ProAccessStore.self) private var injected: ProAccessStore?
    @Environment(\.dismiss) private var dismiss

    private var store: ProAccessStore? { injected ?? ProAccessStore.current }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: ReadingSpacing.gutter) {
                    header
                    ProFeaturePreviewCard(feature: feature)
                    if store?.allows(feature) == true {
                        Label("이제 이 기능을 쓸 수 있어요.", systemImage: "checkmark.seal.fill")
                            .font(.headline)
                            .foregroundStyle(.green)
                    } else {
                        NavigationLink {
                            ProPaywallView(highlight: feature)
                        } label: {
                            Text("Pro 살펴보기")
                                .font(.headline)
                                .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget)
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityHint("평생 소장과 연간 패스를 비교하고 구매할 수 있어요.")
                    }
                    if store?.isFreePreviewEnabled == true {
                        Label("무료 모드 미리보기 중이에요. 설정의 Text View Pro에서 끄면 모든 기능이 다시 열려요.", systemImage: "eye")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ProPromiseFooter()
                }
                .padding(ReadingSpacing.gutter)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") { dismiss() }
                }
            }
        }
        .presentationDragIndicator(.visible)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: ReadingSpacing.item) {
            Image(systemName: feature.systemImage)
                .font(.title2.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 52, height: 52)
                .background(
                    LinearGradient(colors: [.orange, .pink], startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                ProBadge()
                Text(feature.title)
                    .font(.title2.weight(.bold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text(feature.summary)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// "광고 0% · 트래커 0%" and the promise that existing books stay readable.
struct ProPromiseFooter: View {
    var body: some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
            Label("광고 0% · 트래커 0%", systemImage: "hand.raised.fill")
                .font(.subheadline.weight(.semibold))
            Text("무료 버전에도 광고가 없어요. 이미 서재에 있는 책은 Pro가 아니어도 언제나 열고 읽을 수 있어요.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The interactive preview for a feature; pure SwiftUI drawing, no image assets.
@MainActor
struct ProFeaturePreviewCard: View {
    let feature: ProFeature

    var body: some View {
        Group {
            switch feature.preview {
            case .marginCrop: MarginCropComparison()
            case .typography: TypographyPreview(startsVertical: feature == .verticalText, showsColors: feature == .customThemes)
            case .iCloudSync: CloudSyncValuePreview()
            case .onDeviceAI: OnDeviceAIValuePreview()
            case .summary: FeatureGroupSummary(feature: feature)
            }
        }
        .padding(ReadingSpacing.item)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

// MARK: Margin crop

/// Before / after: drag the divider across a drawn comic page.
private struct MarginCropComparison: View {
    @State private var split = 0.5

    var body: some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.compact) {
            Text("끌어서 비교해 보세요")
                .font(.subheadline.weight(.semibold))
            GeometryReader { proxy in
                let width = proxy.size.width
                ZStack(alignment: .leading) {
                    ComicPageDrawing(cropped: true)
                    ComicPageDrawing(cropped: false)
                        .mask(alignment: .leading) {
                            Rectangle().frame(width: max(0, width * split))
                        }
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(width: 2)
                        .offset(x: width * split - 1)
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 28, height: 28)
                        .overlay(Image(systemName: "arrow.left.and.right").font(.caption.weight(.bold)).foregroundStyle(.white))
                        .offset(x: width * split - 14)
                }
                .overlay(alignment: .topLeading) { cornerLabel("원본") }
                .overlay(alignment: .topTrailing) { cornerLabel("여백 자르기") }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    split = min(1, max(0, value.location.x / max(width, 1)))
                })
            }
            .aspectRatio(0.72, contentMode: .fit)
            .frame(maxWidth: 320)
            .frame(maxWidth: .infinity)
            .accessibilityElement()
            .accessibilityLabel("여백 자르기 전후 비교")
            .accessibilityValue(Text("원본 \(Int((split * 100).rounded()))%"))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: split = min(1, split + 0.1)
                case .decrement: split = max(0, split - 0.1)
                @unknown default: break
                }
            }
            Text("왼쪽은 원래 쪽, 오른쪽은 빈 여백을 잘라 그림을 키운 모습이에요. 이웃 쪽과 크기를 맞춰 넘길 때도 튀지 않아요.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func cornerLabel(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(6)
    }
}

/// A comic page: three ink-bordered panels on paper, with or without the blank margins.
private struct ComicPageDrawing: View {
    let cropped: Bool

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let inset = cropped ? CGSize(width: size.width * 0.03, height: size.height * 0.03)
                : CGSize(width: size.width * 0.16, height: size.height * 0.13)
            let art = CGRect(origin: .zero, size: size).insetBy(dx: inset.width, dy: inset.height)
            let gutter = art.width * 0.03
            let top = CGRect(x: art.minX, y: art.minY, width: art.width, height: art.height * 0.45)
            let bottomY = top.maxY + gutter
            let bottomHeight = art.maxY - bottomY
            let left = CGRect(x: art.minX, y: bottomY, width: art.width * 0.55 - gutter / 2, height: bottomHeight)
            let right = CGRect(x: left.maxX + gutter, y: bottomY, width: art.maxX - left.maxX - gutter, height: bottomHeight)
            ZStack(alignment: .topLeading) {
                Color(red: 0.98, green: 0.96, blue: 0.91)
                panel(top, sky: Color(red: 0.55, green: 0.75, blue: 0.95)) { rect in
                    Path { path in
                        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
                        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.35, y: rect.minY + rect.height * 0.35))
                        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.6, y: rect.maxY - rect.height * 0.2))
                        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.8, y: rect.minY + rect.height * 0.5))
                        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
                        path.closeSubpath()
                    }
                    .fill(Color(red: 0.35, green: 0.55, blue: 0.4))
                }
                panel(left, sky: Color(red: 0.99, green: 0.85, blue: 0.7)) { rect in
                    Circle()
                        .fill(Color(red: 0.95, green: 0.55, blue: 0.3))
                        .frame(width: rect.width * 0.4, height: rect.width * 0.4)
                        .position(x: rect.midX, y: rect.midY)
                }
                panel(right, sky: Color(red: 0.85, green: 0.82, blue: 0.95)) { rect in
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.white)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.black, lineWidth: 1))
                        .frame(width: rect.width * 0.7, height: rect.height * 0.35)
                        .position(x: rect.midX, y: rect.minY + rect.height * 0.3)
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func panel<Content: View>(
        _ rect: CGRect, sky: Color, @ViewBuilder content: (CGRect) -> Content
    ) -> some View {
        let local = CGRect(origin: .zero, size: rect.size)
        return ZStack(alignment: .topLeading) {
            sky
            content(local)
        }
        .frame(width: rect.width, height: rect.height)
        .clipped()
        .overlay(Rectangle().stroke(Color.black, lineWidth: 1.5))
        .offset(x: rect.minX, y: rect.minY)
    }
}

// MARK: Fonts, vertical text and colors

private struct TypographyPreview: View {
    let showsColors: Bool
    @State private var vertical: Bool
    @State private var design = Font.Design.serif
    @State private var palette = 0

    init(startsVertical: Bool, showsColors: Bool) {
        self.showsColors = showsColors
        _vertical = State(initialValue: startsVertical)
    }

    private static let palettes: [(background: Color, text: Color)] = [
        (Color(red: 0.98, green: 0.96, blue: 0.9), Color(red: 0.2, green: 0.16, blue: 0.1)),
        (Color(red: 0.12, green: 0.2, blue: 0.18), Color(red: 0.85, green: 0.95, blue: 0.88)),
        (Color(red: 0.93, green: 0.9, blue: 0.98), Color(red: 0.25, green: 0.15, blue: 0.4)),
        (Color.black, Color(red: 1, green: 0.75, blue: 0.4)),
    ]

    private var sample: String {
        String(localized: "고요한 밤, 등불 아래에서 책장을 넘겨요. 글자는 위에서 아래로 흐르고 줄은 오른쪽에서 왼쪽으로 이어져요.")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.compact) {
            Picker("글 방향", selection: $vertical) {
                Text("가로쓰기").tag(false)
                Text("세로쓰기").tag(true)
            }
            .pickerStyle(.segmented)
            Picker("글꼴 맛보기", selection: $design) {
                Text("명조").tag(Font.Design.serif)
                Text("고딕").tag(Font.Design.default)
                Text("둥근").tag(Font.Design.rounded)
                Text("고정폭").tag(Font.Design.monospaced)
            }
            .pickerStyle(.segmented)
            if showsColors {
                HStack(spacing: ReadingSpacing.compact) {
                    Text("색 테마")
                        .font(.subheadline)
                    ForEach(Self.palettes.indices, id: \.self) { index in
                        Button {
                            palette = index
                        } label: {
                            Circle()
                                .fill(Self.palettes[index].background)
                                .overlay(Circle().fill(Self.palettes[index].text).padding(9))
                                .overlay(Circle().strokeBorder(palette == index ? Color.accentColor : Color.secondary.opacity(0.4),
                                                               lineWidth: palette == index ? 3 : 1))
                                .frame(width: 34, height: 34)
                                // The swatch stays small; the tap target meets the 44 pt minimum.
                                .frame(width: ReadingSpacing.minTouchTarget, height: ReadingSpacing.minTouchTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("색 테마 \(index + 1)"))
                        .accessibilityAddTraits(palette == index ? [.isSelected] : [])
                    }
                }
            }
            page
                .frame(maxWidth: .infinity)
                .frame(height: 230)
                .background(Self.palettes[palette].background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .foregroundStyle(Self.palettes[palette].text)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(vertical ? Text("세로쓰기 미리보기") : Text("가로쓰기 미리보기"))
                .accessibilityValue(Text(sample))
            Text("가져온 TTF·OTF 글꼴도 이렇게 텍스트와 전자책에 그대로 적용돼요.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var page: some View {
        let font = Font.system(size: 17, design: design)
        if vertical {
            // Columns run top to bottom; the first column is the rightmost.
            let columns = Self.columns(of: sample, length: 9)
            HStack(alignment: .top, spacing: 10) {
                ForEach(columns.indices.reversed(), id: \.self) { index in
                    VStack(spacing: 2) {
                        ForEach(Array(columns[index].enumerated()), id: \.offset) { _, character in
                            Text(verbatim: String(character))
                                .font(font)
                                .frame(width: 20, height: 20)
                        }
                    }
                }
            }
            .padding(ReadingSpacing.item)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        } else {
            Text(sample)
                .font(font)
                .lineSpacing(6)
                .padding(ReadingSpacing.item)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private static func columns(of text: String, length: Int) -> [[Character]] {
        let characters = Array(text.filter { $0 != " " })
        return stride(from: 0, to: characters.count, by: length).map {
            Array(characters[$0..<min($0 + length, characters.count)])
        }
    }
}

// MARK: iCloud sync

private struct CloudSyncValuePreview: View {
    @State private var progress = 0.42

    var body: some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.compact) {
            HStack(alignment: .center, spacing: ReadingSpacing.item) {
                device(width: 56, height: 100, label: "iPhone")
                Image(systemName: "arrow.left.arrow.right.circle.fill")
                    .font(.title)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                device(width: 120, height: 90, label: "iPad")
            }
            .frame(maxWidth: .infinity)
            Slider(value: $progress, in: 0...1) {
                Text("iPhone에서 읽은 위치")
            }
            .accessibilityValue(Text("\(Int((progress * 100).rounded()))%"))
            Text("iPhone에서 읽은 만큼 iPad도 같은 위치에서 이어서 열려요.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ValueBullet("bookmark", "읽은 위치·책갈피·주석·보기 설정")
            ValueBullet("folder", "폴더·태그·모음집과 읽기 기록")
            ValueBullet("icloud.and.arrow.down", "책 파일은 iCloud Drive로 필요할 때 내려받기")
            ValueBullet("lock", "비밀 서재의 책은 동기화하지 않아요")
        }
    }

    private func device(width: CGFloat, height: CGFloat, label: String) -> some View {
        VStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.primary.opacity(0.6), lineWidth: 2)
                .frame(width: width, height: height)
                .overlay(alignment: .bottom) {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.secondary.opacity(0.25))
                            Capsule().fill(Color.accentColor).frame(width: proxy.size.width * progress)
                        }
                    }
                    .frame(height: 5)
                    .padding(8)
                }
                .overlay {
                    Text(verbatim: "\(Int((progress * 100).rounded()))%")
                        .font(.caption.monospacedDigit().weight(.semibold))
                }
            Text(verbatim: label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .accessibilityHidden(true)
    }
}

// MARK: On-device AI

private struct OnDeviceAIValuePreview: View {
    @State private var translated = true
    @State private var sharpened = true

    var body: some View {
        VStack(alignment: .leading, spacing: ReadingSpacing.compact) {
            Toggle("번역 보기", isOn: $translated)
            Group {
                if translated {
                    Text("밤은 고요했고, 등불은 낮게 타오르고 있었어요.")
                } else {
                    Text(verbatim: "The night was quiet, and the lamp burned low.")
                }
            }
            .font(.body.weight(.medium))
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .padding(ReadingSpacing.compact)
            .background(Color(uiColor: .tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
            Toggle("AI 선명화", isOn: $sharpened)
            HStack(spacing: 6) {
                ForEach(0..<4, id: \.self) { index in
                    Image(systemName: ["star.fill", "moon.fill", "leaf.fill", "flame.fill"][index])
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .blur(radius: sharpened ? 0 : 2.5)
                }
            }
            .background(Color(uiColor: .tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityHidden(true)
            ValueBullet("cpu", "모든 처리는 기기 안에서만 해요")
            ValueBullet("rectangle.and.text.magnifyingglass", "한 컷씩 확대하고 흐린 만화는 선명하게")
            ValueBullet("lock", "비밀 서재 책의 결과는 저장하지 않아요")
        }
    }
}

// MARK: Summary

private struct FeatureGroupSummary: View {
    let feature: ProFeature

    var body: some View {
        let group = ProFeatureGroup.allCases.first { $0.features.contains(feature) }
        VStack(alignment: .leading, spacing: ReadingSpacing.compact) {
            Text("이 영역의 Pro 기능")
                .font(.subheadline.weight(.semibold))
            ForEach(group?.features ?? [feature]) { item in
                Label {
                    Text(item.title)
                        .fontWeight(item == feature ? .semibold : .regular)
                } icon: {
                    Image(systemName: item.systemImage)
                        .foregroundStyle(item == feature ? Color.accentColor : Color.secondary)
                }
            }
        }
    }
}

private struct ValueBullet: View {
    let systemImage: String
    let text: LocalizedStringKey

    init(_ systemImage: String, _ text: LocalizedStringKey) {
        self.systemImage = systemImage
        self.text = text
    }

    var body: some View {
        Label {
            Text(text)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: systemImage)
                .foregroundStyle(Color.accentColor)
        }
    }
}
