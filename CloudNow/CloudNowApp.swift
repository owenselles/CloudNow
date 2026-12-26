//
//  CloudNowApp.swift
//  CloudNow
//
//  Created by Owen Selles on 11/04/2026.
//

import BackgroundTasks
import SwiftUI

@main
struct CloudNowApp: App {
    @State private var authManager: AuthManager
    @State private var providerCoordinator: CloudGamingProviderCoordinator
    @State private var xboxAuthManager: XboxAuthManager
    @State private var cloudSessionCoordinator = CloudSessionCoordinator()
    @State private var hasRestoredApplicationState = false
    private let xboxEnvironment: XboxCloudEnvironment
    #if DEBUG
        private let usesUITestFixtures: Bool
        private let uiTestColorScheme: ColorScheme?
    #endif

    init() {
        #if DEBUG
            let arguments = ProcessInfo.processInfo.arguments
            let usesUITestFixtures =
                arguments.contains("--cloudnow-ui-testing")
                    || ProcessInfo.processInfo.environment["CLOUDNOW_UI_TESTING"] == "1"
            self.usesUITestFixtures = usesUITestFixtures
            uiTestColorScheme = Self.requestedUITestColorScheme(arguments: arguments)
            let authManager = usesUITestFixtures
                ? AuthManager(
                    backgroundScheduler: .disabled,
                    schedulesAutomaticRefresh: false,
                    initialSession: Self.uiTestAuthSession
                )
                : AuthManager()
            let showsServiceChooserFixture = ProcessInfo.processInfo.arguments.contains(
                "--cloudnow-ui-service-chooser"
            )
            let usesConfiguredXboxFixture = usesUITestFixtures
                && ProcessInfo.processInfo.arguments.contains(
                    "--cloudnow-ui-xbox-configured"
                )
            let usesXboxDeviceCodeFixture = usesUITestFixtures
                && showsServiceChooserFixture
                && !usesConfiguredXboxFixture
            let xboxEnvironment: XboxCloudEnvironment = if usesConfiguredXboxFixture {
                XboxUITestFixture.environment
            } else if usesXboxDeviceCodeFixture {
                XboxUITestFixture.deviceCodeEnvironment
            } else if usesUITestFixtures {
                .unconfigured
            } else {
                Self.productionXboxEnvironment
            }
            let providerCoordinator = CloudGamingProviderCoordinator(
                capabilityProviders: [
                    GFNCapabilityAdapter(),
                    BoosteroidCapabilityAdapter(),
                    XboxCapabilityAdapter(environment: xboxEnvironment),
                ],
                initialSelection: usesUITestFixtures && !showsServiceChooserFixture
                    ? .geForceNow
                    : nil,
                startsReady: usesUITestFixtures
            )
            let xboxAuthManager = XboxAuthManager(
                environment: xboxEnvironment,
                oauthClient: usesXboxDeviceCodeFixture
                    ? XboxUITestFixture.makeDeviceCodeOAuthClient()
                    : nil,
                persistence: AppPersistenceStore.shared,
                initialSession: usesConfiguredXboxFixture
                    ? XboxUITestFixture.session
                    : nil,
                initialAuthorizedAccount: usesConfiguredXboxFixture
                    ? XboxUITestFixture.account
                    : nil,
                startsReady: usesUITestFixtures
            )
        #else
            let authManager = AuthManager()
            let xboxEnvironment = Self.productionXboxEnvironment
            let providerCoordinator = CloudGamingProviderCoordinator(
                capabilityProviders: [
                    GFNCapabilityAdapter(),
                    BoosteroidCapabilityAdapter(),
                    XboxCapabilityAdapter(environment: xboxEnvironment),
                ]
            )
            let xboxAuthManager = XboxAuthManager(
                environment: xboxEnvironment,
                persistence: AppPersistenceStore.shared
            )
        #endif
        _authManager = State(initialValue: authManager)
        _providerCoordinator = State(initialValue: providerCoordinator)
        _xboxAuthManager = State(initialValue: xboxAuthManager)
        self.xboxEnvironment = xboxEnvironment

        URLCache.shared = URLCache(
            memoryCapacity: 50 * 1024 * 1024,
            diskCapacity: 200 * 1024 * 1024
        )
        #if DEBUG
            guard !usesUITestFixtures else { return }
        #endif

        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: "com.owenselles.CloudNow.tokenRefresh",
            using: nil
        ) { [authManager, providerCoordinator] task in
            Task { @MainActor in
                let handler = GeForceNowBackgroundRefreshHandler(
                    providerCoordinator: providerCoordinator,
                    authManager: authManager
                )
                _ = await handler.perform()
                task.setTaskCompleted(success: true)
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            Group {
                #if DEBUG
                    if usesUITestFixtures {
                        UITestRootView(
                            xboxServiceConfiguration: xboxEnvironment.service
                        )
                        .environment(authManager)
                        .environment(providerCoordinator)
                        .environment(xboxAuthManager)
                        .environment(\.locale, L10n.localizationLocale)
                        .environment(\.colorScheme, uiTestColorScheme ?? .dark)
                    } else {
                        productionRoot
                    }
                #else
                    productionRoot
                #endif
            }
            .environment(cloudSessionCoordinator)
            .environment(
                \.layoutDirection,
                L10n.isRightToLeft ? .rightToLeft : .leftToRight
            )
            .modifier(CloudAppLifecycleModifier())
            .alert(
                L10n.text("reset_failed"),
                isPresented: dataResetFailureBinding
            ) {
                Button(L10n.text("ok")) {
                    providerCoordinator.dismissDataResetFailure()
                }
            } message: {
                Text(providerCoordinator.dataResetFailureMessage ?? "")
            }
        }
    }

    private var dataResetFailureBinding: Binding<Bool> {
        Binding(
            get: { providerCoordinator.dataResetFailureMessage != nil },
            set: { isPresented in
                if !isPresented {
                    providerCoordinator.dismissDataResetFailure()
                }
            }
        )
    }

    private var productionRoot: some View {
        Group {
            if isRestoringApplicationState {
                AuthRestorationView()
            } else if let selectedProvider = providerCoordinator.selectedProvider {
                switch selectedProvider {
                case .boosteroid:
                    BoosteroidServiceView()
                case .geForceNow:
                    if authManager.isAuthenticated {
                        MainTabView()
                    } else {
                        LoginView()
                    }
                case .xboxCloudGaming:
                    if !xboxAuthManager.canRequestMicrosoftDeviceCode {
                        XboxCloudConfigurationRequiredView()
                    } else if xboxAuthManager.isXboxCloudAuthorized,
                              let account = xboxAuthManager.authorizedAccount,
                              let configuration = xboxEnvironment.service
                    {
                        XboxMainTabView(
                            configuration: configuration,
                            account: account,
                            fallbackProvider: authManager.isAuthenticated
                                ? .geForceNow
                                : nil
                        )
                    } else {
                        XboxLoginView(
                            fallbackProvider: authManager.isAuthenticated
                                ? .geForceNow
                                : nil
                        )
                    }
                }
            } else {
                CloudServiceSelectionView()
            }
        }
        .environment(authManager)
        .environment(providerCoordinator)
        .environment(xboxAuthManager)
        .task {
            await restoreInitialProviderState()
        }
        .task(
            id: ProviderActivationIdentity(
                provider: providerCoordinator.selectedProvider,
                isReady: hasRestoredApplicationState
            )
        ) {
            guard hasRestoredApplicationState else { return }
            await activateSelectedProvider()
        }
        .onChange(of: authManager.isAuthenticated) { _, authenticated in
            if !authenticated {
                MemoryLifecycleCoordinator.shared.releaseCachedArtwork()
            }
        }
        .onChange(of: xboxAuthManager.isXboxCloudAuthorized) { _, authorized in
            if !authorized {
                MemoryLifecycleCoordinator.shared.releaseCachedArtwork()
            }
        }
    }

    private var isRestoringApplicationState: Bool {
        guard providerCoordinator.startupPhase == .ready,
              hasRestoredApplicationState
        else {
            return true
        }
        switch providerCoordinator.selectedProvider {
        case .geForceNow:
            return authManager.startupPhase != .ready
        case .xboxCloudGaming:
            return xboxAuthManager.startupPhase != .ready
        case .boosteroid, nil:
            return false
        }
    }

    private func restoreInitialProviderState() async {
        await providerCoordinator.initialize()
        guard !Task.isCancelled else { return }
        if await AppPersistenceStore.shared.shouldRestoreBoosteroidRecovery() {
            // Respect an explicit choice to use the service chooser or another provider.
            providerCoordinator.select(.boosteroid)
        }

        switch providerCoordinator.selectedProvider {
        case .geForceNow:
            await authManager.restorePersistedSession()
        case .xboxCloudGaming:
            await xboxAuthManager.restorePersistedSession()
        case nil where providerCoordinator.requiresLegacyGeForceNowMigration:
            await authManager.restorePersistedSession()
            guard !Task.isCancelled else { return }
            if authManager.isAuthenticated {
                providerCoordinator.adoptLegacyGeForceNowSessionIfNeeded()
            }
        case .boosteroid, nil:
            break
        }

        guard !Task.isCancelled else { return }
        hasRestoredApplicationState = true
    }

    private func activateSelectedProvider() async {
        switch providerCoordinator.selectedProvider {
        case .geForceNow:
            await xboxAuthManager.deactivateForInactiveProvider()
            await authManager.restorePersistedSession()
            guard !Task.isCancelled,
                  providerCoordinator.selectedProvider == .geForceNow
            else {
                return
            }
            await authManager.activateForCurrentProvider()
        case .xboxCloudGaming:
            authManager.deactivateForInactiveProvider()
            await xboxAuthManager.restorePersistedSession()
            guard !Task.isCancelled,
                  providerCoordinator.selectedProvider == .xboxCloudGaming
            else {
                return
            }
            await xboxAuthManager.activateXboxCloudAccess()
        case .boosteroid, nil:
            authManager.deactivateForInactiveProvider()
            await xboxAuthManager.deactivateForInactiveProvider()
        }
    }

    #if DEBUG
        private static func requestedUITestColorScheme(
            arguments: [String]
        ) -> ColorScheme? {
            guard let flagIndex = arguments.firstIndex(
                of: "--cloudnow-ui-color-scheme"
            ),
                arguments.indices.contains(flagIndex + 1)
            else {
                return nil
            }
            return switch arguments[flagIndex + 1] {
            case "light": .light
            case "dark": .dark
            default: nil
            }
        }

        private static let uiTestAuthSession = AuthSession(
            provider: LoginProvider(
                idpId: NVIDIAAuth.defaultIdpId,
                code: "NVIDIA",
                displayName: "NVIDIA",
                streamingServiceUrl: NVIDIAAuth.defaultStreamingUrl,
                priority: 0
            ),
            tokens: AuthTokens(
                accessToken: "fixture-access-token",
                refreshToken: nil,
                idToken: "fixture-id-token",
                expiresAt: .distantFuture,
                clientToken: nil,
                clientTokenExpiresAt: nil
            ),
            user: AuthUser(
                userId: "fixture-user",
                displayName: "Fixture User",
                email: nil,
                avatarUrl: nil,
                membershipTier: "FREE"
            )
        )
    #endif

    private static let productionXboxEnvironment: XboxCloudEnvironment = {
        do {
            return try XboxProductionRuntimeContext.microsoftProduction()
                .environment
        } catch {
            return .invalidCompatibilityProfile
        }
    }()
}

private struct ProviderActivationIdentity: Hashable {
    let provider: CloudGamingProvider?
    let isReady: Bool
}

private struct AuthRestorationView: View {
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ProgressView()
                .tint(.secondary)
        }
        .environment(\.colorScheme, .dark)
    }
}

#if DEBUG
    private struct UITestRootView: View {
        @Environment(AuthManager.self) private var authManager
        @Environment(CloudGamingProviderCoordinator.self) private var providerCoordinator
        @Environment(XboxAuthManager.self) private var xboxAuthManager
        @State private var viewModel: GamesViewModel
        private let showsServiceChooser: Bool
        private let showsLoginProviderPicker: Bool
        private let showsXboxQualityHUD: Bool
        private let showsGamePreferences: Bool
        private let gamePreferencesPersistence: AppPersistenceStore?
        @State private var gamePreferencesLoaded = false
        private let xboxServiceConfiguration: XboxCloudServiceConfiguration?
        private let xboxStreamFixtureState: CloudStreamPresentationState?
        private let settingsServerLocationFixture: CloudNowServerLocationFixture

        init(
            xboxServiceConfiguration: XboxCloudServiceConfiguration?
        ) {
            let arguments = ProcessInfo.processInfo.arguments
            self.xboxServiceConfiguration = xboxServiceConfiguration
            showsServiceChooser = arguments.contains("--cloudnow-ui-service-chooser")
            showsGamePreferences = arguments.contains("--cloudnow-ui-game-preferences")
            if arguments.contains("--cloudnow-ui-game-preferences-persistence"),
               let defaults = UserDefaults(suiteName: "CloudNow.GamePreferencesUITests")
            {
                if arguments.contains("--cloudnow-ui-game-preferences-reset") {
                    defaults.removePersistentDomain(forName: "CloudNow.GamePreferencesUITests")
                }
                gamePreferencesPersistence = AppPersistenceStore(
                    preferences: UserDefaultsPreferencesStore(defaults: defaults), cacheDirectory: nil
                )
            } else {
                gamePreferencesPersistence = nil
            }
            showsLoginProviderPicker = arguments.contains(
                "--cloudnow-ui-login-provider-picker"
            )
            showsXboxQualityHUD = arguments.contains(
                "--cloudnow-ui-xbox-quality-hud"
            )
            xboxStreamFixtureState = Self.xboxStreamFixtureState(
                arguments: arguments
            )
            settingsServerLocationFixture = arguments.contains("--cloudnow-ui-network-test-unmatched-region")
                ? Self.unmatchedNetworkTestRegionFixture
                : Self.serverLocationFixture
            let syncClientMode: UITestLibrarySyncClient.Mode =
                arguments.contains("--cloudnow-ui-library-refresh-empty")
                    ? .empty
                    : .partialFailure
            let refreshState = if arguments.contains("--cloudnow-ui-library-refresh-long-list") {
                Self.longRefreshState
            } else if arguments.contains("--cloudnow-ui-library-refresh-partial") {
                Self.partialRefreshState
            } else if arguments.contains("--cloudnow-ui-library-refresh-running") {
                Self.runningRefreshState
            } else if arguments.contains("--cloudnow-ui-library-refresh-empty") {
                Self.emptyRefreshState
            } else {
                FullLibraryRefreshState()
            }
            let viewModel = GamesViewModel(
                mainGames: Self.fixtureGames + [Self.unownedStoreGame],
                libraryGames: Self.fixtureGames,
                favoriteIds: ["fixture-racer"],
                persistenceEnabled: gamePreferencesPersistence != nil,
                persistence: gamePreferencesPersistence ?? AppPersistenceStore.shared,
                librarySyncClient: UITestLibrarySyncClient(mode: syncClientMode),
                libraryRefreshScheduler: LibraryRefreshScheduler(
                    now: { 0 },
                    sleep: { _ in }
                ),
                storeConnectionClient: UITestStoreConnectionClient(),
                providerLibrarySyncEnabled: true,
                initialLibraryRefreshState: refreshState,
                libraryRefreshImporterOverride: {
                    LibraryImportResult(
                        finalGameCount: 81,
                        addedGameIDs: ["fixture-retry-new"],
                        removedGameIDs: []
                    )
                }
            )
            if arguments.contains("--cloudnow-ui-gfn-free-membership") {
                viewModel.subscription = Self.freeMembershipSubscription
            }
            _viewModel = State(initialValue: viewModel)
        }

        var body: some View {
            Group {
                if gamePreferencesPersistence != nil, !gamePreferencesLoaded {
                    ProgressView()
                } else if showsGamePreferences {
                    GamePreferencesUITestFixtureView().environment(viewModel)
                } else if showsLoginProviderPicker {
                    LoginProviderPickerFixtureView()
                } else if showsXboxQualityHUD {
                    CloudStreamQualityHUDFixtureView()
                } else if let xboxStreamFixtureState {
                    CloudStreamPresentationFixtureView(
                        state: xboxStreamFixtureState
                    )
                } else if showsServiceChooser {
                    switch providerCoordinator.selectedProvider {
                    case .boosteroid:
                        BoosteroidServiceView()
                    case .geForceNow:
                        MainTabView(viewModel: viewModel, loadsRemoteData: false)
                    case .xboxCloudGaming:
                        if !xboxAuthManager.canRequestMicrosoftDeviceCode {
                            XboxCloudConfigurationRequiredView()
                        } else if xboxAuthManager.isXboxCloudAuthorized,
                                  let account = xboxAuthManager.authorizedAccount,
                                  let configuration = xboxServiceConfiguration
                        {
                            XboxMainTabView(
                                configuration: configuration,
                                account: account,
                                fallbackProvider: .geForceNow
                            )
                        } else {
                            XboxLoginView(fallbackProvider: .geForceNow)
                        }
                    case nil:
                        CloudServiceSelectionView()
                    }
                } else {
                    MainTabView(viewModel: viewModel, loadsRemoteData: false)
                }
            }
            .environment(
                \.cloudNowServerLocationFixture,
                settingsServerLocationFixture
            )
            .task {
                guard let persistence = gamePreferencesPersistence else { return }
                let snapshot = await persistence.loadGamesSnapshot(accountScope: nil)
                viewModel.streamSettings = snapshot.streamSettings ?? StreamSettings()
                gamePreferencesLoaded = true
            }
            .task(id: providerCoordinator.selectedProvider) {
                switch providerCoordinator.selectedProvider {
                case .geForceNow:
                    await xboxAuthManager.deactivateForInactiveProvider()
                    await authManager.activateForCurrentProvider()
                case .xboxCloudGaming:
                    authManager.deactivateForInactiveProvider()
                    await xboxAuthManager.activateXboxCloudAccess()
                case .boosteroid, nil:
                    authManager.deactivateForInactiveProvider()
                    await xboxAuthManager.deactivateForInactiveProvider()
                }
            }
        }

        private static func xboxStreamFixtureState(
            arguments: [String]
        ) -> CloudStreamPresentationState? {
            guard let flagIndex = arguments.firstIndex(
                of: "--cloudnow-ui-xbox-stream-state"
            ),
                arguments.indices.contains(flagIndex + 1)
            else {
                return nil
            }
            return switch arguments[flagIndex + 1] {
            case "idle": .idle
            case "allocating": .allocating
            case "queued": .queued(position: 4, estimatedWait: 90)
            case "provisioning": .provisioning(
                    progress: 0.42,
                    estimatedWait: 45
                )
            case "connecting": .connecting
            case "streaming": .streaming
            case "reconnecting": .reconnecting(
                    attempt: 2,
                    maximumAttempts: 3,
                    nextDelay: 2
                )
            case "resumable": .resumable(
                    expiresAt: Date().addingTimeInterval(600)
                )
            case "failure": .failure(
                    CloudStreamPresentationFailure(
                        localizationKey: "stream_failed",
                        isRetryable: true
                    )
                )
            case "stopping": .stopping
            default: nil
            }
        }

        private static let fixtureGames = [
            GameInfo(
                id: "fixture-racer",
                title: "Fixture Racer",
                longDescription: "Deterministic local fixture used by simulator UI automation.",
                genres: ["RACING"],
                developer: "CloudNow",
                publisher: "CloudNow",
                contentRating: "Everyone",
                boxArtUrl: nil,
                heroBannerUrl: nil,
                heroImageUrl: nil,
                supportedFeatures: [.hdr, .reflex],
                screenshots: [],
                isInLibrary: true,
                variants: [
                    GameVariant(
                        id: "fixture-racer-steam",
                        appStore: "STEAM",
                        appId: "fixture-app",
                        isOwned: true
                    ),
                    GameVariant(
                        id: "fixture-racer-ubisoft",
                        appStore: "UPLAY",
                        appId: "fixture-app-ubisoft",
                        isOwned: true,
                        subscriptions: [.xboxGamePass, .ubisoftPremium, .ubisoftClassic]
                    ),
                ]
            ),
            GameInfo(
                id: "fixture-strategy",
                title: "Fixture Strategy",
                longDescription: "Second local fixture for stable navigation coverage.",
                genres: ["STRATEGY"],
                developer: "CloudNow",
                publisher: "CloudNow",
                contentRating: "Everyone",
                boxArtUrl: nil,
                heroBannerUrl: nil,
                heroImageUrl: nil,
                supportedFeatures: [.rtx],
                screenshots: [],
                isInLibrary: true,
                variants: [
                    GameVariant(
                        id: "fixture-strategy-epic",
                        appStore: "EPIC_GAMES_STORE",
                        appId: "fixture-app-2",
                        isOwned: true
                    ),
                    GameVariant(
                        id: "fixture-strategy-xbox",
                        appStore: "XBOX",
                        appId: "fixture-app-2-xbox",
                        isOwned: true
                    ),
                ]
            ),
        ]

        private static let unownedStoreGame = GameInfo(
            id: "fixture-unowned",
            title: "Fixture Unowned",
            longDescription: "Unowned catalog game for store footer coverage.",
            genres: ["ACTION"],
            developer: "CloudNow",
            publisher: "CloudNow",
            contentRating: "Everyone",
            boxArtUrl: nil,
            heroBannerUrl: nil,
            heroImageUrl: nil,
            supportedFeatures: [],
            screenshots: [],
            isInLibrary: false,
            variants: [
                GameVariant(
                    id: "fixture-unowned-steam",
                    appStore: "STEAM",
                    storeUrl: "https://store.example.invalid/game"
                ),
                GameVariant(id: "fixture-unowned-xbox", appStore: "XBOX"),
                GameVariant(id: "fixture-unowned-ubisoft", appStore: "UPLAY"),
                GameVariant(id: "fixture-unowned-epic", appStore: "EPIC_GAMES_STORE"),
            ]
        )

        private static let freeMembershipSubscription = SubscriptionInfo(
            membershipTier: "FREE",
            isUnlimited: false,
            remainingMinutes: nil,
            totalMinutes: nil,
            entitledResolutions: [
                EntitledResolution(
                    widthInPixels: 1280,
                    heightInPixels: 720,
                    framesPerSecond: 60
                ),
                EntitledResolution(
                    widthInPixels: 1920,
                    heightInPixels: 1080,
                    framesPerSecond: 60
                ),
            ]
        )

        private static let serverLocationFixture = CloudNowServerLocationFixture(
            serverInfo: GFNServerInfo(
                regions: [
                    GFNRegion(
                        name: "Germany",
                        address: "https://fixture-de.example.com/"
                    ),
                    GFNRegion(
                        name: "US East",
                        address: "https://fixture-us.example.com/"
                    ),
                ],
                localRegionName: "Germany",
                vpcId: "fixture-vpc"
            ),
            zones: [
                GFNZone(
                    id: "NP-FIXTURE-DE-FRK-1",
                    region: "EU",
                    countryCode: "DE",
                    city: "Frankfurt",
                    queuePosition: 2,
                    etaMs: nil,
                    zoneUrl: "https://np-fixture-de-frk-1.example.com/",
                    pingMs: 18,
                    isMeasuring: false
                ),
                GFNZone(
                    id: "NP-FIXTURE-DE-FRK-2",
                    region: "EU",
                    countryCode: "DE",
                    city: "Frankfurt",
                    queuePosition: 8,
                    etaMs: nil,
                    zoneUrl: "https://np-fixture-de-frk-2.example.com/",
                    pingMs: 24,
                    isMeasuring: false
                ),
                GFNZone(
                    id: "NP-FIXTURE-DE-MUC-1",
                    region: "EU",
                    countryCode: "DE",
                    city: "Munich",
                    queuePosition: 4,
                    etaMs: nil,
                    zoneUrl: "https://np-fixture-de-muc-1.example.com/",
                    pingMs: 21,
                    isMeasuring: false
                ),
                GFNZone(
                    id: "NP-FIXTURE-US-NYC-1",
                    region: "US",
                    countryCode: "US",
                    city: "New York",
                    queuePosition: 3,
                    etaMs: nil,
                    zoneUrl: "https://np-fixture-us-nyc-1.example.com/",
                    pingMs: 92,
                    isMeasuring: false
                ),
            ]
        )

        private static let unmatchedNetworkTestRegionFixture = CloudNowServerLocationFixture(
            serverInfo: GFNServerInfo(
                regions: serverLocationFixture.serverInfo.regions,
                localRegionName: "South Central US",
                vpcId: serverLocationFixture.serverInfo.vpcId
            ),
            zones: serverLocationFixture.zones
        )

        private static let partialRefreshState = FullLibraryRefreshState(
            stage: .partialFailure,
            providers: [
                ProviderSyncProgress(
                    providerCode: "STEAM",
                    displayName: "Steam",
                    accountName: "Fixture Steam",
                    phase: .succeeded(gameCount: 42)
                ),
                ProviderSyncProgress(
                    providerCode: "XBOX",
                    displayName: "Xbox",
                    accountName: "Fixture Xbox",
                    phase: .failed(message: "Fixture provider failure")
                ),
                ProviderSyncProgress(
                    providerCode: "EPIC",
                    displayName: "Epic Games",
                    accountName: "Fixture Epic",
                    phase: .skipped
                ),
            ],
            finalPhase: .succeeded(gameCount: 80),
            summary: LibraryRefreshSummary(
                successfulProviderCount: 1,
                failedProviderCount: 1,
                skippedProviderCount: 1,
                finalGameCount: 80,
                addedGameIDs: ["fixture-new"],
                removedGameIDs: ["fixture-old"]
            )
        )

        private static let runningRefreshState = FullLibraryRefreshState(
            stage: .syncing,
            providers: [
                ProviderSyncProgress(
                    providerCode: "STEAM",
                    displayName: "Steam",
                    accountName: "Fixture Steam",
                    phase: .syncing
                ),
                ProviderSyncProgress(
                    providerCode: "XBOX",
                    displayName: "Xbox",
                    accountName: "Fixture Xbox",
                    phase: .succeeded(gameCount: 20)
                ),
            ],
            finalPhase: .queued
        )

        private static let longRefreshState = FullLibraryRefreshState(
            stage: .syncing,
            providers: [
                ProviderSyncProgress(
                    providerCode: "STEAM",
                    displayName: "Steam",
                    accountName: "Fixture Steam",
                    phase: .syncing
                ),
                ProviderSyncProgress(
                    providerCode: "XBOX",
                    displayName: "Xbox",
                    accountName: "Fixture Xbox",
                    phase: .succeeded(gameCount: 60)
                ),
                ProviderSyncProgress(
                    providerCode: "UBISOFT",
                    displayName: "Ubisoft Connect",
                    accountName: "Fixture Ubisoft",
                    phase: .succeeded(gameCount: 55)
                ),
                ProviderSyncProgress(
                    providerCode: "BATTLENET",
                    displayName: "Battle.net",
                    accountName: "Fixture Battle.net",
                    phase: .succeeded(gameCount: 21)
                ),
                ProviderSyncProgress(
                    providerCode: "GAIJIN",
                    displayName: "Gaijin.net",
                    accountName: "Fixture Gaijin",
                    phase: .succeeded(gameCount: 8)
                ),
                ProviderSyncProgress(
                    providerCode: "EPIC",
                    displayName: "Epic Games Store",
                    accountName: "Fixture Epic",
                    phase: .skipped
                ),
                ProviderSyncProgress(
                    providerCode: "EA",
                    displayName: "EA app",
                    accountName: "Fixture EA",
                    phase: .skipped
                ),
                ProviderSyncProgress(
                    providerCode: "GOG",
                    displayName: "GOG.com",
                    accountName: "Fixture GOG",
                    phase: .skipped
                ),
                ProviderSyncProgress(
                    providerCode: "AMAZON",
                    displayName: "Amazon Games",
                    accountName: "Fixture Amazon",
                    phase: .skipped
                ),
                ProviderSyncProgress(
                    providerCode: "ROCKSTAR",
                    displayName: "Rockstar Games",
                    accountName: "Fixture Rockstar",
                    phase: .skipped
                ),
                ProviderSyncProgress(
                    providerCode: "RIOT",
                    displayName: "Riot Games",
                    accountName: "Fixture Riot",
                    phase: .skipped
                ),
                ProviderSyncProgress(
                    providerCode: "HOYOVERSE",
                    displayName: "HoYoverse",
                    accountName: "Fixture HoYoverse",
                    phase: .skipped
                ),
            ],
            finalPhase: .queued
        )

        private static let emptyRefreshState = FullLibraryRefreshState(
            stage: .completed,
            providers: [],
            finalPhase: .succeeded(gameCount: 2),
            summary: LibraryRefreshSummary(
                successfulProviderCount: 0,
                failedProviderCount: 0,
                skippedProviderCount: 0,
                finalGameCount: 2,
                addedGameIDs: [],
                removedGameIDs: []
            )
        )
    }

    private struct LoginProviderPickerFixtureView: View {
        var body: some View {
            LoginProviderPrompt(
                onChooseAnotherService: {},
                providerContent: {
                    LoginProviderPicker(
                        providers: Self.providers,
                        onSelect: { _ in }
                    )
                }
            )
        }

        private static let providers: [LoginProvider] = [
            .nvidiaDirect,
            LoginProvider(
                idpId: "fixture-digevo",
                code: "DIG",
                displayName: "Digevo",
                streamingServiceUrl: "https://fixture.invalid/",
                priority: 1
            ),
            LoginProvider(
                idpId: "fixture-jio",
                code: "JIO",
                displayName: "JioGamesCloud",
                streamingServiceUrl: "https://fixture.invalid/",
                priority: 2
            ),
            LoginProvider(
                idpId: "fixture-bro-game",
                code: "BPC",
                displayName: "bro.game",
                streamingServiceUrl: "https://fixture.invalid/",
                priority: 3
            ),
            LoginProvider(
                idpId: "fixture-cloudgg",
                code: "CGG",
                displayName: "CloudGG",
                streamingServiceUrl: "https://fixture.invalid/",
                priority: 4
            ),
            LoginProvider(
                idpId: "fixture-softbank",
                code: "SBG",
                displayName: "SoftBank",
                streamingServiceUrl: "https://fixture.invalid/",
                priority: 5
            ),
            LoginProvider(
                idpId: "fixture-taiwan-mobile",
                code: "TWM",
                displayName: "Taiwan Mobile",
                streamingServiceUrl: "https://fixture.invalid/",
                priority: 6
            ),
            LoginProvider(
                idpId: "fixture-long-name",
                code: "LONG",
                displayName: "Long Regional Partner Network International",
                streamingServiceUrl: "https://fixture.invalid/",
                priority: 7
            ),
        ]
    }

    private actor UITestStoreConnectionClient: StoreConnectionClient {
        private var disconnectedCodes: Set<String> = []

        func discoverStores(token _: String, userId _: String) async throws -> [StoreConnection] {
            [
                store(code: "STEAM", name: "Steam", connected: true, sync: true, automaticSignIn: false, order: 0),
                store(code: "UBISOFT", name: "Ubisoft", connected: false, sync: true, automaticSignIn: true, order: 1),
                store(code: "EPIC", name: "Epic Games", connected: true, sync: false, automaticSignIn: true, order: 2),
                store(code: "XBOX", name: "Xbox", connected: true, sync: true, automaticSignIn: true, order: 3, reconnect: true),
                store(code: "EA", name: "EA app", connected: false, sync: false, automaticSignIn: false, order: 4, linking: false),
            ]
        }

        func requestAuthorization(providerCode _: String, token _: String) async throws -> StoreDeviceAuthorization {
            StoreDeviceAuthorization(
                deviceCode: "fixture-store-device-code",
                userCode: "STORE123",
                verificationURL: URL(string: "https://example.invalid/activate")!,
                verificationURLComplete: URL(string: "https://example.invalid/activate?user_code=STORE123")!,
                expiresIn: 600,
                interval: 5
            )
        }

        func pollAuthorization(deviceCode _: String) async throws -> StoreAuthorizationStatus {
            .pending
        }

        func disconnect(providerCode: String, token _: String) async throws {
            disconnectedCodes.insert(providerCode)
        }

        private func store(
            code: String,
            name: String,
            connected: Bool,
            sync: Bool,
            automaticSignIn: Bool,
            order: Int,
            reconnect: Bool = false,
            linking: Bool = true
        ) -> StoreConnection {
            let isConnected = connected && !disconnectedCodes.contains(code)
            return StoreConnection(
                code: code,
                displayName: name,
                accountDisplayName: isConnected ? "Fixture \(name)" : nil,
                iconURL: nil,
                isConnected: isConnected,
                requiresReconnect: isConnected && reconnect,
                supportsLinking: linking,
                supportsSync: sync,
                supportsAutomaticSignIn: automaticSignIn,
                isExpired: false,
                sortOrder: order,
                snapshot: isConnected && sync ? ProviderSyncSnapshot(
                    providerCode: code,
                    totalSyncedGames: code == "STEAM" ? 42 : nil,
                    state: reconnect ? .denied : .success,
                    syncDate: Date(timeIntervalSince1970: 1000)
                ) : nil
            )
        }
    }

    private actor UITestLibrarySyncClient: LibrarySyncClient {
        enum Mode: Sendable {
            case partialFailure
            case empty
        }

        private let baseline = Date(timeIntervalSince1970: 1000)
        private let mode: Mode
        private var requestCounts: [String: Int] = [:]

        init(mode: Mode) {
            self.mode = mode
        }

        func discover(token _: String, userId _: String) async throws -> [ConnectedGameLibrary] {
            guard mode == .partialFailure else { return [] }
            return [
                provider(
                    code: "STEAM",
                    displayName: "Steam",
                    supportsSync: true,
                    sortOrder: 0,
                    state: .success,
                    count: 42
                ),
                provider(
                    code: "XBOX",
                    displayName: "Xbox",
                    supportsSync: true,
                    sortOrder: 1,
                    state: .failed,
                    count: nil
                ),
                provider(
                    code: "EPIC",
                    displayName: "Epic Games",
                    supportsSync: false,
                    sortOrder: 2,
                    state: .unknown(nil),
                    count: nil
                ),
            ]
        }

        func requestSync(providerCode: String, token _: String) async throws {
            requestCounts[providerCode, default: 0] += 1
        }

        func fetchSnapshots(token _: String, userId _: String) async throws -> [ProviderSyncSnapshot] {
            guard mode == .partialFailure else { return [] }
            return [
                ProviderSyncSnapshot(
                    providerCode: "STEAM",
                    totalSyncedGames: 42,
                    state: .success,
                    syncDate: baseline.addingTimeInterval(1)
                ),
                ProviderSyncSnapshot(
                    providerCode: "XBOX",
                    totalSyncedGames: requestCounts["XBOX", default: 0] > 0
                        ? 55
                        : nil,
                    state: requestCounts["XBOX", default: 0] > 0
                        ? .success
                        : .failed,
                    syncDate: baseline.addingTimeInterval(
                        requestCounts["XBOX", default: 0] > 0 ? 2 : 1
                    )
                ),
            ]
        }

        private func provider(
            code: String,
            displayName: String,
            supportsSync: Bool,
            sortOrder: Int,
            state: ProviderAccountSyncState,
            count: Int?
        ) -> ConnectedGameLibrary {
            ConnectedGameLibrary(
                code: code,
                displayName: displayName,
                accountDisplayName: "Fixture \(displayName)",
                iconURL: nil,
                supportsSync: supportsSync,
                sortOrder: sortOrder,
                snapshot: ProviderSyncSnapshot(
                    providerCode: code,
                    totalSyncedGames: count,
                    state: state,
                    syncDate: baseline
                )
            )
        }
    }
#endif
