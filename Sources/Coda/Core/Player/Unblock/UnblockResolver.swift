import Foundation
import os.log

/// Finds a full-length stream for a track its own platform will not play:
/// the mirror and parsing services first, then the other platforms
/// (signed-in ones first), with Qishui last. All sources run in parallel
/// as a race (0.5.0: Qishui joins the race after a short delay instead of
/// waiting for a whole serial phase). The first source in priority order
/// wins — but only for a short grace window; after the grace, the first
/// success wins outright so a hanging preferred source cannot stall
/// playback for seconds.
enum UnblockResolver {
    enum Purpose {
        case playback
        /// Prefetch skips Qishui, which downloads the whole file up front.
        case prefetch
    }

    struct Resolution {
        let source: ResolvedAudioSource?
        /// Sources that were tried and failed, plus the one returned.
        let attemptedSources: Set<AudioSourceID>
    }

    static let sourceTimeout: TimeInterval = 8
    static let totalTimeout: TimeInterval = 15
    /// Qishui needs time to fetch and decrypt.
    static let qishuiTimeout: TimeInterval = 20
    /// 优先源的「让位窗口」：窗口内按优先级取胜，窗口过后先到先用。
    static let priorityGrace: TimeInterval = 1.5
    /// 汽水在竞速中延迟这么久才启动：它取流最重，先让轻量源跑。
    static let qishuiStartDelay: TimeInterval = 2.5

    private static let log = Logger(subsystem: "wow.caicai.coda", category: "audio-source")
    private static let parallelSources: [any UnblockSource] = [
        MirrorUnblockSource(), ParserUnblockSource(), LXUnblockSource(), NeteaseUnblockSource(), QQUnblockSource(), KugouUnblockSource(),
    ]
    private static let lastSource: any UnblockSource = QishuiUnblockSource()

    static func resolve(
        _ track: Track,
        quality: AudioQuality,
        excluding excluded: Set<AudioSourceID> = [],
        purpose: Purpose = .playback
    ) async -> Resolution {
        let query = UnblockQuery(track: track)
        let origin = AudioSourceID(platform: query.origin)
        let usable = parallelSources.filter { $0.id != origin && !excluded.contains($0.id) }
        let ordered = await order(usable)
        var entries: [RaceEntry] = ordered.map { RaceEntry(source: $0, timeout: sourceTimeout, delay: 0) }
        if purpose == .playback, lastSource.id != origin, !excluded.contains(lastSource.id),
           await lastSource.isAvailable() {
            entries.append(RaceEntry(source: lastSource, timeout: qishuiTimeout, delay: qishuiStartDelay))
        }
        guard !entries.isEmpty else { return Resolution(source: nil, attemptedSources: []) }
        let (winner, failed) = await race(entries, query: query, quality: quality)
        var attempted = failed
        if let winner { attempted.insert(winner.id) }
        return Resolution(source: winner, attemptedSources: attempted)
    }

    private struct RaceEntry {
        let source: any UnblockSource
        let timeout: TimeInterval
        let delay: TimeInterval
    }

    /// The tiers the source serving a gray track offers, for the quality menu.
    static func qualityOptions(for track: Track, source id: AudioSourceID) async -> [AudioQualityOption] {
        guard let source = (parallelSources + [lastSource]).first(where: { $0.id == id }) else { return [] }
        let options = (try? await source.qualityOptions(UnblockQuery(track: track))) ?? []
        return AudioQualityOption.unified(options)
    }

    /// Mirrors first, in listed order; then platforms with a saved account
    /// before anonymous ones.
    private static func order(_ sources: [any UnblockSource]) async -> [any UnblockSource] {
        var signedIn: [any UnblockSource] = []
        var anonymous: [any UnblockSource] = []
        for source in sources {
            if source.id.isMirror { continue }
            if await source.isSignedIn() { signedIn.append(source) } else { anonymous.append(source) }
        }
        return sources.filter { $0.id.isMirror } + signedIn + anonymous
    }

    private enum State { case pending, failed, found(UnblockStream) }
    private enum Event { case finished(Int, UnblockStream?), deadline, grace }

    private static func race(
        _ entries: [RaceEntry],
        query: UnblockQuery,
        quality: AudioQuality
    ) async -> (ResolvedAudioSource?, Set<AudioSourceID>) {
        await withTaskGroup(of: Event.self) { group in
            for (index, entry) in entries.enumerated() {
                group.addTask {
                    .finished(index, await attempt(entry.source, query: query, quality: quality,
                                                   timeout: entry.timeout, delay: entry.delay))
                }
            }
            let hasDelayed = entries.contains { $0.delay > 0 }
            group.addTask {
                let limit = hasDelayed ? qishuiStartDelay + qishuiTimeout : totalTimeout
                try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
                return .deadline
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(priorityGrace * 1_000_000_000))
                return .grace
            }
            defer { group.cancelAll() }

            var states = Array(repeating: State.pending, count: entries.count)
            var failed = Set<AudioSourceID>()
            var graceElapsed = false

            /// Priority-ordered decision. Before the grace, a success only
            /// wins once every higher-priority source has failed; after the
            /// grace, the earliest success in order wins immediately.
            func decide() -> ResolvedAudioSource? {
                for (position, state) in states.enumerated() {
                    if case .found(let stream) = state {
                        if graceElapsed {
                            return ResolvedAudioSource(id: entries[position].source.id, url: stream.url,
                                                       quality: stream.quality, bitrate: stream.bitrate,
                                                       title: stream.title)
                        }
                        let earlierFailed = states[..<position].allSatisfy {
                            if case .failed = $0 { return true }
                            return false
                        }
                        if earlierFailed {
                            return ResolvedAudioSource(id: entries[position].source.id, url: stream.url,
                                                       quality: stream.quality, bitrate: stream.bitrate,
                                                       title: stream.title)
                        }
                        return nil
                    }
                    if case .pending = state { break }
                }
                return nil
            }

            for await event in group {
                switch event {
                case .deadline:
                    return (nil, failed)
                case .grace:
                    graceElapsed = true
                    if let winner = decide() { return (winner, failed) }
                case .finished(let index, let stream):
                    if let stream { states[index] = .found(stream) } else {
                        states[index] = .failed
                        failed.insert(entries[index].source.id)
                    }
                    if let winner = decide() { return (winner, failed) }
                    if !states.contains(where: { if case .pending = $0 { return true }; return false }) {
                        return (nil, failed)
                    }
                }
            }
            return (nil, failed)
        }
    }

    /// One source's answer; failures are logged and read as "no stream".
    private static func attempt(
        _ source: any UnblockSource,
        query: UnblockQuery,
        quality: AudioQuality,
        timeout: TimeInterval,
        delay: TimeInterval = 0
    ) async -> UnblockStream? {
        if delay > 0 {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return nil }
        }
        if await UnblockFailureMemory.shared.remembersMiss(source.id, query) { return nil }
        do {
            let stream = try await withTimeout(timeout) { try await source.resolve(query, quality: quality) }
            if stream == nil, !Task.isCancelled {
                await UnblockFailureMemory.shared.rememberMiss(source.id, query)
            }
            return stream
        } catch {
            if !Task.isCancelled {
                log.error("source=\(source.id.rawValue, privacy: .public) operation=resolve error=\(error.localizedDescription, privacy: .public)")
            }
            return nil
        }
    }

    private struct TimeoutError: LocalizedError {
        var errorDescription: String? { "Audio-source lookup timed out" }
    }

    private static func withTimeout<T>(
        _ seconds: TimeInterval,
        _ operation: @escaping @Sendable () async throws -> T?
    ) async throws -> T? {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw TimeoutError()
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { return nil }
            return result
        }
    }
}

/// Remembers, for a while, that a source has no copy of a song, so skipping
/// back and forth does not search every platform again.
actor UnblockFailureMemory {
    static let shared = UnblockFailureMemory()
    static let lifetime: TimeInterval = 10 * 60

    private struct Key: Hashable {
        let source: AudioSourceID
        let query: UnblockQuery
    }

    private var misses: [Key: Date] = [:]

    func remembersMiss(_ source: AudioSourceID, _ query: UnblockQuery) -> Bool {
        let key = Key(source: source, query: query)
        guard let expiry = misses[key] else { return false }
        if expiry > Date() { return true }
        misses[key] = nil
        return false
    }

    func rememberMiss(_ source: AudioSourceID, _ query: UnblockQuery) {
        let now = Date()
        if misses.count > 500 { misses = misses.filter { $0.value > now } }
        misses[Key(source: source, query: query)] = now.addingTimeInterval(Self.lifetime)
    }

    func removeAll() {
        misses.removeAll()
    }
}
