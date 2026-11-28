import CoreText
import DesignSystem
import MonetizationKit
import ReaderCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
struct FontPickerView: View {
    let store: ViewerSettingsStore
    @Environment(\.dismiss) private var dismiss
    @State private var fonts = UserFontManager.shared
    @State private var showsImporter = false
    @State private var showsSystemPicker = false
    @State private var removal: UserFontRecord?
    @State private var showsRemoval = false
    @State private var errorMessage: String?
    @State private var showsError = false
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?

    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade) }

    private static let fontTypes = UserFontFormat.allCases.compactMap {
        UTType(filenameExtension: $0.rawValue, conformingTo: .font)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        showsSystemPicker = true
                    } label: {
                        Label("시스템 글꼴 선택", systemImage: "textformat")
                            .frame(minHeight: ReadingSpacing.minTouchTarget)
                    }
                    Button {
                        // Already imported fonts stay selectable below; only adding one is Pro.
                        pro.run(.customFonts) { showsImporter = true }
                    } label: {
                        ProLockedLabel("파일에서 글꼴 가져오기", systemImage: "square.and.arrow.down", locked: pro.isLocked(.customFonts))
                            .frame(minHeight: ReadingSpacing.minTouchTarget)
                    }
                    .disabled(fonts.isChanging)
                    if fonts.isChanging {
                        ProgressView("글꼴 처리 중")
                    } else if !fonts.isReady {
                        ProgressView("저장한 글꼴 불러오는 중")
                    } else if fonts.records.isEmpty {
                        Text("가져온 글꼴이 없어요.")
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("글꼴 추가")
                } footer: {
                    Text("TTF, OTF, TTC 파일을 32MB까지 가져올 수 있어요. 가져온 글꼴은 텍스트와 전자책에 적용돼요.")
                }
                ForEach(fonts.records) { record in
                    importedFontSection(record)
                }
            }
            .navigationTitle("글꼴 선택")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("완료") { dismiss() }
                }
            }
        }
        .task { await fonts.registerSavedFonts(clearingIn: store) }
        .proUpgradeSheet($upgrade)
        .fileImporter(isPresented: $showsImporter, allowedContentTypes: Self.fontTypes) { result in
            switch result {
            case .success(let url):
                Task {
                    do { try await fonts.importFont(from: url) }
                    catch { presentError(error, fallback: String(localized: "파일에서 글꼴을 가져오지 못했어요.")) }
                }
            case .failure(let error):
                presentError(error, fallback: String(localized: "선택한 파일을 열지 못했어요."))
            }
        }
        .sheet(isPresented: $showsSystemPicker) {
            SystemFontPicker { name in
                if let name { store.value.text.customFontName = name }
                showsSystemPicker = false
            }
        }
        .alert("가져온 글꼴 삭제", isPresented: $showsRemoval, presenting: removal) { record in
            Button("삭제", role: .destructive) {
                Task {
                    do { try await fonts.remove(record, from: store) }
                    catch { presentError(error, fallback: String(localized: "글꼴을 삭제하지 못했어요.")) }
                }
            }
            Button("취소", role: .cancel) {}
        } message: { record in
            Text("‘\(record.displayName)’을 삭제해요. 이 글꼴을 쓰는 설정은 기본 글꼴로 돌아가요.")
        }
        .alert("글꼴 작업 실패", isPresented: $showsError) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    @ViewBuilder
    private func importedFontSection(_ record: UserFontRecord) -> some View {
        Section {
            if let first = record.postScriptNames.first, fonts.registeredRecord(for: first) != nil {
                ForEach(record.postScriptNames, id: \.self) { name in
                    faceRow(name)
                }
            } else {
                Text("이 글꼴을 사용할 수 없어요.")
                    .foregroundStyle(.secondary)
            }
            Button(role: .destructive) {
                removal = record
                showsRemoval = true
            } label: {
                Label("가져온 글꼴 삭제", systemImage: "trash")
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
            }
            .accessibilityLabel(Text("\(record.displayName) 삭제"))
            .disabled(fonts.isChanging)
        } header: {
            Text(verbatim: record.displayName)
        }
    }

    @ViewBuilder
    private func faceRow(_ name: String) -> some View {
        let selected = store.value.text.customFontName == name
        let displayName = ReaderFont.resolve(name).map { ReaderFont.displayName(of: $0) } ?? name
        Button {
            store.value.text.customFontName = name
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                    Text(verbatim: displayName)
                        .foregroundStyle(.primary)
                    Text(verbatim: "가나다라마 · Aa Bb 123")
                        .font(.custom(name, size: 21, relativeTo: .body))
                        .foregroundStyle(.primary)
                        .accessibilityHidden(true)
                }
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: ReadingSpacing.minTouchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityHint("이 글꼴을 읽기 화면에 적용해요.")
        .disabled(fonts.isChanging)
    }

    private func presentError(_ error: Error, fallback: String) {
        switch error {
        case let error as UserFontImportError:
            errorMessage = error.errorDescription
        case let error as UserFontMetadata.ValidationError:
            switch error {
            case .fileTooLarge: errorMessage = String(localized: "32MB 이하의 글꼴 파일을 선택해 주세요.")
            case .extensionMismatch(let expected):
                errorMessage = String(localized: "파일 내용이 확장자와 다르네요. .\(expected.rawValue) 글꼴 파일을 선택해 주세요.")
            case .fileTooShort, .invalidMagic, .unsupportedExtension:
                errorMessage = String(localized: "올바른 TTF, OTF 또는 TTC 글꼴 파일을 선택해 주세요.")
            }
        default:
            errorMessage = fallback
        }
        showsError = true
    }
}

@MainActor
private struct SystemFontPicker: UIViewControllerRepresentable {
    var onFinish: (String?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onFinish: onFinish)
    }

    func makeUIViewController(context: Context) -> UIFontPickerViewController {
        let configuration = UIFontPickerViewController.Configuration()
        configuration.includeFaces = true
        let picker = UIFontPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIFontPickerViewController, context: Context) {
        context.coordinator.onFinish = onFinish
    }

    @MainActor
    final class Coordinator: NSObject, UIFontPickerViewControllerDelegate {
        var onFinish: (String?) -> Void

        init(onFinish: @escaping (String?) -> Void) {
            self.onFinish = onFinish
        }

        func fontPickerViewControllerDidPickFont(_ viewController: UIFontPickerViewController) {
            onFinish(viewController.selectedFontDescriptor?.postscriptName)
        }

        func fontPickerViewControllerDidCancel(_ viewController: UIFontPickerViewController) {
            onFinish(nil)
        }
    }
}

@MainActor
enum ReaderFont {
    static func resolve(_ postScriptName: String?, size: CGFloat = 17) -> UIFont? {
        guard let postScriptName, !UserFontManager.shared.blocksSystemLookup(for: postScriptName) else { return nil }
        // UIFont also resolves process-registered faces; keep the PostScript name, not the family.
        return UIFont(name: postScriptName, size: size)
    }

    static func importedRecord(for postScriptName: String?) -> UserFontRecord? {
        guard let postScriptName else { return nil }
        return UserFontManager.shared.registeredRecord(for: postScriptName)
    }

    static func displayName(of font: UIFont) -> String {
        CTFontCopyDisplayName(font as CTFont) as String
    }

    /// Resolves a reader font with the same custom-font weight matching and system fallback rules
    /// used by the text viewer.
    static func resolvedUIFont(for settings: ViewerSettings.Text, size: CGFloat) -> UIFont {
        let weight: UIFont.Weight
        let openTypeWeight: Int
        switch settings.fontWeight {
        case .light: (weight, openTypeWeight) = (.light, 300)
        case .regular: (weight, openTypeWeight) = (.regular, 400)
        case .medium: (weight, openTypeWeight) = (.medium, 500)
        case .semibold: (weight, openTypeWeight) = (.semibold, 600)
        case .bold: (weight, openTypeWeight) = (.bold, 700)
        }
        if let custom = resolve(settings.customFontName, size: size) {
            return customFont(custom, weight: openTypeWeight, matchFamily: importedRecord(for: settings.customFontName) == nil)
        }
        let system = UIFont.systemFont(ofSize: size, weight: weight)
        let design: UIFontDescriptor.SystemDesign
        switch settings.fontStyle {
        case .system: return system
        case .monospaced: return UIFont.monospacedSystemFont(ofSize: size, weight: weight)
        case .serif: design = .serif
        case .rounded: design = .rounded
        }
        return system.fontDescriptor.withDesign(design).map { UIFont(descriptor: $0, size: size) } ?? system
    }

    private static func customFont(_ original: UIFont, weight: Int, matchFamily: Bool) -> UIFont {
        let font = original as CTFont
        let axes = CTFontCopyVariationAxes(font) as? [[String: Any]]
        let variation = axes?.first {
            ($0[kCTFontVariationAxisIdentifierKey as String] as? NSNumber)?.intValue == 0x77676874 // 'wght'
        }
        if let variation,
           let id = variation[kCTFontVariationAxisIdentifierKey as String] as? NSNumber,
           let minimum = variation[kCTFontVariationAxisMinimumValueKey as String] as? NSNumber,
           let maximum = variation[kCTFontVariationAxisMaximumValueKey as String] as? NSNumber,
           minimum.doubleValue <= Double(weight), Double(weight) <= maximum.doubleValue {
            let descriptor = CTFontDescriptorCreateCopyWithVariation(
                CTFontCopyFontDescriptor(font), id as CFNumber, CGFloat(weight)
            )
            return CTFontCreateWithFontDescriptor(descriptor, original.pointSize, nil) as UIFont
        }

        // An imported collection face is an explicit choice; never substitute its static sibling.
        if !matchFamily || weightClass(of: original) == weight { return original }
        let shapeMask: UIFontDescriptor.SymbolicTraits = [.traitItalic, .traitCondensed, .traitExpanded]
        let shape = original.fontDescriptor.symbolicTraits.intersection(shapeMask)
        for name in UIFont.fontNames(forFamilyName: original.familyName) {
            guard let candidate = UIFont(name: name, size: original.pointSize),
                  candidate.fontDescriptor.symbolicTraits.intersection(shapeMask) == shape,
                  weightClass(of: candidate) == weight else { continue }
            return candidate
        }
        return original
    }

    private static func weightClass(of font: UIFont) -> Int? {
        guard let raw = CTFontCopyTable(font as CTFont, CTFontTableTag(kCTFontTableOS2), []) else { return nil }
        let table = raw as Data
        // OpenType OS/2 stores usWeightClass as a big-endian UInt16 at byte 4.
        guard table.count >= 6 else { return nil }
        return (Int(table[4]) << 8) | Int(table[5])
    }
}
