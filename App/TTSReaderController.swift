import AVFoundation
import Darwin
import Foundation
import MediaPlayer
import MonetizationKit
import NaturalLanguage
import Observation
import os
import ReaderCore
import TextEngine

struct TTSReaderSegment: Sendable {
    let title: String
    let text: String
    var sourceID: UInt64? = nil
    var sourceUTF16Offset = 0
    var endsChapter = false
}

/// Ranges refer to the original provider text (before symbol filtering), plus its supplied base offset.
struct TTSReaderPosition: Equatable, Sendable {
    let sourceID: UInt64?
    let segmentRange: NSRange
    let spokenRange: NSRange
}

@MainActor
@Observable
final class TTSReaderController {
    typealias SegmentProvider = @MainActor () async throws -> TTSReaderSegment?
    typealias PositionHandler = @MainActor (TTSReaderPosition?) -> Void

    private(set) var isActive = false
    private(set) var isPaused = false
    private(set) var isPreparing = false
    private(set) var missingPremiumVoiceNotice: String?
    var isSpeaking: Bool { isActive && !isPaused && !isPreparing }
    private(set) var position: TTSReaderPosition?
    enum SleepTimer: Hashable {
        case off, minutes(Int), chapterEnd
    }

    static let sleepDurations = [5, 10, 15, 30, 60]
    private(set) var sleepTimer: SleepTimer = .off
    private(set) var canSleepAtChapterEnd = false
    private(set) var sleepDeadline: ContinuousClock.Instant?
    static let rateRange = 0.75...2.0
    static let rateStep = 0.25
    private(set) var rate: Double {
        didSet {
            guard rate != oldValue else { return }
            UserDefaults.standard.set(rate, forKey: Self.rateKey)
            restartUtterance()
            updateNowPlaying()
        }
    }
    var voiceID: String? {
        get { bookID == nil ? preferredVoiceID : bookVoiceID }
        set {
            guard newValue != voiceID else { return }
            guard let bookID else { preferredVoiceID = newValue; return }
            bookVoiceID = newValue
            library?.enqueueReaderWrite(for: bookID, retries: 1) { store in
                try await store.setSpeechVoice(newValue, for: bookID)
            } onFailure: { [weak self] in
                guard let self, self.bookID == bookID, bookVoiceID == newValue else { return }
                reportError?(String(localized: "이 책의 음성을 저장하지 못했어요."))
            }
            restartUtterance()
        }
    }
    var preferredVoiceID: String? {
        get { selectedVoices[Self.languageCode(segmentLanguage)] }
        set {
            guard newValue != preferredVoiceID else { return }
            selectedVoices[Self.languageCode(segmentLanguage)] = newValue
            UserDefaults.standard.set(selectedVoices, forKey: Self.voicesKey)
            restartUtterance()
        }
    }
    var remembersBookVoice: Bool { bookID != nil }
    var pitch: Double { settings?.value.speech.pitchMultiplier ?? localPitch }
    var effectivePitch: Double { hasPitchAccess ? pitch : ViewerSettings.Speech.defaultPitchMultiplier }

    private var hasPitchAccess: Bool {
        ProAccessStore.current?.allows(.advancedTTS) ?? ProAccessSnapshot.shared.allows(.advancedTTS)
    }

    var allowsManualPageTurn: Bool { settings?.value.speech.allowManualPageTurn ?? true }

    private var selectedVoices: [String: String]
    private var segmentLanguage = "en-US"
    private var bookID: UUID?
    private var bookVoiceID: String?
    private var localPitch = ViewerSettings.Speech.defaultPitchMultiplier

    @ObservationIgnored private weak var settings: ViewerSettingsStore?
    @ObservationIgnored private weak var library: LibrarySession?
    @ObservationIgnored private lazy var synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private lazy var speechDelegate = SpeechDelegate { [weak self] event, token in
        // A serial main-queue hop keeps completion ahead of callbacks for the next utterance.
        DispatchQueue.main.async { [weak self] in self?.handleSpeechEvent(event, token: token) }
    }
    @ObservationIgnored private var provider: SegmentProvider?
    @ObservationIgnored private var previousSegmentProvider: SegmentProvider?
    @ObservationIgnored private var positionHandler: PositionHandler?
    @ObservationIgnored private var reportError: ((String) -> Void)?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var planner = TTSQueuePlanner(lookahead: 3)
    @ObservationIgnored private var sentences: [TTSQueuePlanner.Sentence] = []
    @ObservationIgnored private var paragraphStarts: [Int] = []
    @ObservationIgnored private var queuedRanges: [TTSQueuePlanner.Token: NSRange] = [:]
    @ObservationIgnored private var silentSentences: Set<TTSQueuePlanner.Token> = []
    @ObservationIgnored private var sourceID: UInt64?
    @ObservationIgnored private var resumeOffset = 0
    @ObservationIgnored private var lastHighlight: ContinuousClock.Instant?
    @ObservationIgnored private var highlightTask: Task<Void, Never>?
    @ObservationIgnored private var deferredHighlight: TTSReaderPosition?
    @ObservationIgnored private var appliedOptions: SynthesisOptions?
    @ObservationIgnored private var bookTitle = ""
    @ObservationIgnored private var sectionTitle = ""
    @ObservationIgnored private var bookLanguage: String?
    @ObservationIgnored private var playbackID = UUID()
    @ObservationIgnored private var registrations: PlaybackRegistrations?
    @ObservationIgnored private var audioSessionActive = false
    /// This controller's claim on the shared session; nil once released or superseded.
    @ObservationIgnored private var sessionHold: ReaderAudioSessionCoordinator.Hold?
    @ObservationIgnored private var keepAliveEngine: AVAudioEngine?
    @ObservationIgnored private var restoreRouteDisconnectPreference = false
    @ObservationIgnored private var resumeAfterInterruption = false
    @ObservationIgnored private var interrupted = false
    @ObservationIgnored private var suspendedBySynthesizer = false
    @ObservationIgnored private var sleepTask: Task<Void, Never>?

    private static let rateKey = "com.local.textview.tts.rate"
    private static let rateScaleKey = "com.local.textview.tts.rateMultiplier"
    private static let voicesKey = "com.local.textview.tts.voices"
    private static let audioLogger = Logger(subsystem: "com.local.textview", category: "tts-audio")
    private static var audioDeactivationRetry: Task<Void, Never>?
    private var installedVoices: [AVSpeechSynthesisVoice] = []
    @ObservationIgnored private var availableVoices: [TTSVoiceDescriptor] = []

    /// Installed `.premium` voices only, with Korean voices listed first.
    static func installedPremiumVoices() -> [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.quality == .premium }
            .sorted { lhs, rhs in
                let lhsKo = languageCode(lhs.language) == "ko"
                let rhsKo = languageCode(rhs.language) == "ko"
                if lhsKo != rhsKo { return lhsKo }
                return (lhs.language, lhs.name, lhs.identifier) < (rhs.language, rhs.name, rhs.identifier)
            }
    }

    static func storedPreferredVoices() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: voicesKey) as? [String: String] ?? [:]
    }

    static func preferredVoiceID(forLanguageCode code: String) -> String? {
        storedPreferredVoices()[languageCode(code)]
    }

    static func setPreferredVoiceID(_ voiceID: String?, forLanguageCode code: String) {
        let normalized = languageCode(code)
        guard !normalized.isEmpty else { return }
        var stored = storedPreferredVoices()
        if let voiceID {
            stored[normalized] = voiceID
        } else {
            stored.removeValue(forKey: normalized)
        }
        UserDefaults.standard.set(stored, forKey: voicesKey)
    }

    static func missingPremiumVoiceMessage(for language: String? = nil) -> String {
        if let language {
            let code = languageCode(language)
            if !code.isEmpty, code != "und", code != "zxx",
               let name = Locale.current.localizedString(forLanguageCode: code),
               !name.isEmpty, name.lowercased() != code {
                return String(localized: "\(name) 프리미엄 음성이 설치되어 있지 않아요. iOS 설정 > 손쉬운 사용 > 말하기 콘텐츠(읽어 주기) > 음성에서 해당 언어의 프리미엄 음성을 다운로드한 뒤 다시 시도해 주세요.")
            }
        }
        return String(localized: "설치된 프리미엄 음성이 없어요. iOS 설정 > 손쉬운 사용 > 말하기 콘텐츠(읽어 주기) > 음성에서 프리미엄 음성을 다운로드한 뒤 다시 시도해 주세요.")
    }

    func clearMissingPremiumVoiceNotice() {
        missingPremiumVoiceNotice = nil
    }

    private struct SynthesisOptions: Equatable {
        let pitch: Double
        let skipped: Set<Unicode.Scalar>
    }

    init() {
        let defaults = UserDefaults.standard
        if let stored = defaults.object(forKey: Self.rateKey) as? Double, stored.isFinite {
            if defaults.bool(forKey: Self.rateScaleKey) {
                rate = Self.normalizedRate(stored)
            } else {
                let legacyRate = AVSpeechUtteranceMinimumSpeechRate
                    + Float(min(max(stored, 0), 1)) * (AVSpeechUtteranceMaximumSpeechRate - AVSpeechUtteranceMinimumSpeechRate)
                let migrated = Self.normalizedRate(Double(legacyRate / AVSpeechUtteranceDefaultSpeechRate))
                rate = migrated
                defaults.set(migrated, forKey: Self.rateKey)
            }
        } else {
            rate = 1.0
        }
        defaults.set(true, forKey: Self.rateScaleKey)
        selectedVoices = defaults.dictionary(forKey: Self.voicesKey) as? [String: String] ?? [:]
    }

    deinit {
        loadTask?.cancel()
        sleepTask?.cancel()
        highlightTask?.cancel()
    }

    var voices: [AVSpeechSynthesisVoice] {
        installedVoices.filter { Self.languageCode($0.language) == Self.languageCode(segmentLanguage) }
    }

    var bookVoices: [AVSpeechSynthesisVoice] {
        guard let bookVoiceID, let override = installedVoices.first(where: { $0.identifier == bookVoiceID }),
              !voices.contains(where: { $0.identifier == bookVoiceID }) else { return voices }
        return [override] + voices
    }

    func useSettings(_ settings: ViewerSettingsStore) { self.settings = settings }

    /// Call once with the latest reader selection before starting speech.
    func useBook(_ book: Book, library: LibrarySession) {
        // The same book keeps its in-session voice choice; the reader's selection snapshot can be stale.
        guard !isActive, bookID != book.id else { self.library = library; return }
        self.library = library
        bookID = book.id
        bookVoiceID = book.customVoiceID
    }

    func setPitch(_ multiplier: Double) {
        guard hasPitchAccess else { return }
        if let settings {
            settings.value.speech.pitchMultiplier = multiplier
        } else {
            localPitch = ViewerSettings.Speech(pitchMultiplier: multiplier).pitchMultiplier
            synthesisSettingsChanged()
        }
    }

    func setRate(_ multiplier: Double) {
        guard multiplier.isFinite else { return }
        rate = Self.normalizedRate(multiplier)
    }

    private static func normalizedRate(_ value: Double) -> Double {
        let bounded = min(max(value, rateRange.lowerBound), rateRange.upperBound)
        return (bounded / rateStep).rounded() * rateStep
    }

    func start(
        title: String, language: String? = nil, onPosition: PositionHandler? = nil,
        previousSegment: SegmentProvider? = nil,
        provider: @escaping SegmentProvider,
        onError: @escaping (String) -> Void
    ) {
        guard !isActive else { return }
        missingPremiumVoiceNotice = nil
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            didActivateAudioSession()
            if session.prefersInterruptionOnRouteDisconnect {
                // Handle the route notification ourselves, including when the reader opts out.
                do {
                    try session.setPrefersInterruptionOnRouteDisconnect(false)
                    restoreRouteDisconnectPreference = true
                } catch {}
            }
        } catch {
            ReaderAudioSessionCoordinator.shared.speechStillPaused()
            onError(String(localized: "읽어 주기 오디오를 시작하지 못했어요."))
            return
        }
        self.bookTitle = title
        self.bookLanguage = language
        self.provider = provider
        previousSegmentProvider = previousSegment
        positionHandler = onPosition
        reportError = onError
        refreshVoices()
        synthesizer.usesApplicationAudioSession = true
        synthesizer.delegate = speechDelegate
        isActive = true
        appliedOptions = synthesisOptions
        observeSynthesisSettings()
        registerSystemControls()
        loadNextSegment()
    }

    func toggle() { if isPaused { resume() } else { pause() } }

    func pause() {
        resumeAfterInterruption = false
        suspendedBySynthesizer = false
        suspendPlayback()
    }

    private func suspendPlayback() {
        guard isActive, !isPaused else { return }
        isPaused = true
        // Resume at the last reported word; no paused synthesizer needs to hold the audio session.
        invalidateQueue(at: planner.sentenceIndex)
        stopKeepAlive()
        deactivateAudioSession()
        updateNowPlaying()
    }

    func resume() {
        guard isActive, isPaused else { return }
        guard !stopIfSleepTimerExpired() else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            // While paused, the volume-key page turner may have switched the session to `ambient`.
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            didActivateAudioSession()
        } catch {
            reportError?(String(localized: "아직 읽어 주기를 다시 시작할 수 없어요."))
            ReaderAudioSessionCoordinator.shared.speechStillPaused()
            return
        }
        // An interruption can deactivate the session without ever posting an end notification.
        interrupted = false
        resumeAfterInterruption = false
        suspendedBySynthesizer = false
        isPaused = false
        // Covers a resume while the next segment is still loading, when speakIfReady returns early.
        startKeepAliveIfNeeded()
        speakIfReady()
        updateNowPlaying()
    }

    func next() {
        guard isActive, !isPreparing else { return }
        guard sleepTimer != .chapterEnd else { stop(); return }
        discardSegment()
        publishPosition(nil)
        loadNextSegment()
    }

    /// The replacement provider first waits for the manually selected page to settle, then
    /// supplies its first sentence and continues forward from that page on subsequent calls.
    @discardableResult
    func restartForManualPageTurn(
        using provider: @escaping SegmentProvider, previousSegment: SegmentProvider? = nil
    ) -> Bool {
        guard isActive, allowsManualPageTurn else { return false }
        loadTask?.cancel()
        discardSegment()
        publishPosition(nil)
        self.provider = provider
        previousSegmentProvider = previousSegment
        loadNextSegment()
        return true
    }

    func nextParagraph() {
        guard isActive, !isPreparing else { return }
        if let next = paragraphStarts.first(where: { $0 > planner.sentenceIndex }) {
            seek(to: next)
        } else {
            self.next()
        }
    }

    func previousParagraph() {
        guard isActive, !isPreparing else { return }
        let current = paragraphIndex
        if current > 0 {
            seek(to: paragraphStarts[current - 1])
        } else if let previousSegmentProvider, sleepTimer != .chapterEnd {
            invalidateQueue(at: planner.sentenceIndex)
            loadSegment(using: previousSegmentProvider, landingAtLastParagraph: true)
        } else if !paragraphStarts.isEmpty {
            seek(to: paragraphStarts[0])
        }
    }

    private var paragraphIndex: Int {
        paragraphStarts.lastIndex(where: { $0 <= planner.sentenceIndex }) ?? 0
    }

    private func seek(to sentence: Int) {
        invalidateQueue(at: sentence)
        resumeOffset = 0
        // Keep the provider's snapshot valid for both forward and backward jumps in this segment.
        speakIfReady()
        if isPaused, sentences.indices.contains(sentence) {
            let part = sentences[sentence]
            let range = NSRange(location: part.sourceRange.lowerBound, length: part.sourceRange.count)
            let anchor = NSRange(location: range.location, length: part.text.prefix(1).utf16.count)
            publishPosition(TTSReaderPosition(sourceID: sourceID, segmentRange: range, spokenRange: anchor))
        }
        updateNowPlaying()
    }

    func setSleepTimer(_ timer: SleepTimer) {
        guard isActive else { return }
        if case .minutes(let minutes) = timer, !Self.sleepDurations.contains(minutes) { return }
        if timer == .chapterEnd, !canSleepAtChapterEnd { return }
        sleepTask?.cancel()
        sleepTask = nil
        sleepDeadline = nil
        sleepTimer = timer
        guard case .minutes(let minutes) = timer else { return }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(minutes * 60))
        sleepDeadline = deadline
        sleepTask = Task { [weak self] in
            do { try await clock.sleep(until: deadline) } catch { return }
            guard !Task.isCancelled, let self else { return }
            _ = stopIfSleepTimerExpired()
        }
    }

    private func stopIfSleepTimerExpired() -> Bool {
        guard let sleepDeadline, ContinuousClock().now >= sleepDeadline else { return false }
        stop()
        return true
    }

    func stop() {
        guard isActive else { return }
        isActive = false
        isPaused = false
        isPreparing = false
        playbackID = UUID()
        loadTask?.cancel()
        loadTask = nil
        sleepTask?.cancel()
        sleepTask = nil
        sleepTimer = .off
        sleepDeadline = nil
        canSleepAtChapterEnd = false
        publishPosition(nil)
        positionHandler = nil
        provider = nil
        previousSegmentProvider = nil
        reportError = nil
        discardSegment()
        stopKeepAlive()
        appliedOptions = nil
        sectionTitle = ""
        registrations = nil
        resumeAfterInterruption = false
        interrupted = false
        suspendedBySynthesizer = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        deactivateAudioSession()
        if restoreRouteDisconnectPreference {
            try? AVAudioSession.sharedInstance().setPrefersInterruptionOnRouteDisconnect(true)
            restoreRouteDisconnectPreference = false
        }
    }

    private func didActivateAudioSession() {
        // A previous reader's retry must not deactivate the shared session under new playback.
        Self.audioDeactivationRetry?.cancel()
        Self.audioDeactivationRetry = nil
        audioSessionActive = true
        sessionHold = ReaderAudioSessionCoordinator.shared.claim(keeping: sessionHold)
    }

    /// Every path that held the session ends in exactly one `releaseSessionHold()`, and only
    /// after the pending retry, so nothing reclaims the session before this controller let go.
    private func deactivateAudioSession() {
        guard Self.audioDeactivationRetry == nil else { return }
        guard ownsAudioSession() else { return }
        guard audioSessionActive else {
            // The system already took the session (an interruption); nothing is left to deactivate.
            releaseSessionHold()
            return
        }
        guard !tryDeactivateAudioSession() else { return }
        // Keep the controller alive for the single retry even if stopping also closes the reader.
        Self.audioDeactivationRetry = Task {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard !Task.isCancelled else { return }
            Self.audioDeactivationRetry = nil
            guard !isActive || isPaused, ownsAudioSession() else { return }
            if audioSessionActive, tryDeactivateAudioSession() { return }
            // Giving up: the session stays active but is handed over, so no later stop of this
            // controller may deactivate it under whoever takes it next.
            audioSessionActive = false
            releaseSessionHold()
        }
    }

    /// Whether the shared session is still this controller's to configure. A superseded hold
    /// (another reader's read-aloud activated since) forgets the session without touching it.
    private func ownsAudioSession() -> Bool {
        if let sessionHold, ReaderAudioSessionCoordinator.shared.holds(sessionHold) { return true }
        sessionHold = nil
        audioSessionActive = false
        return false
    }

    private func tryDeactivateAudioSession() -> Bool {
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            audioSessionActive = false
            releaseSessionHold()
            return true
        } catch {
            Self.audioLogger.error("Could not deactivate the read-aloud audio session: \(error.localizedDescription)")
            return false
        }
    }

    private func releaseSessionHold() {
        guard let hold = sessionHold else { return }
        sessionHold = nil
        ReaderAudioSessionCoordinator.shared.release(hold)
    }

    private func loadNextSegment() {
        guard let provider else { return }
        loadSegment(using: provider, landingAtLastParagraph: false)
    }

    private func loadSegment(using provider: @escaping SegmentProvider, landingAtLastParagraph: Bool) {
        isPreparing = true
        // Loading the next segment is silent; keep background audio alive across the gap.
        startKeepAliveIfNeeded()
        updateNowPlaying()
        let language = bookLanguage
        loadTask = Task { [weak self] in
            do {
                while let segment = try await provider() {
                    let speech = try await Self.prepareSpeech(
                        segment.text, language: language, sourceOffset: segment.sourceUTF16Offset
                    )
                    try Task.checkCancellation()
                    guard !speech.sentences.isEmpty else { continue }
                    guard let self else { return }
                    loadTask = nil
                    isPreparing = false
                    sectionTitle = segment.title
                    segmentLanguage = speech.language
                    sourceID = segment.sourceID
                    canSleepAtChapterEnd = segment.endsChapter
                    sentences = speech.sentences
                    paragraphStarts = speech.paragraphStarts
                    resumeOffset = 0
                    let start = landingAtLastParagraph ? (paragraphStarts.last ?? 0) : 0
                    planner.restart(at: start, sentences: sentences)
                    if landingAtLastParagraph && isPaused { seek(to: start) }
                    else { speakIfReady(); updateNowPlaying() }
                    return
                }
                try Task.checkCancellation()
                guard let self else { return }
                if landingAtLastParagraph, let first = paragraphStarts.first {
                    loadTask = nil
                    isPreparing = false
                    seek(to: first)
                    return
                }
                let message = sectionTitle.isEmpty ? reportError : nil
                stop()
                message?(String(localized: "읽어 줄 글자가 없어요."))
            } catch {
                guard !Task.isCancelled, let self else { return }
                let message = reportError
                stop()
                message?(String(localized: "읽어 줄 글자를 불러오지 못했어요."))
            }
        }
    }

    private var synthesisOptions: SynthesisOptions {
        let behavior = settings?.value.reader ?? ViewerSettings.ReaderBehavior()
        return SynthesisOptions(
            pitch: effectivePitch, skipped: Set((behavior.speechSkipSymbols ? behavior.speechSkippedCharacters : "").unicodeScalars)
        )
    }

    private func observeSynthesisSettings() {
        let id = playbackID
        withObservationTracking { _ = synthesisOptions } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, isActive, playbackID == id else { return }
                observeSynthesisSettings()
                synthesisSettingsChanged()
            }
        }
    }

    private func synthesisSettingsChanged() {
        guard isActive else { return }
        let options = synthesisOptions
        guard options != appliedOptions else { return }
        appliedOptions = options
        restartUtterance()
    }

    func refreshVoices() {
        selectedVoices = Self.storedPreferredVoices()
        installedVoices = Self.installedPremiumVoices()
        availableVoices = installedVoices.map { voice in
            TTSVoiceDescriptor(identifier: voice.identifier, languageCode: voice.language, quality: .premium)
        }
    }

    private func speakIfReady() {
        guard isSpeaking else { return }
        guard !stopIfSleepTimerExpired() else { return }
        let options = synthesisOptions
        let voice = TTSVoiceFallback.select(
            bookVoiceID: bookVoiceID, preferredVoiceIDs: selectedVoices,
            textLanguage: segmentLanguage, availableVoices: availableVoices
        ).flatMap { selected in installedVoices.first { $0.identifier == selected.identifier } }
        guard let voice else {
            let message = Self.missingPremiumVoiceMessage(for: segmentLanguage)
            let onError = reportError
            stop()
            missingPremiumVoiceNotice = message
            onError?(message)
            return
        }
        while planner.sentenceIndex < planner.sentenceCount {
            for item in planner.enqueueAvailable() {
                let offset = planner.isCurrent(item.token) ? resumeOffset : 0
                guard let speech = Self.utteranceText(item.sentence.text, from: offset, skipped: options.skipped) else {
                    silentSentences.insert(item.token)
                    continue
                }
                let utterance = AVSpeechUtterance(string: speech.text)
                utterance.rate = min(max(Float(rate) * AVSpeechUtteranceDefaultSpeechRate, AVSpeechUtteranceMinimumSpeechRate),
                                     AVSpeechUtteranceMaximumSpeechRate)
                utterance.pitchMultiplier = Float(options.pitch)
                utterance.voice = voice
                queuedRanges[item.token] = speech.range
                speechDelegate.track(ObjectIdentifier(utterance), token: item.token)
                startKeepAliveIfNeeded()
                synthesizer.speak(utterance)
            }
            guard let silentHead = silentSentences.first(where: { planner.isCurrent($0) }) else { return }
            silentSentences.remove(silentHead)
            planner.didFinish(silentHead)
            resumeOffset = 0
        }
        finishSegment()
    }

    private func invalidateQueue(at index: Int, replacingWith replacement: [TTSQueuePlanner.Sentence]? = nil) {
        planner.restart(at: index, sentences: replacement)
        let hadUtterances = !queuedRanges.isEmpty
        queuedRanges.removeAll()
        silentSentences.removeAll()
        speechDelegate.forget()
        if hadUtterances { synthesizer.stopSpeaking(at: .immediate) }
        cancelHighlight()
    }

    private func discardSegment() {
        invalidateQueue(at: 0, replacingWith: [])
        sentences.removeAll()
        paragraphStarts.removeAll()
        resumeOffset = 0
    }

    private func restartUtterance() {
        guard isSpeaking else { return }
        invalidateQueue(at: planner.sentenceIndex)
        speakIfReady()
    }

    /// Runs from the first queued sentence until pause, interruption or stop, including the silent
    /// gaps while the next segment loads, so iOS keeps the app running in the background.
    private func startKeepAliveIfNeeded() {
        guard isActive, !isPaused, audioSessionActive, !interrupted, keepAliveEngine == nil else { return }
        let engine = AVAudioEngine()
        let silence = Self.makeSilenceNode()
        engine.attach(silence)
        engine.connect(silence, to: engine.mainMixerNode, format: nil)
        do {
            try engine.start()
            keepAliveEngine = engine
        } catch {
            Self.audioLogger.error("Could not start the read-aloud keep-alive: \(error.localizedDescription)")
        }
    }

    // Nonisolated: the render block runs on the real-time audio thread, never on the main actor.
    private nonisolated static func makeSilenceNode() -> AVAudioSourceNode {
        AVAudioSourceNode { isSilence, _, _, output in
            isSilence.pointee = ObjCBool(true)
            for buffer in UnsafeMutableAudioBufferListPointer(output) {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
            return 0
        }
    }

    private func stopKeepAlive() {
        keepAliveEngine?.stop()
        keepAliveEngine = nil
    }

    private func refreshKeepAliveAfterRouteChange() {
        guard let engine = keepAliveEngine, !engine.isRunning else { return }
        stopKeepAlive()
        startKeepAliveIfNeeded()
    }

    private func publishPosition(_ next: TTSReaderPosition?) {
        if position != next {
            position = next
            positionHandler?(next)
        } else if next == nil {
            // A provider can already have prepared a view snapshot before the first spoken word.
            positionHandler?(nil)
        }
    }

    private func cancelHighlight() {
        highlightTask?.cancel()
        highlightTask = nil
        lastHighlight = nil
        deferredHighlight = nil
    }

    private func highlight(_ next: TTSReaderPosition) {
        let clock = ContinuousClock()
        let now = clock.now
        let power = ReaderPowerPolicy.shared
        let interval: Duration = power.critical ? .milliseconds(250) : .milliseconds(100)
        if power.reduced, let lastHighlight, now < lastHighlight.advanced(by: interval) {
            deferredHighlight = next
            guard highlightTask == nil else { return }
            highlightTask = Task { [weak self] in
                do { try await clock.sleep(until: lastHighlight.advanced(by: interval)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                highlightTask = nil
                guard let deferredHighlight else { return }
                self.deferredHighlight = nil
                highlight(deferredHighlight)
            }
        } else {
            highlightTask?.cancel()
            highlightTask = nil
            deferredHighlight = nil
            lastHighlight = now
            publishPosition(next)
        }
    }

    private func handleSpeechEvent(_ event: SpeechDelegate.Event, token: TTSQueuePlanner.Token) {
        guard let utteranceRange = queuedRanges[token], token.generation == planner.generation else { return }
        // Some routes cancel a queued (not yet speaking) utterance before interruption-began.
        if case .cancelled = event {
            suspendedBySynthesizer = !isPaused
            suspendPlayback()
            return
        }
        guard planner.isCurrent(token) else { return }
        switch event {
        case .word(let range):
            let part = sentences[token.sentenceIndex]
            guard range.location >= 0, range.length > 0,
                  range.location < utteranceRange.length else { return }
            let offset = utteranceRange.location + range.location
            guard offset >= resumeOffset else { return }
            resumeOffset = offset
            highlight(TTSReaderPosition(
                sourceID: sourceID,
                segmentRange: NSRange(location: part.sourceRange.lowerBound, length: part.sourceRange.count),
                spokenRange: NSRange(
                    location: part.sourceRange.lowerBound + offset,
                    length: min(range.length, utteranceRange.length - range.location)
                )
            ))
        case .cancelled:
            break
        case .finished:
            let oldParagraph = paragraphIndex
            queuedRanges[token] = nil
            guard planner.didFinish(token) else { return }
            resumeOffset = 0
            speakIfReady()
            if oldParagraph != paragraphIndex { updateNowPlaying() }
        }
    }

    private func finishSegment() {
        cancelHighlight()
        if sleepTimer == .chapterEnd { stop(); return }
        guard !stopIfSleepTimerExpired() else { return }
        canSleepAtChapterEnd = false
        publishPosition(nil)
        loadNextSegment()
    }

    private enum RemoteAction: Sendable { case play, pause, toggle, next, previous }

    private func registerSystemControls() {
        let id = playbackID
        let registrations = PlaybackRegistrations()
        self.registrations = registrations
        let center = MPRemoteCommandCenter.shared()
        for (command, action) in [
            (center.playCommand, RemoteAction.play), (center.pauseCommand, .pause),
            (center.togglePlayPauseCommand, .toggle), (center.nextTrackCommand, .next),
            (center.previousTrackCommand, .previous)
        ] {
            command.isEnabled = true
            let target = command.addTarget { [weak self] _ -> MPRemoteCommandHandlerStatus in
                Task { @MainActor [weak self] in
                    guard let self, isActive, playbackID == id else { return }
                    switch action {
                    case .play: resume()
                    case .pause: pause()
                    case .toggle: toggle()
                    case .next: nextParagraph()
                    case .previous: previousParagraph()
                    }
                }
                return .success
            }
            registrations.targets.append((command, target))
        }
        let centerNotifications = NotificationCenter.default
        registrations.observers.append(centerNotifications.addObserver(
            forName: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), queue: nil
        ) { [weak self] note in
            guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
            DispatchQueue.main.async { [weak self] in
                guard let self, isActive, playbackID == id,
                      let interruption = AVAudioSession.InterruptionType(rawValue: type) else { return }
                switch interruption {
                case .began:
                    guard !interrupted else { return }
                    interrupted = true
                    resumeAfterInterruption = !isPaused || suspendedBySynthesizer
                    suspendedBySynthesizer = false
                    audioSessionActive = false // The system already took the session.
                    suspendPlayback()
                case .ended:
                    interrupted = false
                    let resumePlayback = resumeAfterInterruption && shouldResume
                    resumeAfterInterruption = false
                    if resumePlayback { resume() } else { ReaderAudioSessionCoordinator.shared.speechStillPaused() }
                @unknown default: break
                }
            }
        })
        registrations.observers.append(centerNotifications.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(), queue: nil
        ) { [weak self] note in
            let previous = note.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
            let unplugged = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
                && previous?.outputs.contains(where: { output in
                    switch output.portType {
                    case .headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .usbAudio: return true
                    default: return false
                    }
                }) == true
            DispatchQueue.main.async { [weak self] in
                guard let self, isActive, playbackID == id else { return }
                if unplugged, settings?.value.reader.speechPauseOnHeadphoneDisconnect ?? true { pause() }
                else { refreshKeepAliveAfterRouteChange() }
            }
        })
        registrations.observers.append(centerNotifications.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil
        ) { [weak self] note in
            guard let engine = note.object as? AVAudioEngine else { return }
            let engineID = ObjectIdentifier(engine)
            DispatchQueue.main.async { [weak self] in
                guard let self, playbackID == id, let engine = keepAliveEngine,
                      ObjectIdentifier(engine) == engineID else { return }
                refreshKeepAliveAfterRouteChange()
            }
        })
    }

    private func updateNowPlaying() {
        guard isActive else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: sectionTitle.isEmpty ? bookTitle : sectionTitle,
            MPMediaItemPropertyAlbumTitle: bookTitle,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyPlaybackQueueIndex: paragraphIndex,
            MPNowPlayingInfoPropertyPlaybackQueueCount: paragraphStarts.count,
            MPNowPlayingInfoPropertyPlaybackRate: isSpeaking ? rate : 0.0
        ]
    }

    nonisolated static func languageCode(_ language: String) -> String {
        String(language.replacingOccurrences(of: "_", with: "-").split(separator: "-").first ?? "").lowercased()
    }

    private nonisolated static func speechLanguage(for text: String, declared: String?) -> String {
        let recognizer = NLLanguageRecognizer()
        let preferred = declared?.replacingOccurrences(of: "_", with: "-")
        let code = languageCode(preferred ?? "")
        let sample = String(text.prefix(2_000))
        recognizer.processString(sample)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 1)
        let detected = sample.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count >= 4
            ? hypotheses.first.flatMap { $0.value >= 0.5 ? $0.key : nil } : nil
        let family = detected.map { languageCode($0.rawValue) } ?? code
        if let preferred, family == code, preferred.contains("-") { return preferred }
        switch family {
        case "", "und", "en": return "en-US"
        case "ko": return "ko-KR"
        case "ja": return "ja-JP"
        case "zh": return detected == .traditionalChinese ? "zh-Hant-TW" : "zh-Hans-CN"
        default: return family
        }
    }

    private nonisolated static func prepareSpeech(
        _ rawText: String, language: String?, sourceOffset: Int
    ) async throws -> (sentences: [TTSQueuePlanner.Sentence], paragraphStarts: [Int], language: String) {
        let text = try maskDividers(rawText)
        let voiceLanguage = speechLanguage(for: text, declared: language)
        let breaks = TTSSpeechBoundary.paragraphBreaks(in: text)
        var nextBreak = 0
        var paragraphStarts: [Int] = []
        var sentences: [TTSQueuePlanner.Sentence] = []
        var start = text.startIndex
        var offset = sourceOffset
        var startsAtLineBeginning = sourceOffset == 0
        while start < text.endIndex {
            try Task.checkCancellation()
            let limit = text.index(start, offsetBy: 700, limitedBy: text.endIndex) ?? text.endIndex
            var end = limit
            if let boundary = TTSSpeechBoundary.first(in: text, from: start, to: limit, startsAtLineBeginning: startsAtLineBeginning) {
                end = text.index(after: boundary)
            } else if limit < text.endIndex {
                let candidate = text[start..<limit]
                if let boundary = candidate.lastIndex(where: \.isWhitespace) { end = text.index(after: boundary) }
            }
            let slice = text[start..<end]
            if let first = slice.firstIndex(where: { !$0.isWhitespace }),
               let last = slice.lastIndex(where: { !$0.isWhitespace }) {
                // Lines joined inside a sentence are spoken as one; a newline becomes a space, which keeps
                // every UTF-16 offset (each newline scalar is one unit) so word ranges still line up.
                let space: Unicode.Scalar = " "
                let part = String(String.UnicodeScalarView(text[first...last].unicodeScalars.map {
                    CharacterSet.newlines.contains($0) ? space : $0
                }))
                if containsSpeechContent(part) {
                    let location = offset + text[start..<first].utf16.count
                    let previousBreak = nextBreak
                    while nextBreak < breaks.count, breaks[nextBreak] <= location - sourceOffset { nextBreak += 1 }
                    if sentences.isEmpty || previousBreak != nextBreak { paragraphStarts.append(sentences.count) }
                    sentences.append(.init(text: part, sourceRange: location..<(location + part.utf16.count)))
                }
            }
            offset += slice.utf16.count
            startsAtLineBeginning = text[text.index(before: end)].isNewline
            start = end
        }
        return (sentences, paragraphStarts, voiceLanguage)
    }

    private nonisolated static func utteranceText(
        _ input: String, from offset: Int, skipped: Set<Unicode.Scalar>
    ) -> (text: String, range: NSRange)? {
        // Masking each skipped scalar by its UTF-16 width preserves highlight and resume offsets.
        var mask = String.UnicodeScalarView()
        if !skipped.isEmpty {
            for scalar in input.unicodeScalars {
                if skipped.contains(scalar) {
                    mask.append(" ")
                    if scalar.value > 0xFFFF { mask.append(" ") }
                } else {
                    mask.append(scalar)
                }
            }
        }
        let text = (skipped.isEmpty ? input : String(mask)) as NSString
        guard offset < text.length else { return nil }
        let start = text.rangeOfComposedCharacterSequence(at: offset).location
        let tail = text.substring(from: start)
        guard let first = tail.firstIndex(where: { !$0.isWhitespace }),
              let last = tail.lastIndex(where: { !$0.isWhitespace }) else { return nil }
        let spoken = String(tail[first...last])
        guard containsSpeechContent(spoken) else { return nil }
        return (spoken, NSRange(location: start + tail[..<first].utf16.count, length: spoken.utf16.count))
    }

    private nonisolated static func containsSpeechContent(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.punctuationCharacters.contains($0)
                && !CharacterSet.controlCharacters.contains($0) && !CharacterSet.nonBaseCharacters.contains($0)
        }
    }

    private nonisolated static func maskDividers(_ input: String) throws -> String {
        let dividerScalars: Set<Unicode.Scalar> = [
            "=", "*", "-", "_", "~", "─", "━", "ㅡ", "+", "#", "·", "•", "…", "⋯", "/", "\\", "|"
        ]
        let scalars = Array(input.unicodeScalars)
        var result = String.UnicodeScalarView()
        result.reserveCapacity(scalars.count)
        var i = 0
        while i < scalars.count {
            if i.isMultiple(of: 1_024) { try Task.checkCancellation() }
            let scalar = scalars[i]
            if dividerScalars.contains(scalar) {
                var end = i + 1
                while end < scalars.count && (dividerScalars.contains(scalars[end]) || scalars[end] == " ") {
                    end += 1
                }
                let runCount = scalars[i..<end].reduce(0) { $0 + (dividerScalars.contains($1) ? 1 : 0) }
                if runCount >= 2 {
                    for _ in i..<end { result.append(" ") }
                    i = end
                    continue
                }
            }
            result.append(scalar)
            i += 1
        }
        return String(result)
    }
}

/// Populated only on the main actor. Deinit owns the tokens exclusively and can run off-actor.
private final class PlaybackRegistrations {
    @MainActor var targets: [(MPRemoteCommand, Any)] {
        get { remoteTargets }
        set { remoteTargets = newValue }
    }
    @MainActor var observers: [NSObjectProtocol] {
        get { notificationObservers }
        set { notificationObservers = newValue }
    }

    private var remoteTargets: [(MPRemoteCommand, Any)] = []
    private var notificationObservers: [NSObjectProtocol] = []

    deinit {
        for observer in notificationObservers { NotificationCenter.default.removeObserver(observer) }
        for (command, target) in remoteTargets { command.removeTarget(target) }
    }
}

private final class SpeechDelegate: NSObject, AVSpeechSynthesizerDelegate {
    enum Event: Sendable {
        case word(NSRange), finished, cancelled
    }

    private let active = OSAllocatedUnfairLock<[ObjectIdentifier: TTSQueuePlanner.Token]>(initialState: [:])
    private let onEvent: @Sendable (Event, TTSQueuePlanner.Token) -> Void

    init(onEvent: @escaping @Sendable (Event, TTSQueuePlanner.Token) -> Void) { self.onEvent = onEvent }

    func track(_ identity: ObjectIdentifier, token: TTSQueuePlanner.Token) {
        active.withLock { $0[identity] = token }
    }

    func forget() { active.withLock { $0.removeAll(keepingCapacity: true) } }

    private func emit(_ event: Event, for utterance: AVSpeechUtterance) {
        // Resolve the token while the callback's utterance is still alive.
        let identity = ObjectIdentifier(utterance)
        let token = active.withLock { tokens in
            switch event {
            case .word: return tokens[identity]
            case .finished, .cancelled: return tokens.removeValue(forKey: identity)
            }
        }
        if let token { onEvent(event, token) }
    }

    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString characterRange: NSRange, utterance: AVSpeechUtterance
    ) {
        emit(.word(characterRange), for: utterance)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        emit(.finished, for: utterance)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        emit(.cancelled, for: utterance)
    }
}
