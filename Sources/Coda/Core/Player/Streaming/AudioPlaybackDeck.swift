// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX a41ea0e1 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
#if os(iOS) || CODA_STREAMING_TESTS
@preconcurrency import AVFoundation

enum AudioPlaybackState: Equatable { case idle, loading, paused, playing }

@MainActor
final class AudioPlaybackDeck: NSObject, @preconcurrency AudioPlayerDelegate {
    var onStateChanged: (() -> Void)?
    var onSeekCompleted: (() -> Void)?
    var onEnded: (() -> Void)?
    var onFailure: ((Error) -> Void)?

    private(set) var state: AudioPlaybackState = .idle
    private(set) var itemIdentifier: Int?
    private(set) var itemID: UUID?
    private(set) var error: Error?
    private(set) var channelCount: AVAudioChannelCount = 2
    private var player: AudioPlayer?
    private var effectsChain: AudioEffectsChain?
    // MARK: 音效 0.5.0（过渡/人声/响度）
    private var currentParameters: AudioEffectsParameters = AudioEffectsStore.shared.parameters
    private var vocalNode: AVAudioNode?
    private var vocalNodeAttached = false
    private var pendingLoudnessGainDB: Float = 0
    private var fadeInArmed = false
    private var fadeOutArmed = false
    private var volumeRampTask: Task<Void, Never>?
    private var transitionTask: Task<Void, Never>?
    private let loudnessAccumulator = LoudnessAccumulator()
    private var loudnessSampleRate: Double = 44100
    /// 当前歌曲的响度身份（aggregateIdentity），由 PlayerServiceIOS 在 load 前设置。
    var loudnessKey: String?
    /// 播放采样测得一首歌的响度时回调（identity, LUFS 近似）。
    var onLoudnessMeasured: ((String, Double) -> Void)?
    /// 目录时长（淡出计时用；引擎自身的 exactDuration 不可靠时以它为准）。
    var transitionReferenceDuration: TimeInterval = 0
    private var loadContinuation: CheckedContinuation<Bool, Never>?
    private var source: URL?
    private var finishedPosition: TimeInterval?
    private var currentEntryID: AudioEntryId?
    private var initialSeek: TimeInterval?
    private var isSeeking = false
    private var wantsPlayback = false
    private var playbackRate: Float = 1
    private var outputVolume: Float = 1
    var httpDataSink: ((HTTPAudioDataChunk) -> Void)?
    var sampleSink: ((AVAudioPCMBuffer) -> Void)?

    var hasCurrentItem: Bool { itemID != nil }
    var sourceURL: URL? { source }
    var isReady: Bool { state == .playing || state == .paused }
    var currentPlaybackTime: TimeInterval? {
        guard let player, !isSeeking, initialSeek == nil else { return nil }
        return finishedPosition ?? max(player.progress, 0)
    }
    func playbackDuration(referenceDuration: TimeInterval) -> TimeInterval? {
        Self.validatedDuration(player?.exactDuration, referenceDuration: referenceDuration)
    }

    /// Some external streams contain bogus packet/frame counts. Even a parser's
    /// "exact" duration must agree with the catalog before replacing its clock.
    /// Shorter media remains valid (for example a 30-second preview).
    static func validatedDuration(_ duration: TimeInterval?, referenceDuration: TimeInterval) -> TimeInterval? {
        guard let duration, duration.isFinite, duration > 0 else { return nil }
        if referenceDuration.isFinite, referenceDuration > 0,
           duration > referenceDuration + max(30, referenceDuration * 0.2) {
            return nil
        }
        return duration
    }
    var rate: Float {
        get { state == .playing ? playbackRate : 0 }
        set {
            if newValue == 0 { pause() }
            else {
                playbackRate = newValue
                player?.rate = newValue
                play()
            }
        }
    }
    var volume: Float {
        get { outputVolume }
        set {
            outputVolume = newValue
            if isReady { player?.volume = newValue }
        }
    }

    func load(_ source: URL, identifier: Int? = nil,
              startAt: TimeInterval = 0, autoplay: Bool = false, bufferDuration: TimeInterval = 8) async -> Bool {
        clear()
        let id = UUID()
        itemID = id
        itemIdentifier = identifier
        self.source = source
        wantsPlayback = autoplay
        initialSeek = max(startAt, 0)
        isSeeking = true
        transition(to: .loading)
        let format = await AudioPlaybackFormat.load(from: source)
        guard itemID == id, !Task.isCancelled else { return false }
        let player = AudioPlayer(
            configuration: AudioPlayerConfiguration(
                bufferSizeInSeconds: max(bufferDuration, 8),
                secondsRequiredToStartPlaying: 0.3, gracePeriodAfterSeekInSeconds: 0.1),
            outputFormat: format, httpDataSink: httpDataSink)
        self.player = player
        // 音效链（0.5.0）：挂在库自带的 attach 扩展点上，位于变速节点之后、
        // 主混音之前；参数取设置存储的当前快照，后续变化由 applyEffects 推送。
        let parameters = AudioEffectsStore.shared.parameters
        currentParameters = parameters
        let chain = AudioEffectsChain(parameters: parameters)
        chain.setLoudnessGain(pendingLoudnessGainDB)
        effectsChain = chain
        player.attach(nodes: chain.nodes)
        // 人声消除节点只在开关打开时才实例化并挂链（进程内 AU，失败则降级无此节点）。
        if parameters.vocalRemoval, let node = await VocalRemoverNode.makeNode(strength: parameters.vocalStrength) {
            guard itemID == id, !Task.isCancelled else { return false }
            vocalNode = node
            player.attach(node: node)
            vocalNodeAttached = true
        }
        channelCount = format?.channelCount ?? 2
        player.volume = 0
        player.delegate = self
        if let sampleSink {
            player.frameFiltering.add(entry: "coda.spectrum") { buffer, _ in sampleSink(buffer) }
        }
        // 逐曲响度：播放采样累积（tap 拷贝，不影响出声），曲终时回报。
        loudnessAccumulator.reset()
        loudnessSampleRate = format?.sampleRate ?? 44100
        if loudnessKey != nil {
            player.frameFiltering.add(entry: "coda.loudness") { [weak self] buffer, _ in
                self?.loudnessAccumulator.add(buffer: buffer)
            }
        }
        // 淡入武装：淡入开关开，或上一首是被淡出送走的（淡化的后半段）。
        fadeInArmed = (parameters.fadeIn || fadeOutArmed) && startAt == 0
        fadeOutArmed = false
        return await withCheckedContinuation { continuation in
            loadContinuation = continuation
            player.play(url: source)
        }
    }

    func play() {
        wantsPlayback = true
        #if os(iOS)
        zzTrace("deck.play playerState=\(String(describing: player?.state)) progress=\(String(describing: player?.progress))")
        #endif
        if player?.state == .stopped { seek(to: 0) }
        player?.resume()
        // resume() can fail while the system audio session is unavailable.
        // Only report playing once the underlying player accepted the resume.
        if isReady, let player, player.state != .paused { transition(to: .playing) }
    }

    func play(atRate rate: Float) { self.rate = rate }

    func pause() {
        wantsPlayback = false
        // A muted seek keeps decoding until it can settle at the requested sample.
        if !isSeeking {
            player?.pause()
            if hasCurrentItem { transition(to: .paused) }
        }
    }

    func seek(to seconds: TimeInterval) {
        guard let player else { initialSeek = max(seconds, 0); return }
        volumeRampTask?.cancel()
        volumeRampTask = nil
        isSeeking = true
        finishedPosition = nil
        player.volume = 0
        transition(to: .loading)
        if player.state == .stopped, let source {
            initialSeek = max(seconds, 0)
            currentEntryID = nil
            player.play(url: source)
            return
        }
        player.seek(to: max(seconds, 0))
        player.resume()
    }

    func clear() {
        reportLoudnessIfNeeded()
        transitionTask?.cancel()
        transitionTask = nil
        volumeRampTask?.cancel()
        volumeRampTask = nil
        vocalNode = nil
        vocalNodeAttached = false
        itemID = nil
        itemIdentifier = nil
        source = nil
        finishedPosition = nil
        currentEntryID = nil
        player?.delegate = nil
        player?.stop()
        player = nil
        effectsChain = nil
        initialSeek = nil
        isSeeking = false
        wantsPlayback = false
        playbackRate = 1
        error = nil
        loadContinuation?.resume(returning: false)
        loadContinuation = nil
        transition(to: .idle)
    }

    /// 音效面板改动参数时，把最新快照推给当前这首歌的链（无链时忽略，
    /// 下一首 load 时会取到最新快照）。人声消除开关变化时现场挂/卸节点。
    func applyEffects(_ parameters: AudioEffectsParameters) {
        currentParameters = parameters
        effectsChain?.apply(parameters)
        if parameters.vocalRemoval, !vocalNodeAttached, let player {
            let id = itemID
            Task { [weak self] in
                guard let node = await VocalRemoverNode.makeNode(strength: parameters.vocalStrength) else { return }
                guard let self, self.itemID == id, self.player === player, !self.vocalNodeAttached else { return }
                self.vocalNode = node
                player.attach(node: node)
                self.vocalNodeAttached = true
            }
        } else if parameters.vocalRemoval, vocalNodeAttached, let vocalNode {
            VocalRemoverNode.setStrength(parameters.vocalStrength, on: vocalNode)
        } else if !parameters.vocalRemoval, vocalNodeAttached, let player, let vocalNode {
            player.detach(node: vocalNode)
            vocalNodeAttached = false
            self.vocalNode = nil
        }
        startTransitionWatcherIfNeeded()
    }

    /// 当前歌曲的逐曲响度增益（load 前由 service 按存档算好；播放中改档位时重推）。
    func setLoudnessGain(_ db: Float) {
        pendingLoudnessGainDB = db
        effectsChain?.setLoudnessGain(db)
    }

    // MARK: 过渡（淡入/淡出）与响度回报

    private func rampVolume(to target: Float, duration: TimeInterval) {
        volumeRampTask?.cancel()
        guard let player else { return }
        let start = player.volume
        guard duration > 0.05, abs(start - target) > 0.001 else { player.volume = target; return }
        volumeRampTask = Task { [weak self] in
            let steps = max(2, Int(duration / 0.05))
            for step in 1...steps {
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard !Task.isCancelled, let self, let player = self.player else { return }
                player.volume = start + (target - start) * Float(step) / Float(steps)
            }
            if !Task.isCancelled { self?.volumeRampTask = nil }
        }
    }

    /// 淡化/律动：盯着当前歌曲的剩余时长，进窗口就把音量压到 0，
    /// 下一首 load 时由 fadeInArmed 接上淡入（非重叠的压低-抬起近似）。
    private func startTransitionWatcherIfNeeded() {
        transitionTask?.cancel()
        transitionTask = nil
        let mode = currentParameters.transition
        guard mode == .fade || mode == .gapless || mode == .rhythm else { return }
        let fadeDuration = mode.fadeOutDuration
        transitionTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard let self, self.state == .playing, let player = self.player else { continue }
                let duration = self.transitionReferenceDuration > 0
                    ? self.transitionReferenceDuration : (player.exactDuration ?? 0)
                guard duration > 0 else { continue }
                let remaining = duration - player.progress
                if remaining <= fadeDuration, remaining > 0.05 {
                    self.fadeOutArmed = true
                    self.rampVolume(to: 0, duration: remaining)
                    return
                }
            }
        }
    }

    private func reportLoudnessIfNeeded() {
        guard let key = loudnessKey,
              let meanSquare = loudnessAccumulator.meanSquareIfEnough(sampleRate: loudnessSampleRate)
        else { return }
        // tap 在主混音之后：信号已被引擎音量与本链响度增益缩放过，按已知量还原。
        let volume = max(Double(outputVolume), 0.0001)
        let gainLinear = pow(10.0, Double(effectsChain?.loudnessGainDB ?? 0) / 20.0)
        let corrected = meanSquare / (volume * volume * gainLinear * gainLinear)
        onLoudnessMeasured?(key, LoudnessAnalyzer.lufs(fromMeanSquarePerSample: corrected))
    }

    private func transition(to newState: AudioPlaybackState) {
        guard state != newState else { return }
        state = newState
        onStateChanged?()
    }

    func audioPlayerDidStartPlaying(player: AudioPlayer, with entryId: AudioEntryId) {
        guard player === self.player else { return }
        currentEntryID = entryId
        guard let target = initialSeek else { return }
        initialSeek = nil
        player.seek(to: target)
    }

    func audioPlayerStateChanged(player: AudioPlayer,
                                 with newState: AudioPlayerState, previous: AudioPlayerState) {
        guard player === self.player else { return }
        switch newState {
        case .playing:
            guard initialSeek == nil, !player.isSeeking, player.state == .playing else { return }
            let completedSeek = isSeeking
            isSeeking = false
            if !wantsPlayback { player.pause() }
            if fadeInArmed {
                fadeInArmed = false
                player.volume = 0
                rampVolume(to: outputVolume, duration: 0.8)
            } else if volumeRampTask == nil {
                player.volume = outputVolume
            }
            startTransitionWatcherIfNeeded()
            transition(to: wantsPlayback ? .playing : .paused)
            loadContinuation?.resume(returning: true)
            loadContinuation = nil
            if completedSeek { onSeekCompleted?() }
        case .bufferring, .running:
            transition(to: .loading)
        case .paused:
            if !isSeeking { transition(to: .paused) }
        case .ready, .stopped, .error, .disposed:
            break
        }
    }

    func audioPlayerDidFinishPlaying(player: AudioPlayer, entryId: AudioEntryId,
                                     stopReason: AudioPlayerStopReason, progress: Double, duration: Double) {
        #if os(iOS)
        zzTrace("deck.didFinish reason=\(stopReason) progress=\(progress) duration=\(duration) same=\(player === self.player) entryMatch=\(currentEntryID == entryId)")
        #endif
        guard player === self.player, currentEntryID == entryId, stopReason == .eof else { return }
        finishedPosition = progress
        isSeeking = false
        wantsPlayback = false
        loadContinuation?.resume(returning: false)
        loadContinuation = nil
        transition(to: .paused)
        onEnded?()
    }
    func audioPlayerUnexpectedError(player: AudioPlayer, error: AudioPlayerError) {
        guard player === self.player else { return }
        self.error = error
        isSeeking = false
        wantsPlayback = false
        transition(to: .paused)
        loadContinuation?.resume(returning: false)
        loadContinuation = nil
        onFailure?(error)
    }
    func audioPlayerDidFinishBuffering(player: AudioPlayer, with entryId: AudioEntryId) {}
    func audioPlayerDidCancel(player: AudioPlayer, queuedItems: [AudioEntryId]) {}
    func audioPlayerDidReadMetadata(player: AudioPlayer, metadata: [String: String]) {}
}

#endif
