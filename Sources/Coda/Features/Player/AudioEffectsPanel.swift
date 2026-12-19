import SwiftUI

/// 音效面板（0.5.0）：播放页「更多」菜单进入，组织照 MELUNE 的音效面板 +
/// 音频引擎设置页：EQ 五预设、人声消除、响度均衡、切歌过渡、淡入。
/// 旧 0.4.0 面板（十段 EQ/耳机修正/环境混响）已整套删除。
struct AudioEffectsPanel: View {
    @ObservedObject private var store = AudioEffectsStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    statusLine
                    equalizerSection
                    vocalRemovalSection
                    levelingSection
                    outputGainSection
                    transitionSection
                    fadeInSection
                    footer
                }
                .padding(20)
            }
            .navigationTitle("音效")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private var statusLine: some View {
        let presetName = AudioEffectPresets.preset(id: store.eqPresetID).name
        let levelingName = store.levelingMode.name
        let transitionName = store.transitionMode.name
        let vocal = store.vocalRemovalEnabled ? "人声消除 \(Int(store.vocalRemovalStrength * 100))%" : "人声消除关"
        return Text("当前：均衡·\(presetName) · \(vocal) · 响度\(levelingName) · 过渡\(transitionName)")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: EQ 五预设

    private var equalizerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("均衡器").font(.subheadline.weight(.semibold))
            Text("五段均衡（60/230/1k/3.6k/11k），曲线照 MELUNE 的预设。")
                .font(.caption).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 10)], spacing: 10) {
                ForEach(AudioEffectPresets.all) { preset in
                    presetChip(id: preset.id, name: preset.name)
                }
            }
        }
    }

    private func presetChip(id: String, name: String) -> some View {
        let selected = store.eqPresetID == id
        return Button {
            store.eqPresetID = id
        } label: {
            Text(name)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color.secondary.opacity(0.15)),
                            in: RoundedRectangle(cornerRadius: 10))
                .foregroundStyle(selected ? .white : .primary)
        }
        .buttonStyle(.plain)
    }

    // MARK: 人声消除

    private var vocalRemovalSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("人声消除").font(.subheadline.weight(.semibold))
                    Text("把居中的人声压下去，留伴奏；低音不受影响。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: $store.vocalRemovalEnabled).labelsHidden()
            }
            if store.vocalRemovalEnabled {
                HStack(spacing: 10) {
                    Text("强度").font(.caption).foregroundStyle(.secondary)
                    Slider(value: $store.vocalRemovalStrength, in: 0.2...1.0, step: 0.05)
                    Text("\(Int(store.vocalRemovalStrength * 100))%")
                        .font(.caption.monospacedDigit())
                        .frame(width: 36, alignment: .leading)
                }
            }
        }
    }

    // MARK: 响度均衡

    private var levelingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("响度均衡").font(.subheadline.weight(.semibold))
            Text("每首歌测一次响度存下来，播放时按档位把音量拉齐。没测过的歌不补。")
                .font(.caption).foregroundStyle(.secondary)
            Picker("响度均衡", selection: $store.levelingMode) {
                ForEach(LoudnessLevelingMode.allCases) { mode in
                    Text(mode.name).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            if store.levelingMode == .night {
                Text("夜间档目标 −18 LUFS 并压动态，半夜听歌不会忽大忽小。")
                    .font(.caption).foregroundStyle(.secondary)
            } else if store.levelingMode == .balanced {
                Text("均衡档目标 −11 LUFS，歌与歌之间音量齐。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: 输出增益

    private var outputGainSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("输出增益").font(.subheadline.weight(.semibold))
            Text("整体输出再抬一点，默认 +2.5 dB。")
                .font(.caption).foregroundStyle(.secondary)
            Picker("输出增益", selection: $store.outputGainDB) {
                ForEach([Float(0), 2.5, 4.5, 6.0], id: \.self) { gain in
                    Text(gain == 0 ? "0 dB" : String(format: "+%.1f dB", gain)).tag(gain)
                }
            }
            .pickerStyle(.segmented)
        }
    }

    // MARK: 切歌过渡 + 淡入

    private var transitionSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("切歌过渡").font(.subheadline.weight(.semibold))
            Text("单播放器架构下的「压低-抬起」过渡，不是两轨重叠交叉。")
                .font(.caption).foregroundStyle(.secondary)
            Picker("切歌过渡", selection: $store.transitionMode) {
                ForEach(TrackTransitionMode.allCases) { mode in
                    Text(mode.name).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            if store.transitionMode == .gapless {
                Text("无缝靠提前解析与预取缩短换歌间隔，切换时淡出 1.5 秒。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var fadeInSection: some View {
        Toggle(isOn: $store.fadeInEnabled) {
            VStack(alignment: .leading, spacing: 3) {
                Text("淡入").font(.subheadline.weight(.semibold))
                Text("每首歌开头 0.8 秒音量渐起。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var footer: some View {
        Text("EQ 曲线与响度目标照 MELUNE 的数据。音效在播放中切换即时生效；总开关就是均衡预设「原声」+ 其余功能全关。")
            .font(.caption2)
            .foregroundStyle(.secondary)
    }
}
