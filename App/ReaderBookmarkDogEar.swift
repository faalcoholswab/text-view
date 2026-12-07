import SwiftUI

struct ReaderBookmarkDogEar: View {
    var isBookmarked: Bool
    var accentColor: Color = .accentColor
    var onTap: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if isBookmarked {
                if let onTap {
                    Button(action: onTap) {
                        ribbon
                            .frame(width: 44, height: 44, alignment: .topTrailing)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("책갈피 전환")
                    .accessibilityAddTraits(.isSelected)
                } else {
                    ribbon
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
        .transition(.opacity)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isBookmarked)
    }

    private var ribbon: some View {
        ZStack {
            ReaderDogEarShape(fold: false).fill(accentColor)
            ReaderDogEarShape(fold: true).fill(.white.opacity(0.26))
        }
        .frame(width: 32, height: 32)
        .flipsForRightToLeftLayoutDirection(true)
    }
}

struct ReaderBookmarkCornerTarget: View {
    var isEnabled: Bool = true
    var isBookmarked: Bool
    var showsUnmarkedIcon: Bool
    var accentColor: Color = .accentColor
    var onToggle: () -> Void

    var body: some View {
        if isEnabled {
            Button(action: onToggle) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "bookmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(accentColor)
                        .padding(8)
                        .opacity(!isBookmarked && showsUnmarkedIcon ? 1 : 0)
                    ReaderBookmarkDogEar(isBookmarked: isBookmarked, accentColor: accentColor)
                }
                .frame(width: 52, height: 52, alignment: .topTrailing)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("책갈피 전환")
            .accessibilityAddTraits(isBookmarked ? .isSelected : [])
        }
    }
}

private struct ReaderDogEarShape: Shape {
    let fold: Bool

    func path(in rect: CGRect) -> Path {
        let topRight = CGPoint(x: rect.maxX, y: rect.minY)
        let bottomRight = CGPoint(x: rect.maxX, y: rect.maxY)
        return Path { path in
            if fold {
                path.move(to: CGPoint(x: rect.midX, y: rect.midY))
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
                path.addLine(to: bottomRight)
            } else {
                path.move(to: CGPoint(x: rect.minX, y: rect.minY))
                path.addLine(to: topRight)
                path.addLine(to: bottomRight)
            }
            path.closeSubpath()
        }
    }
}
