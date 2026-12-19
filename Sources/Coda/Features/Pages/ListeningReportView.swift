import SwiftUI

/// The insight entry card on the 「我的」 page: the title plus this week's
/// listening time as the teaser. (Renamed 听歌报告 → 听歌洞察 in 0.5.0.)
struct ListeningReportEntryCard: View {
    @ObservedObject private var stats = ListeningStatsStore.shared
    @State private var showReport = false

    var body: some View {
        Button {
            showReport = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "chart.bar.fill")
                    .font(.title3)
                    .foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("听歌洞察")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text("本周 / 本月 / 今年，可按平台看")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if !weekTeaser.isEmpty {
                    Text(weekTeaser)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showReport) {
            NavigationStack {
                ListeningReportView()
            }
        }
    }

    private var weekTeaser: String {
        let seconds = stats.summary(for: .week).totalSeconds
        guard seconds > 0 else { return "" }
        return "本周 \(ListeningReportFormat.duration(seconds))"
    }
}

/// 听歌洞察 (0.5.0, modelled on MELUNE's listening stats): period totals, a
/// tappable trend chart with a daily-average line, top songs/artists, and a
/// platform filter — no platform selected means all platforms combined;
/// selecting one scopes every metric on the page to that platform. Events
/// have carried their platform since the report first shipped, so the
/// per-platform view covers the full history, not just new plays.
struct ListeningReportView: View {
    @ObservedObject private var stats = ListeningStatsStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var period: ListeningStatsStore.Period = .week
    @State private var provider: MusicProvider?
    @State private var selectedBucket: String?

    var body: some View {
        let summary = stats.summary(for: period, provider: provider)
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Picker("时段", selection: $period) {
                    ForEach(ListeningStatsStore.Period.allCases, id: \.self) { period in
                        Text(period.rawValue).tag(period)
                    }
                }
                .pickerStyle(.segmented)

                platformFilter

                if period == .year {
                    Text("本机记录从 2026 年 11 月 28 日开始，「今年」只包含这之后的数据。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if summary.totalSeconds <= 0 {
                    Text(provider == nil
                         ? "还没有听歌记录。听歌洞察从 0.2.4 起在本机记录，听上几首再来看看。"
                         : "这个时段还没有\(provider!.name)的听歌记录。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    headline(summary)
                    todayStrip
                    trendChart
                    topSongs(summary)
                    topArtists(summary)
                    if provider == nil { platformShare(summary) }
                    if let hour = summary.peakHour {
                        Text("你最爱在\(ListeningReportFormat.hourBand(hour))听歌，\(hour) 点前后听得最多。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }

                Text("数据只存在这台设备上，不上传。")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(16)
        }
        .navigationTitle("听歌洞察")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .platformTopBarLeading) {
                Button("关闭") { dismiss() }
            }
        }
        .onChange(of: period) { _ in selectedBucket = nil }
        .onChange(of: provider) { _ in selectedBucket = nil }
    }

    // MARK: - Platform filter

    private var platformFilter: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                platformChip(nil, title: "全部平台")
                ForEach(MusicProvider.allCases, id: \.self) { item in
                    platformChip(item, title: item.name)
                }
            }
        }
    }

    private func platformChip(_ item: MusicProvider?, title: String) -> some View {
        let selected = provider == item
        return Button {
            provider = item
        } label: {
            HStack(spacing: 6) {
                if let item {
                    Circle().fill(Self.color(for: item)).frame(width: 8, height: 8)
                }
                Text(title).font(.subheadline.weight(selected ? .semibold : .regular))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(selected ? AnyShapeStyle(Color.accentColor.opacity(0.16)) : AnyShapeStyle(Color.secondary.opacity(0.10)),
                        in: Capsule())
            .foregroundStyle(selected ? Color.accentColor : Color.primary)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Headline

    private func headline(_ summary: ListeningStatsStore.Summary) -> some View {
        HStack(spacing: 12) {
            statBlock(title: "总时长", value: ListeningReportFormat.duration(summary.totalSeconds))
            statBlock(title: "听歌", value: "\(summary.playCount) 首")
            statBlock(title: "听歌天数", value: "\(summary.activeDays) 天")
        }
    }

    private var todayStrip: some View {
        let today = stats.today(provider: provider)
        return Text("今日已听 \(ListeningReportFormat.duration(today.seconds)) · \(today.plays) 首")
            .font(.subheadline)
            .foregroundStyle(.secondary)
    }

    private func statBlock(title: String, value: String) -> some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.title3.weight(.bold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Trend chart

    private var trendChart: some View {
        let buckets = stats.series(for: period, provider: provider)
        let maxSeconds = max(buckets.map(\.seconds).max() ?? 0, 1)
        let average = buckets.isEmpty ? 0 : buckets.reduce(0) { $0 + $1.seconds } / Double(buckets.count)
        let selected = buckets.first { $0.id == selectedBucket }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(period == .year ? "月均" : "日均")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(ListeningReportFormat.duration(average))
                        .font(.title3.weight(.bold))
                }
                Spacer()
                if let selected {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(selected.id.hasPrefix("w") || period == .week ? "周\(selected.label)" : selected.label)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("\(ListeningReportFormat.duration(selected.seconds)) · \(selected.plays) 首")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                    }
                }
            }
            ZStack(alignment: .bottom) {
                GeometryReader { geo in
                    let y = geo.size.height * CGFloat(1 - average / maxSeconds)
                    Path { path in
                        path.move(to: CGPoint(x: 0, y: y))
                        path.addLine(to: CGPoint(x: geo.size.width, y: y))
                    }
                    .stroke(Color.secondary.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                }
                HStack(alignment: .bottom, spacing: period == .month ? 2 : 6) {
                    ForEach(buckets) { bucket in
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(selectedBucket == bucket.id ? Color.accentColor : Color.accentColor.opacity(0.45))
                            .frame(height: max(bucket.seconds > 0 ? 3 : 1.5, 118 * CGFloat(bucket.seconds / maxSeconds)))
                            .frame(maxWidth: .infinity)
                            .contentShape(Rectangle())
                            .onTapGesture { selectedBucket = bucket.id }
                    }
                }
            }
            .frame(height: 118)
            HStack(spacing: period == .month ? 2 : 6) {
                ForEach(Array(buckets.enumerated()), id: \.element.id) { index, bucket in
                    Text(period == .month && index % 5 != 0 ? "" : bucket.label)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(14)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Top lists

    private func topSongs(_ summary: ListeningStatsStore.Summary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("最爱歌曲")
                .font(.headline)
            ForEach(Array(summary.topSongs.enumerated()), id: \.element.id) { index, song in
                HStack(spacing: 10) {
                    Text("\(index + 1)")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(Theme.accent)
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(song.name)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        Text(song.artists)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Text("\(song.plays) 次")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func topArtists(_ summary: ListeningStatsStore.Summary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("最爱歌手")
                .font(.headline)
            ForEach(Array(summary.topArtists.enumerated()), id: \.element.id) { index, artist in
                HStack(spacing: 10) {
                    Text("\(index + 1)")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(Theme.accent)
                        .frame(width: 18)
                    Text(artist.name)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    Spacer()
                    Text("\(artist.plays) 次")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func platformShare(_ summary: ListeningStatsStore.Summary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("平台分布")
                .font(.headline)
            GeometryReader { proxy in
                HStack(spacing: 2) {
                    ForEach(summary.platformShares) { share in
                        Rectangle()
                            .fill(Self.color(for: share.provider))
                            .frame(width: max(2, proxy.size.width * CGFloat(share.seconds / max(summary.totalSeconds, 1))))
                    }
                }
            }
            .frame(height: 10)
            .clipShape(Capsule())
            ForEach(summary.platformShares) { share in
                HStack(spacing: 6) {
                    Circle()
                        .fill(Self.color(for: share.provider))
                        .frame(width: 8, height: 8)
                    Text(share.provider.name)
                        .font(.caption)
                    Spacer()
                    Text("\(Int((share.seconds / max(summary.totalSeconds, 1) * 100).rounded()))%")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private static func color(for provider: MusicProvider) -> Color {
        switch provider {
        case .netease: return .red
        case .qq: return .green
        case .kugou: return .blue
        case .qishui: return .orange
        }
    }
}

enum ListeningReportFormat {
    static func duration(_ seconds: Double) -> String {
        if seconds >= 3600 {
            let hours = seconds / 3600
            return hours >= 10 ? "\(Int(hours.rounded())) 小时" : String(format: "%.1f 小时", hours)
        }
        return "\(max(1, Int((seconds / 60).rounded()))) 分钟"
    }

    static func hourBand(_ hour: Int) -> String {
        switch hour {
        case 6..<9: return "早晨"
        case 9..<12: return "上午"
        case 12..<14: return "中午"
        case 14..<18: return "下午"
        case 18..<23: return "晚上"
        default: return "深夜"
        }
    }
}
