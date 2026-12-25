import SwiftUI

struct BoosteroidServiceView: View {
    @Environment(CloudGamingProviderCoordinator.self) private var providers
    @State private var model: BoosteroidAccountModel
    @Environment(CloudSessionCoordinator.self) private var sessions
    @State private var inputs = CloudInputDeviceMonitor()
    @AppStorage(BoosteroidMode.preferenceKey) private var preferredMode = BoosteroidMode.fullHD
    @AppStorage(BoosteroidBitrate.preferenceKey) private var bitrateMbps = 0
    @AppStorage(BoosteroidCodecPreference.preferenceKey) private var codec = BoosteroidCodecPreference.automatic
    @AppStorage(BoosteroidRumble.enabledKey) private var rumbleEnabled = true
    @AppStorage(BoosteroidRumble.powerKey) private var rumblePower = 100
    @State private var player: BoosteroidPlayer?
    @State private var navigation = UIControllerNavigationCoordinator()
    @State private var tab = BoosteroidTab.library
    @State private var search = ""
    @State private var selectedGame: BoosteroidGame?
    @FocusState private var focusedCard: String?

    init() {
        #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--cloudnow-ui-testing") || ProcessInfo.processInfo.environment["CLOUDNOW_UI_TESTING"] == "1" {
                _model = State(initialValue: BoosteroidUITestFixture.makeModel())
                return
            }
        #endif
        _model = State(initialValue: BoosteroidAccountModel())
    }

    var body: some View {
        ZStack {
            switch model.phase {
            case .restoring:
                ProgressView()
            case .signedOut, .failed, .polling:
                login
            case .library:
                CloudNowTabShell(selection: $tab, controllerNavigation: navigation,
                                 accessibilityIdentifier: "boosteroid-navigation", modeLifecycle: model)
                {
                    Tab(L10n.text("library"), systemImage: "books.vertical.fill", value: BoosteroidTab.library) {
                        library
                    }
                    Tab(L10n.text("settings"), systemImage: "gearshape.fill", value: BoosteroidTab.settings) {
                        settings
                    }
                }
            }
        }
        .onChange(of: sessions.serverSession?.id) { previous, current in
            if previous != nil, current == nil {
                Task { await model.refreshPendingSession() }
            }
        }
        .onChange(of: model.account?.id) { _, _ in selectedGame = nil; search = "" }
        .onChange(of: model.pendingGameID) { _, gameID in
            // Restore the lease once on cold launch. Returning to Library keeps that lease.
            if let gameID, player == nil, sessions.serverSession == nil {
                player = model.makePlayer(gameID: gameID, coordinator: sessions, mode: preferredMode.available(in: BoosteroidMode.deviceModes), recoveryOnly: true)
            }
        }
        .fullScreenCover(item: $player, onDismiss: {
            selectedGame = nil
            Task {
                await model.refreshPendingSession()
                if !model.requiresRecovery, !providers.capabilities(for: .boosteroid).availability.isSupported {
                    providers.select(nil)
                }
            }
        }, content: { session in
            BoosteroidPlayerView(player: session).blocksGlobalControllerNavigation(mode: .streaming).environment(navigation)
        })
        .onAppear { inputs.start(); model.restore() }
        .onDisappear { inputs.stop(); model.cancel() }
    }

    private var settings: some View {
        NavigationStack {
            Form {
                CloudNowCloudServiceSection(activeProvider: .boosteroid, isInteractionDisabled: providers.isProviderInteractionBlocked) { provider in
                    Task {
                        guard let intent = providers.beginProviderSwitch(to: provider) else { return }
                        await model.deactivateForInactiveProvider()
                        providers.commitProviderSwitch(intent)
                    }
                }
                CloudNowStreamQualitySection {
                    let modes = BoosteroidMode.deviceModes
                    CloudNowSettingSelectionRow(
                        L10n.text("resolution"),
                        selection: Binding(get: { preferredMode.available(in: modes) }, set: { preferredMode = $0 }),
                        accessibilityIdentifier: "boosteroid.settings.resolution",
                        options: modes.map { .init(value: $0, title: $0.label) }
                    )
                    let codecs = BoosteroidCodecPreference.allCases.filter { $0 != .hevc || BoosteroidCodecPreference.hardwareHEVC }
                    CloudNowSettingSelectionRow(
                        L10n.text("codec"),
                        selection: Binding(get: { codecs.contains(codec) ? codec : .automatic }, set: { codec = $0 }),
                        accessibilityIdentifier: "boosteroid.settings.codec",
                        options: codecs.map { .init(value: $0, title: $0.label) }
                    )
                    NavigationLink {
                        BoosteroidBitrateSettings(mbps: $bitrateMbps)
                    } label: {
                        LabeledContent(L10n.text("max_bitrate"), value: BoosteroidBitrate(bitrateMbps).label)
                    }
                    .accessibilityIdentifier("boosteroid.settings.bitrate")
                }
                Section(L10n.text("controller")) {
                    Toggle(L10n.text("controller_rumble"), isOn: $rumbleEnabled)
                        .accessibilityIdentifier("boosteroid.settings.rumble")
                    if rumbleEnabled {
                        CloudNowSettingSelectionRow(
                            L10n.text("controller_rumble_intensity"),
                            description: L10n.text("controller_rumble_intensity_description"),
                            selection: $rumblePower,
                            accessibilityIdentifier: "boosteroid.settings.rumble-power",
                            options: [25, 50, 75, 100].map { .init(value: $0, title: "\($0)%") }
                        )
                    }
                }
                BoosteroidCacheSection()
                Section(L10n.text("account")) {
                    Text(model.account?.name ?? "")
                    Button(L10n.text("sign_out"), role: .destructive) {
                        Task {
                            guard let mutation = providers.beginCredentialMutation() else { return }
                            defer { providers.finishCredentialMutation(mutation) }
                            guard await model.signOut() else {
                                providers.presentDataResetFailure(L10n.text("reset_failed"))
                                return
                            }
                            model.beginLogin()
                            search = ""
                            tab = .library
                        }
                    }
                }
            }
        }
    }

    private var login: some View {
        VStack(spacing: 24) {
            CloudNowBrandHeader(subtitle: "Boosteroid", primaryForegroundColor: .primary)
            if case let .polling(code) = model.phase {
                QRCodeView(payload: BoosteroidAPI.validationURL(code: code).absoluteString)
                    .padding(12).background(.white)
                    .frame(width: 290, height: 290)
                    .accessibilityLabel(L10n.text("boosteroid_scan_qr"))
                Text(L10n.text("boosteroid_scan_qr"))
                Text(L10n.text("waiting_for_sign_in"))
                HStack {
                    Button(L10n.text("new_qr_code")) { model.beginLogin() }
                    Button(L10n.text("cancel"), action: leaveLogin)
                }
            } else {
                if model.hasError {
                    Text(L10n.text("sign_in_failed"))
                    if let detail = model.accountDiagnostic {
                        Text(verbatim: detail).font(.callout)
                    }
                    Button(L10n.text("retry")) { model.restore() }
                }
                Button(L10n.text("sign_in_with_nvidia")) { model.beginLogin() }
                    .accessibilityIdentifier("boosteroid-sign-in")
                Button(L10n.text("choose_another_service"), action: leaveLogin)
            }
            if model.requiresRecovery {
                Text(L10n.text("session_cleanup_pending"))
            }
        }
        .onExitCommand(perform: leaveLogin)
    }

    private func leaveLogin() {
        model.leaveLogin(sessions: sessions)
        providers.select(nil)
    }

    private var library: some View {
        NavigationStack {
            Group {
                let matches = model.games.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
                if model.games.isEmpty {
                    VStack(spacing: 24) {
                        libraryHeader
                        if !model.loading, !model.hasError {
                            Text(L10n.text(search.isEmpty ? "library_empty" : "no_games_match_filters"))
                        }
                    }
                } else {
                    CloudCatalogGrid(
                        items: matches.map(BoosteroidLibraryCard.init), focusedId: $focusedCard,
                        hasActiveFilters: !search.isEmpty, onClearFilters: { search = "" },
                        onSelect: { selectedGame = $0.game }, onItemVisible: { _, _ in },
                        header: { libraryHeader },
                        cardLabel: { item in
                            BoosteroidPosterCard(game: item.game, revision: model.libraryRevision)
                                .id(item.game.steamArtworkID)
                                .accessibilityLabel(item.game.name)
                        },
                        menuContent: { item in
                            Button(L10n.text("info")) { selectedGame = item.game }
                        }
                    )
                }
            }
            .navigationDestination(item: $selectedGame) { game in
                gameDetail(game)
            }
        }
        .accessibilityIdentifier("boosteroid-library")
    }

    private var libraryHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 32) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.text("my_library")).font(.title2.bold())
                    if let account = model.account {
                        Text(account.name).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                TextField(L10n.text("search_games"), text: $search)
                    .frame(width: 380)
                    .accessibilityIdentifier("boosteroid.library.search")
                Button(action: model.refreshLibrary) {
                    Label(L10n.text("refresh_library"), systemImage: "arrow.clockwise")
                }
                .disabled(model.loading)
            }
            if let gameID = model.pendingGameID {
                Button(L10n.text("session_cleanup_pending")) {
                    player = model.makePlayer(gameID: gameID, coordinator: sessions, mode: preferredMode.available(in: BoosteroidMode.deviceModes), recoveryOnly: true)
                }
            }
            if model.loading {
                ProgressView(L10n.text("loading_library"))
            }
            if model.hasError {
                Text(L10n.text("failed_to_load_games"))
            }
        }
        .padding(.horizontal, 60)
        .padding(.top, 32)
        .focusSection()
    }

    private func gameDetail(_ game: BoosteroidGame) -> some View {
        let reason = launchRestriction(for: game)
        return VStack(alignment: .leading, spacing: 18) {
            Text(game.name)
                .font(.largeTitle.bold())
                .lineLimit(3)
            if let publisher = game.publisher {
                Text(publisher).font(.title3)
            }
            if game.installToPlay {
                Label(L10n.text("install_to_play"), systemImage: "arrow.down.circle")
            }
            if let reason {
                Text(reason).font(.callout)
            }
            HStack(spacing: 24) {
                Button {
                    player = model.makePlayer(gameID: game.id, coordinator: sessions, mode: preferredMode.available(in: BoosteroidMode.deviceModes))
                } label: {
                    Label(L10n.text("play"), systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(reason == nil ? .green : .gray)
                .disabled(reason != nil)
                .accessibilityIdentifier("boosteroid.detail.play")
                Button(L10n.text("library")) { selectedGame = nil }
                    .accessibilityIdentifier("boosteroid.detail.library")
            }
            .padding(.top, 10)
        }
        .environment(\.colorScheme, .dark)
        .padding(80)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .background {
            Color(white: 0.10)
                .overlay {
                    SharedArtworkImage(urlString: game.heroURL?.absoluteString, maxPixelSize: ArtworkImagePipeline.heroArtPixelSize, networkCachePolicy: .ephemeral)
                }
                .clipped()
                .overlay { GameDetailArtworkScrim() }
                .ignoresSafeArea()
        }
    }

    private func launchRestriction(for game: BoosteroidGame) -> String? {
        if game.inMaintenance {
            return L10n.text("gfn_game_maintenance")
        }
        if game.supportsController == false {
            return L10n.text("controller") + " · " + L10n.text("unavailable")
        }
        if model.requiresRecovery {
            return L10n.text("session_cleanup_pending")
        }
        if sessions.serverSession != nil {
            return L10n.text("session_active")
        }
        if !providers.capabilities(for: .boosteroid).availability.isSupported {
            return L10n.text("cloud_service_unavailable")
        }
        return inputs.supports([.controller]) ? nil : L10n.text("connect_controller_to_play")
    }
}

private nonisolated enum BoosteroidTab: CloudNowTabSelection {
    case library, settings
    static let first = Self.library
    static let last = Self.settings
    var next: Self {
        self == .library ? .settings : .library
    }

    var previous: Self {
        next
    }
}

private struct BoosteroidCacheSection: View {
    @State private var confirming = false
    @State private var clearing = false
    @State private var result: CloudNowDataDialog?

    var body: some View {
        Section(L10n.text("storage_and_data")) {
            Button {
                confirming = true
            } label: {
                Label(L10n.text("clear_cache"), systemImage: "externaldrive.badge.xmark")
                if clearing {
                    ProgressView()
                }
            }
            .accessibilityIdentifier("boosteroid.settings.clear-cache")
            .disabled(clearing)
            .alert(L10n.text("clear_cache_confirmation_title"), isPresented: $confirming) {
                Button(L10n.text("clear_cache"), role: .destructive, action: clearCache)
                Button(L10n.text("cancel"), role: .cancel) {}
            } message: {
                Text(L10n.text("clear_cache_confirmation_message"))
            }
            .alert(result?.title ?? "", isPresented: Binding(get: { result != nil }, set: {
                if !$0 {
                    result = nil
                }
            })) {
                Button(L10n.text("ok")) {}
            } message: {
                Text(result?.message ?? "")
            }
        }
    }

    private func clearCache() {
        guard !clearing else { return }
        clearing = true
        Task {
            defer { clearing = false }
            do {
                try await AppDataManager.shared.clearCaches(for: .boosteroid)
                result = .result(title: L10n.text("cache_cleared"), message: L10n.text("cache_cleared_message"))
            } catch {
                result = .result(title: L10n.text("cache_clear_failed"), message: L10n.format("cache_clear_failed_message", error.localizedDescription))
            }
        }
    }
}

private struct BoosteroidLibraryCard: Identifiable {
    let game: BoosteroidGame
    var id: String {
        "boosteroid.\(game.id)"
    }
}

/// SwiftUI cancels a card's lookup when the card leaves the grid, including
/// when the account changes. Public artwork never becomes launch identity.
private struct BoosteroidPosterCard: View {
    let game: BoosteroidGame
    let revision: UUID
    @State private var cover: URL?

    var body: some View {
        if let appID = game.steamArtworkID {
            label(url: cover, policy: .boosteroidSteam)
                .task(id: revision) {
                    let context = BoosteroidSteamArt.Context(locale: L10n.localeCode, region: Locale.current.region?.identifier)
                    let url = await BoosteroidSteamCovers.shared.cover(for: .init(id: appID, context: context))
                    guard !Task.isCancelled else { return }
                    cover = url
                }
        } else {
            label(url: game.installToPlay ? nil : game.posterURL, policy: .ephemeral)
        }
    }

    private func label(url: URL?, policy: ArtworkNetworkCachePolicy) -> some View {
        CloudCatalogCardLabel(
            title: game.name,
            artworkURL: url?.absoluteString,
            badge: game.installToPlay ? .init(title: L10n.text("install_to_play"), systemImage: "arrow.down.circle", foregroundColor: .white, backgroundColor: .black) : nil,
            networkCachePolicy: policy
        )
    }
}
