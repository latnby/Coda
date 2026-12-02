import Foundation

/// 播放地址预解析缓存（0.5.0 出声提速）：点歌前把队列后面几首的播放地址
/// 提前解析好存 8 分钟；点歌时命中即直接起播，跳过平台解析、换源竞速
/// 与汽水签名。命中要求存档的音质档位不低于当前请求的档位，所以
/// 「始终最高音质」不会被低档位预解析悄悄顶替；试听片段不入库。
actor ResolvedPlaybackCache {
    static let shared = ResolvedPlaybackCache()
    static let ttl: TimeInterval = 8 * 60

    struct Entry {
        var url: URL
        var servedQuality: String?
        var unblockSourceID: AudioSourceID?
        var unblockDisplayName: String?
        var externalQualityTitle: String?
        var externalBitrate: Int?
        var storedAt: Date
    }

    private var entries: [String: Entry] = [:]

    func lookup(track: Track, minimumQuality: AudioQuality) -> Entry? {
        guard let entry = entries[track.aggregateIdentity],
              Date().timeIntervalSince(entry.storedAt) < Self.ttl else { return nil }
        if let served = entry.servedQuality,
           let servedQuality = AudioQuality(rawValue: served),
           Self.rank(servedQuality) < Self.rank(minimumQuality) { return nil }
        return entry
    }

    func store(track: Track, url: URL, servedQuality: String?,
               unblock: (id: AudioSourceID, displayName: String?, title: String?, bitrate: Int?)?) {
        if entries.count > 200 { entries.removeAll() }
        entries[track.aggregateIdentity] = Entry(
            url: url, servedQuality: servedQuality,
            unblockSourceID: unblock?.id, unblockDisplayName: unblock?.displayName,
            externalQualityTitle: unblock?.title, externalBitrate: unblock?.bitrate,
            storedAt: Date())
    }

    private static func rank(_ quality: AudioQuality) -> Int {
        switch quality {
        case .standard: return 0
        case .higher: return 1
        case .exhigh: return 2
        case .lossless: return 3
        case .hires: return 4
        case .jyeffect: return 5
        case .sky: return 6
        case .jymaster: return 7
        }
    }
}
