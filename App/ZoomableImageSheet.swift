import CoreGraphics
import DesignSystem
import Foundation
import ImageIO
import SwiftUI
import UIKit
import WebKit

@MainActor
struct ZoomableImageSheet: View {
    let item: EPUBZoomItem
    let select: @MainActor (Int) -> Void
    let close: @MainActor () -> Void
    @ScaledMetric(relativeTo: .title3) private var scaledCloseButtonSize: CGFloat = 44
    @State private var showControls = true
    @State private var scrubbing = false
    @State private var scrubIndex = 0.0

    private var closeButtonSize: CGFloat {
        min(max(scaledCloseButtonSize, ReadingSpacing.minTouchTarget), 60)
    }

    private var topClearance: CGFloat {
        closeButtonSize + ReadingSpacing.gutter * 2
    }

    private var currentIsVector: Bool {
        let phase = item.isGallery ? item.phase(at: item.currentIndex) : item.phase
        if case .vector = phase { return true }
        return false
    }

    private var controlsShown: Bool {
        showControls || currentIsVector
    }

    private var shownIndex: Int {
        guard !item.entries.isEmpty else { return 0 }
        let raw = scrubbing ? Int(scrubIndex.rounded()) : item.currentIndex
        return min(max(raw, 0), item.entries.count - 1)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if item.isGallery {
                galleryPager
            } else {
                ZoomableImagePage(
                    phase: item.phase,
                    isCurrent: true,
                    topClearance: topClearance,
                    onSingleTap: toggleControls
                )
            }
            controlsOverlay
        }
        .environment(\.colorScheme, .dark)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) {
            close()
        }
    }

    private var galleryPager: some View {
        TabView(selection: Binding(
            get: { item.currentIndex },
            set: { select($0) }
        )) {
            ForEach(item.entries.indices, id: \.self) { index in
                Group {
                    if abs(index - item.currentIndex) <= 2 {
                        ZoomableImagePage(
                            phase: item.phase(at: index),
                            isCurrent: index == item.currentIndex,
                            topClearance: topClearance,
                            onSingleTap: toggleControls
                        )
                    } else {
                        Color.clear
                    }
                }
                .tag(index)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .ignoresSafeArea()
    }

    private var controlsOverlay: some View {
        VStack(spacing: 0) {
            HStack(spacing: ReadingSpacing.compact) {
                if item.isGallery {
                    Text(verbatim: "\(shownIndex + 1) / \(item.entries.count)")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, ReadingSpacing.item)
                        .frame(minHeight: closeButtonSize)
                        .background(.ultraThinMaterial, in: Capsule())
                        .accessibilityLabel("전체 \(item.entries.count)개 그림 중 \(shownIndex + 1)번째")
                }
                Spacer(minLength: 0)
                Button {
                    close()
                } label: {
                    Image(systemName: "xmark")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(minWidth: closeButtonSize, minHeight: closeButtonSize)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .keyboardShortcut(.escape, modifiers: [])
                .accessibilityLabel("그림 닫기")
                .accessibilityHint("그림 전체 화면을 닫고 책으로 돌아가요.")
            }
            .padding(ReadingSpacing.gutter)
            Spacer(minLength: 0)
            if item.isGallery {
                bottomBar
                    .padding(.horizontal, ReadingSpacing.gutter)
                    .padding(.bottom, ReadingSpacing.gutter)
            }
        }
        .opacity(controlsShown ? 1 : 0)
        .allowsHitTesting(controlsShown)
        .animation(.easeInOut(duration: 0.18), value: controlsShown)
    }

    private var bottomBar: some View {
        let count = item.entries.count
        return HStack(spacing: ReadingSpacing.compact) {
            Button {
                select(item.currentIndex - 1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
            }
            .disabled(item.currentIndex <= 0)
            .keyboardShortcut(.leftArrow, modifiers: [])
            .accessibilityLabel("이전 그림")
            .accessibilityHint("책의 이전 그림으로 이동해요.")

            if count > 2 {
                Slider(
                    value: Binding(
                        get: { scrubbing ? scrubIndex : Double(item.currentIndex) },
                        set: { value in
                            if scrubbing {
                                scrubIndex = value
                            } else {
                                select(Int(value.rounded()))
                            }
                        }
                    ),
                    in: 0...Double(count - 1),
                    step: 1,
                    onEditingChanged: { editing in
                        if editing { scrubIndex = Double(item.currentIndex) }
                        scrubbing = editing
                        if !editing { select(Int(scrubIndex.rounded())) }
                    }
                )
                .tint(.white)
                .frame(minHeight: ReadingSpacing.minTouchTarget)
                .accessibilityLabel("그림 이동")
                .accessibilityValue("전체 \(count)개 중 \(shownIndex + 1)번째")
            } else {
                Spacer(minLength: 0)
            }

            Button {
                select(item.currentIndex + 1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
            }
            .disabled(item.currentIndex >= count - 1)
            .keyboardShortcut(.rightArrow, modifiers: [])
            .accessibilityLabel("다음 그림")
            .accessibilityHint("책의 다음 그림으로 이동해요.")
        }
        .padding(.horizontal, ReadingSpacing.compact)
        .background(.ultraThinMaterial, in: Capsule())
    }

    private func toggleControls() {
        showControls.toggle()
    }
}

@MainActor
private struct ZoomableImagePage: View {
    let phase: EPUBZoomItem.Phase
    let isCurrent: Bool
    let topClearance: CGFloat
    let onSingleTap: @MainActor () -> Void

    var body: some View {
        switch phase {
        case .loading:
            ProgressView("그림을 불러오는 중…")
                .tint(.white)
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture(perform: onSingleTap)
                .accessibilityLabel("그림을 불러오는 중이에요")
        case let .ready(image):
            ZoomingImageView(image: image, isCurrent: isCurrent, onSingleTap: onSingleTap)
                .ignoresSafeArea()
        case let .vector(vector):
            EPUBVectorZoomPanel(vector: vector, topClearance: topClearance)
        case let .failed(message):
            ScrollView {
                Text(message)
                    .font(ReadingTypography.body)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, ReadingSpacing.gutter)
                    .padding(.top, topClearance)
                    .padding(.bottom, ReadingSpacing.gutter)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("오류: \(message)")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture(perform: onSingleTap)
        }
    }
}

@MainActor
private struct ZoomingImageView: UIViewRepresentable {
    let image: UIImage
    let isCurrent: Bool
    let onSingleTap: @MainActor () -> Void

    func makeUIView(context: Context) -> ZoomingImageScrollView {
        let view = ZoomingImageScrollView(image: image)
        view.onSingleTap = onSingleTap
        return view
    }

    func updateUIView(_ view: ZoomingImageScrollView, context: Context) {
        view.onSingleTap = onSingleTap
        view.display(image)
        if !isCurrent { view.resetZoomIfNeeded() }
    }
}

final class ZoomingImageScrollView: UIScrollView, UIScrollViewDelegate {
    private let imageView = UIImageView()
    private var fittedBounds: CGSize = .zero
    var onSingleTap: (@MainActor () -> Void)?

    init(image: UIImage) {
        super.init(frame: .zero)
        delegate = self
        backgroundColor = .clear
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .fast
        bouncesZoom = true
        imageView.contentMode = .scaleAspectFit
        imageView.isAccessibilityElement = true
        imageView.accessibilityLabel = String(localized: "확대해서 보는 그림")
        imageView.accessibilityHint = String(localized: "두 번 탭하거나 두 손가락으로 벌려 확대하거나 축소할 수 있어요.")
        imageView.accessibilityTraits = .image
        addSubview(imageView)
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(singleTapped))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        addGestureRecognizer(singleTap)
        display(image)
    }

    required init?(coder: NSCoder) {
        return nil
    }

    func display(_ image: UIImage) {
        guard imageView.image !== image else { return }
        zoomScale = 1
        imageView.image = image
        imageView.frame = CGRect(origin: .zero, size: image.size)
        contentSize = image.size
        fittedBounds = .zero
        setNeedsLayout()
    }

    func resetZoomIfNeeded() {
        guard minimumZoomScale > 0, zoomScale > minimumZoomScale * 1.01 else { return }
        setZoomScale(minimumZoomScale, animated: false)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != fittedBounds {
            fittedBounds = bounds.size
            updateZoomScales()
        }
        centerImage()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerImage()
        updateAccessibilityZoomValue()
    }

    private func updateZoomScales() {
        guard let size = imageView.image?.size, size.width > 0, size.height > 0,
              bounds.width > 0, bounds.height > 0 else { return }
        let fit = min(bounds.width / size.width, bounds.height / size.height)
        let wasFitted = zoomScale <= minimumZoomScale + 0.001
        minimumZoomScale = fit
        maximumZoomScale = max(fit * 4, 2)
        if wasFitted || zoomScale < fit { zoomScale = fit }
        updateAccessibilityZoomValue()
    }

    private func updateAccessibilityZoomValue() {
        guard minimumZoomScale > 0 else {
            imageView.accessibilityValue = nil
            return
        }
        let factor = zoomScale / minimumZoomScale
        if factor <= 1.05 {
            imageView.accessibilityValue = String(localized: "화면에 맞춤")
        } else {
            let zoom = Double(factor).formatted(.number.precision(.fractionLength(1)))
            imageView.accessibilityValue = String(localized: "\(zoom)배 확대됨")
        }
    }

    private func centerImage() {
        let size = imageView.frame.size
        let horizontal = max(0, (bounds.width - size.width) / 2)
        let vertical = max(0, (bounds.height - size.height) / 2)
        let inset = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
        if contentInset != inset { contentInset = inset }
    }

    @objc private func singleTapped() {
        onSingleTap?()
    }

    @objc private func doubleTapped(_ recognizer: UITapGestureRecognizer) {
        let animated = !UIAccessibility.isReduceMotionEnabled
        if zoomScale > minimumZoomScale * 1.05 {
            setZoomScale(minimumZoomScale, animated: animated)
            return
        }
        let scale = min(maximumZoomScale, minimumZoomScale * 2.5)
        let point = recognizer.location(in: imageView)
        let size = CGSize(width: bounds.width / scale, height: bounds.height / scale)
        zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height),
             animated: animated)
    }
}

@MainActor
private struct EPUBVectorZoomPanel: View {
    let vector: EPUBVectorImage
    let topClearance: CGFloat
    @State private var failure: String?

    var body: some View {
        if let failure {
            ScrollView {
                Text(failure)
                    .font(ReadingTypography.body)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, ReadingSpacing.gutter)
                    .padding(.top, topClearance)
                    .padding(.bottom, ReadingSpacing.gutter)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("오류: \(failure)")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            EPUBVectorWebView(vector: vector) { failure = $0 }
                .accessibilityLabel("확대해서 보는 그림")
                .accessibilityHint("두 번 탭하거나 두 손가락으로 벌려 확대하거나 축소할 수 있어요.")
                .ignoresSafeArea(edges: .bottom)
        }
    }
}

@MainActor
private struct EPUBVectorWebView: UIViewRepresentable {
    let vector: EPUBVectorImage
    let fail: @MainActor (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(vector: vector, fail: fail) }

    func makeUIView(context: Context) -> WKWebView {
        context.coordinator.makeWebView()
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.detach(webView)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private let vector: EPUBVectorImage
        private let fail: @MainActor (String) -> Void
        private let schemeHandler: EPUBSchemeHandler
        private let contentController = WKUserContentController()
        private weak var webView: WKWebView?
        private var started = false

        init(vector: EPUBVectorImage, fail: @escaping @MainActor (String) -> Void) {
            self.vector = vector
            self.fail = fail
            schemeHandler = EPUBSchemeHandler(server: vector.server)
        }

        func makeWebView() -> WKWebView {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            configuration.setURLSchemeHandler(schemeHandler, forURLScheme: EPUBContentServer.scheme)
            configuration.defaultWebpagePreferences.allowsContentJavaScript = false
            configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
            configuration.dataDetectorTypes = []
            configuration.allowsInlineMediaPlayback = false
            configuration.mediaTypesRequiringUserActionForPlayback = .all
            configuration.allowsAirPlayForMediaPlayback = false
            configuration.allowsPictureInPictureMediaPlayback = false
            configuration.userContentController = contentController
            let webView = WKWebView(frame: .zero, configuration: configuration)
            webView.navigationDelegate = self
            webView.uiDelegate = self
            webView.allowsLinkPreview = false
            webView.allowsBackForwardNavigationGestures = false
            webView.isOpaque = true
            webView.backgroundColor = .white
            webView.scrollView.backgroundColor = .white
            self.webView = webView
            Task { [weak self] in
                let list = await EPUBContentRules.ruleList()
                guard let self, let webView = self.webView else { return }
                guard let list else {
                    fail(String(localized: "그림을 안전하게 표시하는 보호 규칙을 준비하지 못해 크게 볼 수 없어요."))
                    return
                }
                contentController.add(list)
                started = true
                webView.load(URLRequest(url: vector.url))
            }
            return webView
        }

        func detach(_ webView: WKWebView) {
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            contentController.removeAllContentRuleLists()
            schemeHandler.close()
            self.webView = nil
        }

        func webView(
            _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, preferences: WKWebpagePreferences
        ) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
            preferences.allowsContentJavaScript = false
            guard started, navigationAction.targetFrame?.isMainFrame == true, navigationAction.navigationType == .other,
                  navigationAction.request.url == vector.url else { return (.cancel, preferences) }
            started = false
            return (.allow, preferences)
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            nil
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            navigationFailed(error)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            navigationFailed(error)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            fail(String(localized: "그림을 표시하지 못했어요."))
        }

        private func navigationFailed(_ error: Error) {
            let failure = error as NSError
            if failure.domain == NSURLErrorDomain && failure.code == NSURLErrorCancelled { return }
            if failure.domain == "WebKitErrorDomain" && failure.code == 102 { return }
            fail(String(localized: "그림을 표시하지 못했어요. 그림 파일이 손상되었을 수 있어요."))
        }
    }
}

enum EPUBImageDecoder {
    static func downsample(_ data: Data, maxPixelSize: Int, scale: CGFloat) -> UIImage? {
        autoreleasepool {
            let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
                  CGImageSourceGetCount(source) > 0 else { return nil }
            var longest = CGFloat(max(maxPixelSize, 1))
            if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
               let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
               width > 0, height > 0 {
                let side = CGFloat(max(width, height))
                let factor = min(1, longest / side)
                longest = side * factor
                let area = CGFloat(width * height) * factor * factor
                if area > ComicImageDecoder.maxDecodedPixels {
                    longest *= (ComicImageDecoder.maxDecodedPixels / area).squareRoot()
                }
            }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: max(1, Int(min(longest, ComicImageDecoder.maxDecodedSide).rounded(.up))),
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            return UIImage(cgImage: image, scale: max(scale, 1), orientation: .up)
        }
    }
}
