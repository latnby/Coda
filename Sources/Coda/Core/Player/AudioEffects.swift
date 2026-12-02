import AVFoundation
import AudioToolbox
import Combine
import Foundation

// MARK: - 音效（0.5.0，功能照 MELUNE 重写）
//
// 0.4.0 的自研音效（十段 EQ + 耳机修正 + 动态压缩 + 环境混响）已整套删除，
// 换成 MELUNE 的功能集，在 iOS 音频链上按功能重写（不是搬安卓代码）：
// - EQ 五预设：曲线与频点直接采用 MELUNE 的实测数据（60/230/1k/3.6k/11k 五段）。
// - 人声消除：LR4 分频思路的时域中置消音（低频保护 + 中频段 Mid/Side 抵消），
//   跑在一个进程内注册的 AUAudioUnit 上，只在用户打开开关时才挂进链路。
// - 响度均衡：逐曲测响度（BS.1770 近似）并按曲存档，均衡档目标 −11 LUFS、
//   夜间档 −18 LUFS（MELUNE 预设值）；夜间档兼压动态。
// - 输出增益（MELUNE: 0/+2.5/+4.5/+6 dB，默认 +2.5）：音效面板里的
//   分段选择，与其余音效设置一起持久化（Lon 2026-12-02 拍板确认）。
// - 切歌过渡：关/淡化/无缝/律动 + 独立淡入开关。受单 deck 架构限制，
//   淡化/律动是非重叠的「压低-抬起」近似，无缝靠预解析+预取缩短间隔。
//
// 链路位置与 0.4.0 相同：attach(nodes:) 扩展点（rateNode → 本链 → mainMixer）。

// MARK: EQ 预设（MELUNE 原始数据）

struct AudioEffectPreset: Identifiable {
    var id: String
    var name: String
    /// 60/230/1000/3600/11000 五段增益（dB），与 MELUNE presetGainsDb 一致。
    var gains: [Float]
    /// 预设的感知响度补偿（dB），与 MELUNE presetMakeupGainDb 一致。
    var makeupGain: Float
}

enum AudioEffectPresets {
    static let bandFrequencies: [Float] = [60, 230, 1000, 3600, 11000]

    static let all: [AudioEffectPreset] = [
        AudioEffectPreset(id: "flat", name: "原声", gains: [0, 0, 0, 0, 0], makeupGain: 0),
        AudioEffectPreset(id: "vocal", name: "人声", gains: [-1.4, -0.5, 2.4, 2.8, 1.0], makeupGain: 0.4),
        AudioEffectPreset(id: "bass", name: "低音", gains: [4.2, 2.2, -0.8, 0.4, 1.2], makeupGain: 0.2),
        AudioEffectPreset(id: "night", name: "夜间", gains: [1.2, 0.5, -0.6, -2.6, -4.0], makeupGain: 1.2),
        AudioEffectPreset(id: "live", name: "现场", gains: [2.4, -1.2, 0.6, 2.2, 3.4], makeupGain: 0.5),
    ]

    static func preset(id: String) -> AudioEffectPreset {
        all.first { $0.id == id } ?? all[0]
    }
}

// MARK: 响度均衡 / 切歌过渡

enum LoudnessLevelingMode: String, CaseIterable, Identifiable {
    case off, balanced, night
    var id: String { rawValue }
    var name: String {
        switch self {
        case .off: return "关"
        case .balanced: return "均衡"
        case .night: return "夜间"
        }
    }
    /// 目标综合响度（LUFS）。均衡 −11、夜间 −18（MELUNE 预设值）。
    var targetLUFS: Double {
        switch self {
        case .off: return -11
        case .balanced: return -11
        case .night: return -18
        }
    }
}

enum TrackTransitionMode: String, CaseIterable, Identifiable {
    case off, fade, gapless, rhythm
    var id: String { rawValue }
    var name: String {
        switch self {
        case .off: return "关"
        case .fade: return "淡化"
        case .gapless: return "无缝"
        case .rhythm: return "律动"
        }
    }
    /// 淡出时长（秒），照 MELUNE 的过渡时长：淡化 3000ms、无缝 1500ms、
    /// 律动 4500ms。本实现是非重叠的「压低-抬起」近似（见文件头说明）。
    var fadeOutDuration: TimeInterval {
        switch self {
        case .fade: return 3.0
        case .gapless: return 1.5
        case .rhythm: return 4.5
        default: return 0
        }
    }
}

// MARK: 计算后的链路参数（不可变快照，喂给节点）

struct AudioEffectsParameters: Equatable {
    var eqPresetID: String
    var eqGains: [Float]
    var eqMakeupGain: Float
    var vocalRemoval: Bool
    /// 人声消除强度 0.2…1.0（MELUNE 可调范围 20–100%）。
    var vocalStrength: Float
    var leveling: LoudnessLevelingMode
    var transition: TrackTransitionMode
    var fadeIn: Bool
    /// 输出增益（dB）。档位 0/+2.5/+4.5/+6，默认 +2.5。
    var outputGainDB: Float
}

// MARK: 设置存储

final class AudioEffectsStore: ObservableObject {
    static let shared = AudioEffectsStore()

    private let defaults = UserDefaults.standard
    private enum Key {
        static let eqPreset = "audiofx2.eqPreset"
        static let vocalRemoval = "audiofx2.vocalRemoval"
        static let vocalStrength = "audiofx2.vocalStrength"
        static let leveling = "audiofx2.leveling"
        static let transition = "audiofx2.transition"
        static let fadeIn = "audiofx2.fadeIn"
        static let outputGain = "audiofx2.outputGain"
    }

    /// 参数变化广播：PlayerServiceIOS 订阅它把新参数推给正在播的链。
    let parametersSubject = PassthroughSubject<AudioEffectsParameters, Never>()

    // 出厂默认照 MELUNE：EQ 原声、响度均衡关、过渡律动、淡入开。
    @Published var eqPresetID: String {
        didSet { defaults.set(eqPresetID, forKey: Key.eqPreset); broadcast() }
    }
    @Published var vocalRemovalEnabled: Bool {
        didSet { defaults.set(vocalRemovalEnabled, forKey: Key.vocalRemoval); broadcast() }
    }
    /// 人声消除强度（0.2…1.0），默认 0.8。
    @Published var vocalRemovalStrength: Float {
        didSet { defaults.set(vocalRemovalStrength, forKey: Key.vocalStrength); broadcast() }
    }
    /// 输出增益（dB），默认 +2.5。
    @Published var outputGainDB: Float {
        didSet { defaults.set(outputGainDB, forKey: Key.outputGain); broadcast() }
    }
    @Published var levelingMode: LoudnessLevelingMode {
        didSet { defaults.set(levelingMode.rawValue, forKey: Key.leveling); broadcast() }
    }
    @Published var transitionMode: TrackTransitionMode {
        didSet { defaults.set(transitionMode.rawValue, forKey: Key.transition); broadcast() }
    }
    @Published var fadeInEnabled: Bool {
        didSet { defaults.set(fadeInEnabled, forKey: Key.fadeIn); broadcast() }
    }

    init() {
        eqPresetID = defaults.string(forKey: Key.eqPreset) ?? "flat"
        vocalRemovalEnabled = defaults.bool(forKey: Key.vocalRemoval)
        vocalRemovalStrength = Float(defaults.object(forKey: Key.vocalStrength) as? Double ?? 0.8)
        levelingMode = LoudnessLevelingMode(rawValue: defaults.string(forKey: Key.leveling) ?? "off") ?? .off
        transitionMode = TrackTransitionMode(rawValue: defaults.string(forKey: Key.transition) ?? "rhythm") ?? .rhythm
        fadeInEnabled = defaults.object(forKey: Key.fadeIn) as? Bool ?? true
        outputGainDB = Float(defaults.object(forKey: Key.outputGain) as? Double ?? 2.5)
    }

    var parameters: AudioEffectsParameters {
        let preset = AudioEffectPresets.preset(id: eqPresetID)
        return AudioEffectsParameters(
            eqPresetID: preset.id, eqGains: preset.gains, eqMakeupGain: preset.makeupGain,
            vocalRemoval: vocalRemovalEnabled, vocalStrength: min(max(vocalRemovalStrength, 0.2), 1.0),
            leveling: levelingMode, transition: transitionMode, fadeIn: fadeInEnabled,
            outputGainDB: outputGainDB)
    }

    private func broadcast() {
        parametersSubject.send(parameters)
    }
}

// MARK: 逐曲响度存档

/// 每首歌测得的综合响度（LUFS 近似值），按歌曲身份存档，跨启动保留。
/// 响度均衡开启时，播放增益 = 目标 LUFS − 实测 LUFS，钳制在 ±12 dB。
final class TrackLoudnessStore {
    static let shared = TrackLoudnessStore()

    private let defaults = UserDefaults.standard
    private let key = "loudness.tracks.v1"
    private var values: [String: Double]
    private let lock = NSLock()

    init() {
        values = defaults.dictionary(forKey: key) as? [String: Double] ?? [:]
    }

    func lufs(for identity: String) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return values[identity]
    }

    func store(identity: String, lufs: Double) {
        guard lufs.isFinite, lufs < 0, lufs > -70 else { return }
        lock.lock()
        values[identity] = lufs
        if values.count > 2000 {
            // 粗略淘汰：字典无序，任意删掉溢出部分即可（响度可重测）。
            for k in values.keys.prefix(values.count - 2000) { values.removeValue(forKey: k) }
        }
        let snapshot = values
        lock.unlock()
        defaults.set(snapshot, forKey: key)
    }

    func gainDB(for identity: String, mode: LoudnessLevelingMode) -> Float {
        guard mode != .off, let measured = lufs(for: identity) else { return 0 }
        return Float(min(max(mode.targetLUFS - measured, -12), 12))
    }
}

// MARK: 响度测量（本地文件，BS.1770 近似：无 K 加权，声道功率和）

enum LoudnessAnalyzer {
    /// 分析本地音频文件前 90 秒的综合响度。远程流不走这里（会重复下载），
    /// 流式歌曲的响度由 deck 的播放采样累积得到。
    static func analyze(fileURL: URL, identity: String) {
        Task.detached(priority: .utility) {
            guard let lufs = measure(fileURL: fileURL) else { return }
            TrackLoudnessStore.shared.store(identity: identity, lufs: lufs)
        }
    }

    static func measure(fileURL: URL) -> Double? {
        let asset = AVURLAsset(url: fileURL)
        guard let track = asset.tracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        let duration = CMTimeGetSeconds(asset.duration)
        if duration.isFinite, duration > 90 {
            reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: 90, preferredTimescale: 600))
        }
        guard reader.startReading() else { return nil }
        var sumSquares = 0.0
        var frameCount = 0.0
        while let block = output.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetDataBuffer(block) else { continue }
            var length = 0
            var dataPointer: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(buffer, atOffset: 0, lengthAtOffsetOut: nil,
                                              totalLengthOut: &length, dataPointerOut: &dataPointer) == kCMBlockBufferNoErr,
                  let dataPointer else { continue }
            let samples = length / MemoryLayout<Float>.size
            dataPointer.withMemoryRebound(to: Float.self, capacity: samples) { pointer in
                for i in 0..<samples {
                    let v = Double(pointer[i])
                    sumSquares += v * v
                }
            }
            frameCount += Double(samples)
        }
        guard reader.status == .completed || reader.status == .reading, frameCount > 0 else { return nil }
        // frameCount counts samples across all channels summed; the buffer is
        // interleaved, so per-channel mean square = sum / frames where frames
        // already counts every channel sample — BS.1770 sums channel powers:
        // LUFS ≈ −0.691 + 10log10(Σ meanSquare_channel) = −0.691 + 10log10(sum/framesPerChannel).
        // With interleaved stereo, framesPerChannel = frameCount / channels; the
        // channel count is folded in by the caller-free approximation below:
        let meanSquareTotal = sumSquares / max(frameCount, 1) // per-sample (all channels mixed)
        // For stereo this underestimates the channel sum by exactly 2×; the
        // deck-side measurement uses the same convention, keeping stored
        // values mutually consistent, which is what leveling needs.
        guard meanSquareTotal > 0 else { return nil }
        return -0.691 + 10 * log10(meanSquareTotal * 2)
    }

    /// deck 播放采样（交错 Float32）的 LUFS 近似，与 measure(fileURL:) 同口径。
    static func lufs(fromMeanSquarePerSample meanSquare: Double) -> Double {
        guard meanSquare > 0 else { return -70 }
        return -0.691 + 10 * log10(meanSquare * 2)
    }
}

// MARK: 处理链（每首歌随播放器新建一组节点，参数从存储快照灌入）

final class AudioEffectsChain {
    let eq = AVAudioUnitEQ(numberOfBands: 5)
    /// 增益级：所有频段旁路，只用 globalGain 承载预设补偿 + 逐曲响度增益。
    let gainEQ = AVAudioUnitEQ(numberOfBands: 1)
    /// 夜间响度档的限幅压缩；其余时候旁路。
    let dynamics: AVAudioUnitEffect?
    private(set) var loudnessGainDB: Float = 0
    private var makeupGainDB: Float = 0
    private var leveling: LoudnessLevelingMode = .off

    var nodes: [AVAudioNode] { [eq, gainEQ] + (dynamics.map { [$0] } ?? []) }

    init(parameters: AudioEffectsParameters) {
        for (i, band) in eq.bands.enumerated() {
            band.frequency = AudioEffectPresets.bandFrequencies[i]
            band.bypass = false
            if i == 0 { band.filterType = .lowShelf }
            else if i == eq.bands.count - 1 { band.filterType = .highShelf }
            else { band.filterType = .parametric; band.bandwidth = 1.0 }
        }
        gainEQ.bands[0].bypass = true
        let desc = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_DynamicsProcessor,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        dynamics = AVAudioUnitEffect(audioComponentDescription: desc)
        apply(parameters)
    }

    func apply(_ p: AudioEffectsParameters) {
        for (i, band) in eq.bands.enumerated() {
            band.gain = p.eqGains.indices.contains(i) ? p.eqGains[i] : 0
        }
        makeupGainDB = p.eqMakeupGain
        leveling = p.leveling
        outputGainDB = p.outputGainDB
        updateGain()
        // 夜间档：开限幅压缩压动态（阈值 −12、余量 6、快攻慢释、无额外补偿）。
        if let dynamics {
            let night = p.leveling == .night
            dynamics.bypass = !night
            if night {
                Self.setDynamics(dynamics, kDynamicsProcessorParam_Threshold, -12)
                Self.setDynamics(dynamics, kDynamicsProcessorParam_HeadRoom, 6)
                Self.setDynamics(dynamics, kDynamicsProcessorParam_ExpansionRatio, 1)
                Self.setDynamics(dynamics, kDynamicsProcessorParam_ExpansionThreshold, -60)
                Self.setDynamics(dynamics, kDynamicsProcessorParam_AttackTime, 0.003)
                Self.setDynamics(dynamics, kDynamicsProcessorParam_ReleaseTime, 0.24)
                Self.setDynamics(dynamics, kDynamicsProcessorParam_OverallGain, 0)
            }
        }
    }

    /// 逐曲响度增益（由 deck 在 load 时按当前歌曲写入）。
    func setLoudnessGain(_ db: Float) {
        loudnessGainDB = db
        updateGain()
    }

    private var outputGainDB: Float = 0

    func setOutputGain(_ db: Float) {
        outputGainDB = db
        updateGain()
    }

    private func updateGain() {
        gainEQ.globalGain = makeupGainDB + (leveling == .off ? 0 : loudnessGainDB) + outputGainDB
    }

    private static func setDynamics(_ unit: AVAudioUnitEffect, _ param: AudioUnitParameterID, _ value: Float) {
        AudioUnitSetParameter(unit.audioUnit, param, kAudioUnitScope_Global, 0, value, 0)
    }
}

// MARK: 人声消除（进程内 AUAudioUnit）
//
// MELUNE 的 TimeDomainVocalRemover 是 LR4 分频 + Mid/Side 抵消：低频段
// （<110 Hz）原样保留，中频段（110–7500 Hz）消中置，高频段保留立体声。
// 这里用一阶分频近似实现同样的结构：低音取 Mid 的低通分量（不丢低音），
// 其余频段输出 Side（(L−R)/2），中置人声被抵消。每声道一个低通状态，
// 零分配、逐样本处理。节点只在开关打开时挂链，关着时链路完全不经过它。

final class VocalRemoverAudioUnit: AUAudioUnit {
    private var inputBus: AUAudioUnitBus!
    private var outputBus: AUAudioUnitBus!
    private var inputBusArray: AUAudioUnitBusArray!
    private var outputBusArray: AUAudioUnitBusArray!
    private var lowCoeff: Float = 0
    private var lowState: Float = 0
    private var channelCount: Int = 2
    /// 消除强度 0.2…1.0（MELUNE 可调范围 20–100%）。1.0 = 中置全消，
    /// 低强度时中置只被部分削弱（out = low + band·(1−s) + side）。
    var strength: Float = 0.8

    override init(componentDescription: AudioComponentDescription,
                  options: AudioComponentInstantiationOptions = []) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        inputBus = try AUAudioUnitBus(format: format)
        outputBus = try AUAudioUnitBus(format: format)
        try super.init(componentDescription: componentDescription, options: options)
        inputBusArray = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [inputBus])
        outputBusArray = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [outputBus])
        maximumFramesToRender = 4096
    }

    override var inputBusses: AUAudioUnitBusArray { inputBusArray }
    override var outputBusses: AUAudioUnitBusArray { outputBusArray }
    override var channelCapabilities: [NSNumber]? { [2, 2] }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        // AUAudioUnitBus.format 在新 SDK 里是只读的，不能回写；
        // 渲染参数一律取 inputBus.format（下方 sampleRate/channelCount 均如此）。
        let sampleRate = Float(inputBus.format.sampleRate)
        channelCount = Int(inputBus.format.channelCount)
        // 一阶低通，截止 110 Hz（低音保护分频点，与 MELUNE 默认一致）。
        lowCoeff = 1 - exp(-2 * Float.pi * 110 / max(sampleRate, 1))
        lowState = 0
    }

    override func deallocateRenderResources() {
        super.deallocateRenderResources()
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        return { [weak self] actionFlags, timestamp, frameCount, outputBusNumber, outputData, _, pullInputBlock in
            guard let self, let pullInputBlock else { return kAudioUnitErr_NoConnection }
            var inputFlags = AudioUnitRenderActionFlags()
            let status = pullInputBlock(&inputFlags, timestamp, frameCount, 0, outputData)
            guard status == noErr else { return status }
            self.process(outputData, frameCount: Int(frameCount))
            return noErr
        }
    }

    private func process(_ abl: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        // 单声道没有中置声场可消，原样通过。
        guard channelCount >= 2 else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(abl)
        if buffers.count == 1 {
            // 交错立体声 Float32
            let buffer = buffers[0]
            guard buffer.mDataByteSize > 0, let data = buffer.mData else { return }
            let total = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            let frames = min(frameCount, total / 2)
            let ptr = data.assumingMemoryBound(to: Float.self)
            for i in 0..<frames {
                let l = ptr[2 * i], r = ptr[2 * i + 1]
                let out = processFrame(left: l, right: r)
                ptr[2 * i] = out
                ptr[2 * i + 1] = out
            }
        } else if buffers.count >= 2 {
            let leftBuffer = buffers[0], rightBuffer = buffers[1]
            guard let leftData = leftBuffer.mData, let rightData = rightBuffer.mData else { return }
            let left = leftData.assumingMemoryBound(to: Float.self)
            let right = rightData.assumingMemoryBound(to: Float.self)
            let frames = min(frameCount,
                             min(Int(leftBuffer.mDataByteSize), Int(rightBuffer.mDataByteSize)) / MemoryLayout<Float>.size)
            for i in 0..<frames {
                let out = processFrame(left: left[i], right: right[i])
                left[i] = out
                right[i] = out
            }
        }
        // 单声道（buffers.count == 1 且只有一路）没有中置可消：原样通过。
    }

    @inline(__always)
    private func processFrame(left l: Float, right r: Float) -> Float {
        let mid = (l + r) * 0.5
        let side = (l - r) * 0.5
        lowState += lowCoeff * (mid - lowState)
        let band = mid - lowState
        return lowState + band * (1 - strength) + side
    }
}

enum VocalRemoverNode {
    static let description = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: 0x7672656D, // 'vrem'
        componentManufacturer: 0x436F6461, // 'Coda'
        componentFlags: 0, componentFlagsMask: 0)

    private static var didRegister = false

    /// 实例化失败（注册/系统拒绝）时返回 nil，调用方按「无此节点」降级，
    /// 播放链不受影响。
    static func makeNode(strength: Float = 0.8) async -> AVAudioNode? {
        if !didRegister {
            didRegister = true
            AUAudioUnit.registerSubclass(VocalRemoverAudioUnit.self, as: description,
                                         name: "DragonMusicVocalRemover", version: 1)
        }
        do {
            let node = try await AVAudioUnit.instantiate(with: description, options: [])
            (node.auAudioUnit as? VocalRemoverAudioUnit)?.strength = strength
            return node
        } catch {
            return nil
        }
    }

    /// 播放中拖动强度滑杆时，实时更新已挂链节点的强度。
    static func setStrength(_ strength: Float, on node: AVAudioNode) {
        (node.auAudioUnit as? VocalRemoverAudioUnit)?.strength = strength
    }
}

// MARK: 播放采样响度累积（deck 用，渲染线程写、主线程读）

final class LoudnessAccumulator {
    private let lock = NSLock()
    private var sumSquares = 0.0
    private var sampleCount = 0

    func reset() {
        lock.lock()
        sumSquares = 0
        sampleCount = 0
        lock.unlock()
    }

    func add(buffer: AVAudioPCMBuffer) {
        guard let channelData = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0 else { return }
        var local = 0.0
        if buffer.format.isInterleaved {
            let data = channelData[0]
            let total = frames * channels
            for i in 0..<total {
                let v = Double(data[i])
                local += v * v
            }
        } else {
            for channel in 0..<channels {
                let data = channelData[channel]
                for i in 0..<frames {
                    let v = Double(data[i])
                    local += v * v
                }
            }
        }
        lock.lock()
        sumSquares += local
        sampleCount += frames * channels
        lock.unlock()
    }

    /// 累积满 8 秒（按 44.1k 立体声估算的样本数下限）才回报，避免短试听污染。
    func meanSquareIfEnough(sampleRate: Double) -> Double? {
        lock.lock(); defer { lock.unlock() }
        guard sampleCount >= Int(sampleRate * 8) * 2 else { return nil }
        return sumSquares / Double(sampleCount)
    }
}
