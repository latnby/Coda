import SwiftUI

/// 个人中心 + 设置 (0.5.0, iPhone): replaces the settings sheet's plain form
/// with MELUNE's layout — a profile card on top, then grouped cards whose
/// rows carry a title, a small explanatory subtitle and the current value
/// on the right. Every section that used to live in SettingsView is reused
/// as-is (accounts incl. 洛雪音源， storage, sync, about), so no function
/// moves or disappears; the hero's old shortcut actions （最近/云盘/排行/
/// 下载/退出） live on as rows under the profile card.
struct ProfileSettingsView: View {
    /// Called when a row needs the login sheet: the host dismisses this
    /// sheet first, then presents login (two sheets cannot stack).
    var onRequestLogin: () -> Void = {}

    @EnvironmentObject private var settings: SettingsManager
    @EnvironmentObject private var account: AccountStore
    @Environment(\.openDestination) private var openDestination
    @ObservedObject private var effects = AudioEffectsStore.shared
    @StateObject private var accountsPresentation = MusicAccountsPresentation()
    @StateObject private var storageModel = StorageSpaceModel()
    @State private var pendingStorageDeletion: StorageItem?
    @State private var automaticCacheLimitMB: Int?
    @State private var showsDisclaimer = false
    @State private var showAudioEffects = false
    #if DEBUG
    @State private var showsOnboardingPreview = false
    #endif

    var body: some View {
        Form {
            Group {
                profileSection
                quickActionsSection
                MusicAccountsSection(presentation: accountsPresentation)
                playbackSection
                StorageSpaceSections(model: storageModel, pendingDeletion: $pendingStorageDeletion,
                                     automaticLimitMB: automaticCacheLimitMB) {
                    openDestination(.downloaded)
                }
                if account.provider == .netease { SyncSettingsSection() }
                AboutSections(showsDisclaimer: $showsDisclaimer)
                #if DEBUG
                TemporarySettingsSection(showOnboarding: { showsOnboardingPreview = true })
                #endif
            }
            .pageFormRows()
        }
        .pageFormStyle()
        .nativeTabBarScrolling()
        .modifier(MusicAccountsPresenter(presentation: accountsPresentation))
        .storageSpaceHost(model: storageModel, pendingDeletion: $pendingStorageDeletion,
                          automaticLimitMB: $automaticCacheLimitMB)
        .sheet(isPresented: $showsDisclaimer) { DisclaimerView() }
        .sheet(isPresented: $showAudioEffects) { AudioEffectsPanel() }
        #if DEBUG
        .sheet(isPresented: $showsOnboardingPreview) {
            OnboardingView(onDeclineDisclaimer: { showsOnboardingPreview = false },
                           onFinish: { showsOnboardingPreview = false })
        }
        #endif
    }

    // MARK: - 资料卡

    private var profileSection: some View {
        Section {
            HStack(spacing: 14) {
                CachedAsyncImage(url: account.profile?.avatarUrl.flatMap(URL.init(string:))) {
                    ZStack {
                        Circle().fill(.quaternary.opacity(0.6))
                        Image(systemName: "person.fill")
                            .font(.system(size: 24))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 56, height: 56)
                .clipShape(Circle())
                VStack(alignment: .leading, spacing: 3) {
                    Text(account.profile?.nickname ?? String(localized: "未登录"))
                        .font(.headline)
                        .lineLimit(1)
                    Text(profileStatusLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                if !account.isLoggedIn {
                    Button("登录\(account.provider.name)") { onRequestLogin() }
                        .font(.subheadline.weight(.semibold))
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var profileStatusLine: String {
        if let profile = account.profile {
            let base = "\(account.provider.name) · 已登录"
            return profile.vipType > 0 ? "\(base) · 会员" : base
        }
        return String(localized: "登录\(account.provider.name)，同步我喜欢的音乐、歌单与收藏")
    }

    // MARK: - 快捷入口（原 hero 的动作，一个不少）

    @ViewBuilder
    private var quickActionsSection: some View {
        if account.provider.supports(.recentPlays) || account.provider.supports(.cloud)
            || account.provider.supports(.playRanking) || account.provider.supports(.downloads)
            || account.isLoggedIn {
            Section {
                if account.provider.supports(.recentPlays) {
                    actionRow("最近播放", systemImage: "clock.fill") { openShortcut(.recents) }
                }
                if account.provider.supports(.cloud) {
                    actionRow("云盘", systemImage: "icloud.fill") { openShortcut(.cloud) }
                }
                if account.provider.supports(.playRanking) {
                    actionRow("播放排行", systemImage: "chart.bar.fill") { openShortcut(.playRanking) }
                }
                if account.provider.supports(.downloads) {
                    actionRow("我的下载", systemImage: "arrow.down.circle.fill") { openDestination(.downloaded) }
                }
                if account.isLoggedIn {
                    Button(role: .destructive) {
                        Task {
                            do { try await account.logout() }
                            catch { ToastCenter.shared.show(error.localizedDescription) }
                        }
                    } label: {
                        Label("退出登录", systemImage: "rectangle.portrait.and.arrow.right")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func actionRow(_ title: LocalizedStringKey, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Label(title, systemImage: systemImage)
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func openShortcut(_ destination: Destination) {
        if account.hasAuthCookie {
            openDestination(destination)
        } else {
            onRequestLogin()
        }
    }

    // MARK: - 播放组

    private var playbackSection: some View {
        Section("播放") {
            Picker(selection: $settings.audioQuality) {
                ForEach(AudioQuality.allCases) { quality in
                    Text(quality.displayName).tag(quality)
                }
            } label: {
                rowLabel("音质", subtitle: "点歌时优先取的音质档位")
            }
            Toggle(isOn: $settings.alwaysHighestAudioQuality) {
                rowLabel("总是最高音质", subtitle: "忽略上面的档位，每首歌都取可用的最高音质")
            }
            Button {
                showAudioEffects = true
            } label: {
                HStack(spacing: 12) {
                    rowLabel("音效", subtitle: "均衡预设、人声消除、响度均衡与切歌过渡")
                    Spacer(minLength: 8)
                    Text(AudioEffectPresets.preset(id: effects.eqPresetID).name)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Toggle(isOn: $settings.enableAudioCache) {
                rowLabel("音频缓存", subtitle: "播过的歌存下来，再听不重新下载")
            }
        }
    }

    private func rowLabel(_ title: LocalizedStringKey, subtitle: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
