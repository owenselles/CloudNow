import Foundation

nonisolated struct BoosteroidCapabilityAdapter: CloudGamingCapabilityProviding {
    let provider = CloudGamingProvider.boosteroid

    var capabilities: CloudGamingProviderCapabilities {
        CloudGamingProviderCapabilities(
            provider: provider, availability: .supported(.available),
            account: .supported(.init(maximumAccounts: 1, persistsSignIn: true)),
            catalog: .supported(.init(filters: [], keepsUnavailableTitlesVisible: true, reasonedPlayability: false,
                                      supportsExplicitRefresh: true, supportsFavorites: false, supportsRecentlyPlayed: false)),
            streamOptions: .supported(.init(qualityControls: [.automatic, .resolution, .bitrate, .codec],
                                            audioControls: [], hdrControls: [], supportsServiceConfirmedRegions: false)),
            input: .unknown, microphone: .unknown, session: .unknown, diagnostics: .unknown
        )
    }
}
