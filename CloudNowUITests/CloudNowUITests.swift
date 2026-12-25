import Security
import XCTest

final class CloudNowUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testLaunchShowsMainNavigationWithoutAuthentication() {
        let app = makeApp()
        app.launch()

        XCTAssertTrue(element("main-navigation", in: app).waitForExistence(timeout: 8))
        XCTAssertTrue(element("home-screen", in: app).exists)
        XCTAssertTrue(app.buttons["Home"].exists)
        XCTAssertTrue(app.buttons["Library"].exists)
        XCTAssertTrue(app.buttons["Store"].exists)
        XCTAssertTrue(app.buttons["Settings"].exists)
    }

    @MainActor
    func testFreshLaunchOffersBothCloudServices() {
        let app = makeApp(extraArguments: ["--cloudnow-ui-service-chooser"])
        app.launch()

        XCTAssertTrue(element("service-chooser", in: app).waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["GeForce NOW"].exists)
        XCTAssertTrue(app.buttons["Xbox Cloud Gaming"].exists)
    }

    @MainActor
    func testLoginProviderPickerUsesHorizontalFocusRailInLightAppearance() {
        assertLoginProviderPickerAppearance(.light)
    }

    @MainActor
    func testLoginProviderPickerUsesHorizontalFocusRailInDarkAppearance() {
        assertLoginProviderPickerAppearance(.dark)
    }

    @MainActor
    private func assertLoginProviderPickerAppearance(
        _ colorScheme: UITestColorScheme
    ) {
        let app = makeApp(
            colorScheme: colorScheme,
            extraArguments: ["--cloudnow-ui-login-provider-picker"]
        )
        app.launch()

        XCTAssertTrue(
            element("login-provider-picker", in: app)
                .waitForExistence(timeout: 8)
        )

        let providerNames = [
            "NVIDIA",
            "Digevo",
            "JioGamesCloud",
            "bro.game",
            "CloudGG",
            "SoftBank",
            "Taiwan Mobile",
            "Long Regional Partner Network International",
        ]
        let firstProvider = app.buttons[providerNames[0]]
        let secondProvider = app.buttons[providerNames[1]]
        XCTAssertTrue(firstProvider.waitForExistence(timeout: 3))
        XCTAssertTrue(secondProvider.waitForExistence(timeout: 3))
        XCTAssertTrue(waitForFocus(firstProvider))
        XCTAssertEqual(
            firstProvider.frame.midY,
            secondProvider.frame.midY,
            accuracy: 2
        )
        XCTAssertGreaterThan(secondProvider.frame.midX, firstProvider.frame.midX)

        for providerName in providerNames.dropFirst() {
            XCUIRemote.shared.press(.right)
            let provider = app.buttons[providerName]
            XCTAssertTrue(provider.waitForExistence(timeout: 3))
            XCTAssertTrue(
                waitForFocus(provider),
                "Expected focus on \(providerName)"
            )
        }

        let finalProvider = app.buttons[
            "Long Regional Partner Network International"
        ]
        XCTAssertGreaterThan(
            visibleFraction(
                of: finalProvider,
                inside: app.windows.firstMatch.frame
            ),
            0.9
        )
        attachScreenshot(
            of: app,
            named: "Login Provider Picker - \(colorScheme.rawValue.capitalized)"
        )

        XCUIRemote.shared.press(.down)
        XCTAssertTrue(waitForFocus(app.buttons["login.choose-service"]))
    }

    @MainActor
    func testXboxChoiceDisplaysMicrosoftDeviceCodeLogin() {
        let app = makeApp(extraArguments: ["--cloudnow-ui-service-chooser"])
        app.launch()

        let xbox = app.buttons["Xbox Cloud Gaming"]
        XCTAssertTrue(xbox.waitForExistence(timeout: 8))
        XCTAssertTrue(waitForFocus(app.buttons["GeForce NOW"]))
        XCUIRemote.shared.press(.right)
        XCTAssertTrue(waitForFocus(xbox))
        XCUIRemote.shared.press(.select)

        XCTAssertTrue(
            element("xbox-device-code-login", in: app)
                .waitForExistence(timeout: 5)
        )
        let qrCode = element("xbox-device-code-login.qr", in: app)
        XCTAssertTrue(qrCode.exists)
        XCTAssertEqual(
            qrCode.value as? String,
            "https://www.microsoft.com/link?otc=ABCD-EFGH"
        )
        XCTAssertTrue(element("xbox-device-code-login.code", in: app).exists)
        XCTAssertTrue(app.staticTexts["ABCD-EFGH"].exists)
        XCTAssertTrue(app.buttons["xbox-device-code-login.cancel"].exists)
    }

    @MainActor
    func testServiceChooserAndXboxDeviceCodeInLightAppearance() {
        assertServiceChooserAndXboxDeviceCodeAppearance(.light)
    }

    @MainActor
    func testServiceChooserAndXboxDeviceCodeInDarkAppearance() {
        assertServiceChooserAndXboxDeviceCodeAppearance(.dark)
    }

    @MainActor
    func testXboxLibraryRefreshProgressInLightAppearance() {
        assertXboxLibraryRefreshProgressAppearance(.light)
    }

    @MainActor
    func testXboxLibraryRefreshProgressInDarkAppearance() {
        assertXboxLibraryRefreshProgressAppearance(.dark)
    }

    @MainActor
    func testGermanLocalizationRendersServiceChooserAndXboxDeviceCode() {
        let app = makeApp(
            language: "de",
            localeIdentifier: "de_DE",
            extraArguments: ["--cloudnow-ui-service-chooser"]
        )
        app.launch()

        XCTAssertTrue(
            element("service-chooser", in: app)
                .waitForExistence(timeout: 8)
        )
        let chooserTitle = app.staticTexts["Cloud-Gaming-Dienst auswählen"]
        let chooserFooter = app.staticTexts[
            "Konten bleiben getrennt und angemeldet, wenn du zwischen Diensten wechselst."
        ]
        XCTAssertTrue(chooserTitle.exists, app.debugDescription)
        XCTAssertTrue(chooserFooter.exists, app.debugDescription)

        let geForceNow = app.buttons["GeForce NOW"]
        let xbox = app.buttons["Xbox Cloud Gaming"]
        XCTAssertTrue(geForceNow.exists)
        XCTAssertTrue(xbox.exists)
        XCTAssertLessThan(geForceNow.frame.midX, xbox.frame.midX)

        openXboxDeviceCodeLogin(in: app, xboxChoice: xbox)

        XCTAssertTrue(app.staticTexts["Bei Xbox Cloud Gaming anmelden"].exists)
        XCTAssertTrue(app.staticTexts["QR-Code scannen oder öffnen:"].exists)
        XCTAssertTrue(app.staticTexts["und diese PIN eingeben:"].exists)
        XCTAssertTrue(app.staticTexts["Warten auf Anmeldung..."].exists)
        XCTAssertEqual(
            app.buttons["xbox-device-code-login.cancel"].label,
            "Abbrechen"
        )
    }

    @MainActor
    func testArabicLocalizationRendersRightToLeftServiceChooser() {
        let app = makeApp(
            language: "ar",
            localeIdentifier: "ar_SA",
            extraArguments: ["--cloudnow-ui-service-chooser"]
        )
        app.launch()

        XCTAssertTrue(
            element("service-chooser", in: app)
                .waitForExistence(timeout: 8)
        )
        let chooserTitle = app.staticTexts["اختر خدمة الألعاب السحابية"]
        let chooserFooter = app.staticTexts[
            "تظل الحسابات منفصلة ومسجّلة الدخول عند التبديل بين الخدمات."
        ]
        XCTAssertTrue(chooserTitle.exists, app.debugDescription)
        XCTAssertTrue(chooserFooter.exists, app.debugDescription)

        let geForceNow = app.buttons["GeForce NOW"]
        let xbox = app.buttons["Xbox Cloud Gaming"]
        XCTAssertTrue(geForceNow.exists)
        XCTAssertTrue(xbox.exists)
        XCTAssertGreaterThan(
            geForceNow.frame.midX,
            xbox.frame.midX,
            "The first service choice should lead from the right in Arabic."
        )

        let windowFrame = app.windows.firstMatch.frame
        XCTAssertGreaterThan(
            visibleFraction(of: chooserTitle, inside: windowFrame),
            0.9
        )
        XCTAssertGreaterThan(
            visibleFraction(of: chooserFooter, inside: windowFrame),
            0.9
        )
    }

    @MainActor
    func testGermanLocalizationRendersConfiguredXboxSettings() {
        let app = makeApp(
            language: "de",
            localeIdentifier: "de_DE",
            extraArguments: [
                "--cloudnow-ui-service-chooser",
                "--cloudnow-ui-xbox-configured",
            ]
        )
        app.launch()

        openConfiguredXbox(in: app)
        let emptyHomeMessage = app.staticTexts[
            "Starten Sie ein Spiel, damit es hier erscheint, oder fügen Sie unter „Durchsuchen“ Favoriten hinzu."
        ]
        XCTAssertTrue(emptyHomeMessage.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(
            visibleFraction(
                of: emptyHomeMessage,
                inside: app.windows.firstMatch.frame
            ),
            0.9
        )
        openXboxSettings(in: app, settingsLabel: "Einstellungen")

        let resolution = element(
            "settings.stream-quality.resolution",
            in: app
        )
        let gameLanguage = element(
            "settings.stream-quality.game-language",
            in: app
        )
        XCTAssertTrue(resolution.waitForExistence(timeout: 3))
        XCTAssertTrue(gameLanguage.waitForExistence(timeout: 3))
        XCTAssertEqual(resolution.label, "Auflösung")
        XCTAssertEqual(resolution.value as? String, "Automatisch")
        XCTAssertEqual(gameLanguage.label, "Sprache des Spiels")
        XCTAssertEqual(gameLanguage.value as? String, "Automatisch")

        let focusedGameLanguage = app.descendants(matching: .any)
            .matching(NSPredicate(
                format: "hasFocus == true AND label CONTAINS %@",
                "Sprache des Spiels"
            ))
            .firstMatch
        for _ in 0 ..< 20 {
            if focusedGameLanguage.exists {
                break
            }
            XCUIRemote.shared.press(.down)
        }
        XCTAssertTrue(focusedGameLanguage.waitForExistence(timeout: 3))
        XCUIRemote.shared.press(.select)
        let gameLanguagePage = element(
            "settings.stream-quality.game-language.page",
            in: app
        )
        XCTAssertTrue(gameLanguagePage.waitForExistence(timeout: 3))
        let automatic = element(
            "settings.stream-quality.game-language.option.automatic",
            in: app
        )
        XCTAssertTrue(automatic.waitForExistence(timeout: 3))
        XCTAssertTrue(
            focusedElement(labeled: "Automatisch", in: app)
                .waitForExistence(timeout: 3)
        )
        XCTAssertTrue(automatic.isSelected)
        let japanese = app.descendants(matching: .any)
            .matching(NSPredicate(
                format: "label == %@",
                "Japanisch (Japan)"
            ))
            .firstMatch
        XCTAssertTrue(japanese.waitForExistence(timeout: 3), app.debugDescription)
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(
            element("xbox-settings-screen", in: app)
                .waitForExistence(timeout: 3)
        )
        XCTAssertEqual(gameLanguage.value as? String, "Automatisch")

        let windowFrame = app.windows.firstMatch.frame
        XCTAssertGreaterThan(
            visibleFraction(of: resolution, inside: windowFrame),
            0.9
        )
        XCTAssertGreaterThan(
            visibleFraction(of: gameLanguage, inside: windowFrame),
            0.9
        )
    }

    @MainActor
    func testArabicLocalizationRendersConfiguredXboxSettingsRightToLeft() {
        let app = makeApp(
            language: "ar",
            localeIdentifier: "ar_SA",
            extraArguments: [
                "--cloudnow-ui-service-chooser",
                "--cloudnow-ui-xbox-configured",
            ]
        )
        app.launch()

        openConfiguredXboxSettings(in: app, settingsLabel: "الإعدادات")

        let home = app.tabBars.buttons["الرئيسية"]
        let library = app.tabBars.buttons["المكتبة"]
        let browse = app.tabBars.buttons["تصفح"]
        let settings = app.tabBars.buttons["الإعدادات"]
        XCTAssertTrue(home.exists)
        XCTAssertTrue(library.exists)
        XCTAssertTrue(browse.exists)
        XCTAssertTrue(settings.exists)
        XCTAssertGreaterThan(home.frame.midX, library.frame.midX)
        XCTAssertGreaterThan(library.frame.midX, browse.frame.midX)
        XCTAssertGreaterThan(browse.frame.midX, settings.frame.midX)

        let resolution = element(
            "settings.stream-quality.resolution",
            in: app
        )
        let gameLanguage = element(
            "settings.stream-quality.game-language",
            in: app
        )
        XCTAssertTrue(resolution.waitForExistence(timeout: 3))
        XCTAssertTrue(gameLanguage.waitForExistence(timeout: 3))
        XCTAssertEqual(resolution.label, "الدقة")
        XCTAssertEqual(resolution.value as? String, "تلقائي")
        XCTAssertEqual(gameLanguage.label, "لغة اللعبة")
        XCTAssertEqual(gameLanguage.value as? String, "تلقائي")

        let windowFrame = app.windows.firstMatch.frame
        XCTAssertGreaterThan(
            visibleFraction(of: resolution, inside: windowFrame),
            0.9
        )
        XCTAssertGreaterThan(
            visibleFraction(of: gameLanguage, inside: windowFrame),
            0.9
        )
    }

    @MainActor
    func testConfiguredXboxUsesCloudNowShellAndRoundTripsBetweenServices() {
        let app = makeApp(extraArguments: [
            "--cloudnow-ui-service-chooser",
            "--cloudnow-ui-xbox-configured",
        ])
        app.launch()

        let xbox = app.buttons["Xbox Cloud Gaming"]
        XCTAssertTrue(xbox.waitForExistence(timeout: 8))
        XCUIRemote.shared.press(.right)
        XCTAssertTrue(waitForFocus(xbox))
        XCUIRemote.shared.press(.select)

        assertEmptyXboxHome(in: app)

        let xboxProviderSwitcher = app.buttons["Cloud Service"]
        XCTAssertTrue(xboxProviderSwitcher.waitForExistence(timeout: 3))
        XCTAssertEqual(xboxProviderSwitcher.value as? String, "Xbox Cloud Gaming")
        assertLeadingProviderSwitcher(
            xboxProviderSwitcher,
            firstTab: app.buttons["Home"],
            in: app
        )
        let xboxProviderSwitcherFrame = xboxProviderSwitcher.frame
        openProviderMenu(
            xboxProviderSwitcher,
            in: app,
            tabLabels: ["Home", "Library", "Settings"]
        )
        let switchToGeForceNow = element("provider-option.geforce-now", in: app)
        XCTAssertTrue(switchToGeForceNow.waitForExistence(timeout: 3))
        XCTAssertTrue(switchToGeForceNow.isEnabled)
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(element("home-screen", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Fixture Racer"].waitForExistence(timeout: 5))

        let geForceNowProviderSwitcher = app.buttons["Cloud Service"]
        XCTAssertTrue(geForceNowProviderSwitcher.waitForExistence(timeout: 3))
        XCTAssertEqual(geForceNowProviderSwitcher.value as? String, "GeForce NOW")
        let geForceNowHome = app.buttons["Home"]
        if !geForceNowHome.hasFocus {
            XCUIRemote.shared.press(.right)
        }
        XCTAssertTrue(waitForFocus(geForceNowHome))
        assertLeadingProviderSwitcher(
            geForceNowProviderSwitcher,
            firstTab: geForceNowHome,
            in: app
        )
        XCTAssertEqual(
            geForceNowProviderSwitcher.frame.height,
            xboxProviderSwitcherFrame.height,
            accuracy: 1
        )
        XCTAssertLessThanOrEqual(
            abs(
                geForceNowProviderSwitcher.frame.width
                    - xboxProviderSwitcherFrame.width
            ),
            1
        )
        openProviderMenu(
            geForceNowProviderSwitcher,
            in: app,
            tabLabels: ["Home", "Library", "Store", "Settings"]
        )
        let switchToXbox = element("provider-option.xbox-cloud-gaming", in: app)
        XCTAssertTrue(switchToXbox.waitForExistence(timeout: 3))
        XCTAssertTrue(switchToXbox.isEnabled)
        XCUIRemote.shared.press(.select)

        assertEmptyXboxHome(in: app)
    }

    @MainActor
    func testProviderSwitcherRetractsWithNativeNavigationInBothModes() {
        let geForceNowApp = makeApp()
        geForceNowApp.launch()

        openSettings(in: geForceNowApp)
        assertProviderSwitcherFollowsNativeNavigation(
            in: geForceNowApp,
            selectedTab: geForceNowApp.buttons["Settings"]
        )
        geForceNowApp.terminate()

        let xboxApp = makeApp(extraArguments: [
            "--cloudnow-ui-service-chooser",
            "--cloudnow-ui-xbox-configured",
        ])
        xboxApp.launch()

        let xboxChoice = xboxApp.buttons["Xbox Cloud Gaming"]
        XCTAssertTrue(xboxChoice.waitForExistence(timeout: 8))
        XCUIRemote.shared.press(.right)
        XCTAssertTrue(waitForFocus(xboxChoice))
        XCUIRemote.shared.press(.select)

        let xboxSettings = xboxApp.buttons["Settings"]
        XCTAssertTrue(xboxSettings.waitForExistence(timeout: 5))
        selectTab(xboxSettings, movingRight: 3)
        assertProviderSwitcherFollowsNativeNavigation(
            in: xboxApp,
            selectedTab: xboxSettings
        )
    }

    @MainActor
    func testConfiguredXboxLaunchCanBeCancelledBeforeConnection() {
        let app = makeApp(extraArguments: [
            "--cloudnow-ui-service-chooser",
            "--cloudnow-ui-xbox-configured",
        ])
        app.launch()

        let xbox = app.buttons["Xbox Cloud Gaming"]
        XCTAssertTrue(xbox.waitForExistence(timeout: 8))
        XCUIRemote.shared.press(.right)
        XCTAssertTrue(waitForFocus(xbox))
        XCUIRemote.shared.press(.select)

        assertEmptyXboxHome(in: app)
        let library = app.tabBars.buttons["Library"]
        XCTAssertTrue(library.waitForExistence(timeout: 3))
        selectTab(library, movingRight: 1)
        XCTAssertTrue(
            element("xbox-library-screen", in: app)
                .waitForExistence(timeout: 3)
        )

        let racer = app.buttons["Fixture Racer"]
        XCTAssertTrue(racer.waitForExistence(timeout: 5))
        focusAndSelect(
            racer,
            directions: [.down, .left, .right],
            pressesPerDirection: 8
        )
        let carouselRacer = focusedButton(labeled: "Fixture Racer", in: app)
        XCTAssertTrue(carouselRacer.waitForExistence(timeout: 3))
        XCUIRemote.shared.press(.select)

        let play = element("xbox-game.play.FIXTURE-RACER", in: app)
        XCTAssertTrue(play.waitForExistence(timeout: 3))
        focusAndSelect(
            play,
            directions: [.down, .up, .left, .right],
            pressesPerDirection: 6
        )
        XCTAssertTrue(
            element("xbox-stream-state.requesting-access", in: app)
                .waitForExistence(timeout: 5)
        )

        let cancel = element("xbox-stream.cancel", in: app)
        XCTAssertTrue(cancel.waitForExistence(timeout: 3))
        focusAndSelect(
            cancel,
            directions: [.down, .up, .left, .right],
            pressesPerDirection: 4
        )
        XCTAssertTrue(
            element("xbox-library-screen", in: app)
                .waitForExistence(timeout: 5)
        )
        XCTAssertTrue(waitForFocus(racer))
    }

    @MainActor
    func testXboxStreamPresentationFixturesCoverEveryLifecycleState() {
        let states = [
            "idle",
            "allocating",
            "queued",
            "provisioning",
            "connecting",
            "streaming",
            "reconnecting",
            "resumable",
            "failure",
            "stopping",
        ]

        for state in states {
            let app = makeApp(extraArguments: [
                "--cloudnow-ui-xbox-stream-state",
                state,
            ])
            app.launch()

            XCTAssertTrue(
                element("cloud-stream-state.\(state)", in: app)
                    .waitForExistence(timeout: 8),
                "Missing deterministic stream fixture for \(state)"
            )
            app.terminate()
        }
    }

    @MainActor
    func testXboxFreeWithAdsAndMembershipAreExposed() {
        let app = makeApp(extraArguments: [
            "--cloudnow-ui-service-chooser",
            "--cloudnow-ui-xbox-configured",
        ])
        app.launch()

        let xbox = app.buttons["Xbox Cloud Gaming"]
        XCTAssertTrue(xbox.waitForExistence(timeout: 8))
        XCUIRemote.shared.press(.right)
        XCTAssertTrue(waitForFocus(xbox))
        XCUIRemote.shared.press(.select)

        assertEmptyXboxHome(in: app)

        let library = app.tabBars.buttons["Library"]
        XCTAssertTrue(library.waitForExistence(timeout: 3))
        selectTab(library, movingRight: 1)
        XCTAssertTrue(
            element("xbox-library-screen", in: app)
                .waitForExistence(timeout: 3)
        )
        XCTAssertTrue(element("catalog-result-count", in: app).exists)
        XCTAssertTrue(app.buttons["catalog-sort-menu"].exists)
        XCTAssertTrue(app.buttons["catalog-filter-button"].exists)
        XCTAssertTrue(app.buttons["reloadXboxCloudCatalogButton"].exists)
        XCTAssertFalse(app.buttons["Fixture Touch Only"].exists)
        XCTAssertFalse(app.buttons["Fixture Preview Locked"].exists)

        let freeGame = element(
            "xbox-game-card.FIXTURE-ADVENTURE.freeWithAds.fixture-adventure",
            in: app
        )
        XCTAssertTrue(freeGame.waitForExistence(timeout: 3))
        focusAndSelect(
            freeGame,
            directions: [.down, .left, .right],
            pressesPerDirection: 8
        )
        XCTAssertTrue(
            element("xbox-game-carousel", in: app)
                .waitForExistence(timeout: 3)
        )
        let freeCarouselCard = focusedButton(
            labeled: "Fixture Adventure",
            in: app
        )
        XCTAssertTrue(freeCarouselCard.waitForExistence(timeout: 3))
        XCTAssertTrue(waitForFocus(freeCarouselCard))
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(
            element("xbox-game.play.FIXTURE-ADVENTURE", in: app)
                .waitForExistence(timeout: 3)
        )
        XCTAssertTrue(
            app.staticTexts[
                "A deterministic adventure fixture with an ad-supported route."
            ].exists
        )
        XCUIRemote.shared.press(.menu)
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(waitForFocus(freeGame))

        let browse = app.tabBars.buttons["Browse"]
        XCTAssertTrue(browse.waitForExistence(timeout: 3))
        focusAndSelect(
            browse,
            directions: [.up, .right, .left],
            pressesPerDirection: 12
        )
        XCTAssertTrue(
            element("xbox-browse-screen", in: app)
                .waitForExistence(timeout: 3)
        )

        let touchOnly = element(
            "xbox-game-card.FIXTURE-TOUCH-ONLY.standard.fixture-touch-only",
            in: app
        )
        XCTAssertTrue(touchOnly.waitForExistence(timeout: 3))
        focusAndSelect(
            touchOnly,
            directions: [.down, .right, .left],
            pressesPerDirection: 8
        )
        let touchOnlyCarouselCard = focusedButton(
            labeled: "Fixture Touch Only",
            in: app
        )
        XCTAssertTrue(touchOnlyCarouselCard.waitForExistence(timeout: 3))
        XCTAssertTrue(waitForFocus(touchOnlyCarouselCard))
        XCUIRemote.shared.press(.select)
        let unavailableInputPlay = element(
            "xbox-game.play.FIXTURE-TOUCH-ONLY",
            in: app
        )
        XCTAssertTrue(unavailableInputPlay.waitForExistence(timeout: 3))
        XCTAssertFalse(unavailableInputPlay.isEnabled)
        XCTAssertTrue(
            unavailableInputPlay.label.contains("compatible controller")
        )
        XCUIRemote.shared.press(.menu)
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(waitForFocus(touchOnly))

        let lockedPreview = element(
            "xbox-game-card.FIXTURE-PREVIEW-LOCKED.freeWithAds.fixture-preview-locked",
            in: app
        )
        XCTAssertTrue(lockedPreview.waitForExistence(timeout: 3))
        focusAndSelect(
            lockedPreview,
            directions: [.down, .right, .left],
            pressesPerDirection: 8
        )
        let lockedCarouselCard = focusedButton(
            labeled: "Fixture Preview Locked",
            in: app
        )
        XCTAssertTrue(lockedCarouselCard.waitForExistence(timeout: 3))
        XCTAssertTrue(waitForFocus(lockedCarouselCard))
        XCUIRemote.shared.press(.select)
        let unavailablePlay = element(
            "xbox-game.play.FIXTURE-PREVIEW-LOCKED",
            in: app
        )
        XCTAssertTrue(unavailablePlay.waitForExistence(timeout: 3))
        XCTAssertFalse(unavailablePlay.isEnabled)
        XCTAssertTrue(unavailablePlay.label.contains("Access not confirmed"))
        XCUIRemote.shared.press(.menu)
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(waitForFocus(lockedPreview))

        let settings = app.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 3))
        focusAndSelect(
            settings,
            directions: [.up, .right, .left],
            pressesPerDirection: 12
        )

        let membership = element("xbox-settings.membership", in: app)
        for _ in 0 ..< 50 where !membership.exists {
            XCUIRemote.shared.press(.down)
        }
        XCTAssertTrue(membership.waitForExistence(timeout: 3))
        XCTAssertTrue(
            "\(membership.label) \(accessibilityValue(of: membership))"
                .contains("Game Pass Ultimate")
        )
    }

    @MainActor
    func testXboxBrowseExposesProviderAppropriateFilters() {
        let app = makeApp(extraArguments: [
            "--cloudnow-ui-service-chooser",
            "--cloudnow-ui-xbox-configured",
        ])
        app.launch()

        let xbox = app.buttons["Xbox Cloud Gaming"]
        XCTAssertTrue(xbox.waitForExistence(timeout: 8))
        XCUIRemote.shared.press(.right)
        XCTAssertTrue(waitForFocus(xbox))
        XCUIRemote.shared.press(.select)

        assertEmptyXboxHome(in: app)
        let browse = app.tabBars.buttons["Browse"]
        XCTAssertTrue(browse.waitForExistence(timeout: 3))
        selectTab(browse, movingRight: 2)

        let filters = app.buttons["catalog-filter-button"]
        XCTAssertTrue(filters.waitForExistence(timeout: 3))
        let filterFocusDirections: [XCUIRemote.Button] = [
            .down,
            .down,
            .left,
        ]
        for direction in filterFocusDirections {
            if filters.hasFocus {
                break
            }
            XCUIRemote.shared.press(direction)
        }
        XCTAssertTrue(waitForFocus(filters))
        XCUIRemote.shared.press(.select)

        XCTAssertTrue(
            element("xbox-catalog-filter-sheet", in: app)
                .waitForExistence(timeout: 3)
        )
        XCTAssertFalse(filterOptionButton(labeled: "Favorites", in: app).exists)
        XCTAssertTrue(
            filterOptionButton(labeled: "Cloud gaming access", in: app).exists
        )
        XCTAssertTrue(filterOptionButton(labeled: "Free with ads", in: app).exists)
        XCTAssertTrue(filterOptionButton(labeled: "Owned", in: app).exists)
        XCTAssertTrue(filterOptionButton(labeled: "Controller", in: app).exists)
        XCTAssertFalse(filterOptionButton(labeled: "Touch", in: app).exists)
        XCTAssertTrue(
            filterOptionButton(labeled: "Keyboard & Mouse", in: app).exists
        )
        XCTAssertTrue(filterOptionButton(labeled: "Racing", in: app).exists)
        XCTAssertTrue(filterOptionButton(labeled: "Adventure", in: app).exists)
        XCTAssertTrue(filterOptionButton(labeled: "Puzzle", in: app).exists)
    }

    @MainActor
    func testXboxLibraryToolbarAdaptsToSearchKeyboard() {
        let app = makeApp(extraArguments: [
            "--cloudnow-ui-service-chooser",
            "--cloudnow-ui-xbox-configured",
            "--cloudnow-ui-xbox-search-focused",
        ])
        app.launch()

        let xbox = app.buttons["Xbox Cloud Gaming"]
        XCTAssertTrue(xbox.waitForExistence(timeout: 8))
        XCUIRemote.shared.press(.right)
        XCTAssertTrue(waitForFocus(xbox))
        XCUIRemote.shared.press(.select)

        assertEmptyXboxHome(in: app)
        let library = app.tabBars.buttons["Library"]
        XCTAssertTrue(library.waitForExistence(timeout: 3))
        selectTab(library, movingRight: 1)

        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))

        let filters = app.buttons["catalog-filter-button"]
        let refresh = app.buttons["reloadXboxCloudCatalogButton"]
        XCTAssertTrue(filters.waitForExistence(timeout: 3))
        XCTAssertTrue(refresh.waitForExistence(timeout: 3))
        XCTAssertTrue(refresh.isEnabled)
        XCTAssertGreaterThan(
            visibleFraction(of: refresh, inside: app.windows.firstMatch.frame),
            0.95
        )
        XCTAssertLessThanOrEqual(refresh.frame.height, filters.frame.height * 1.25)
    }

    @MainActor
    func testCloudServiceSettingsOnlyShowsOtherProvider() {
        let app = makeApp(extraArguments: ["--cloudnow-ui-service-chooser"])
        app.launch()

        let geForceNow = app.buttons["GeForce NOW"]
        XCTAssertTrue(geForceNow.waitForExistence(timeout: 8))
        XCTAssertTrue(waitForFocus(geForceNow))
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(element("main-navigation", in: app).waitForExistence(timeout: 5))

        openSettings(in: app)
        XCTAssertTrue(
            app.buttons["service-switch.xbox-cloud-gaming"]
                .waitForExistence(timeout: 3)
        )
        XCTAssertFalse(app.buttons["service-switcher"].exists)
        XCTAssertFalse(app.buttons["Choose Another Service"].exists)
    }

    @MainActor
    func testBoosteroidRestoresPlatformKeychainAfterProcessTermination() throws {
        let scope = UUID().uuidString
        let app = makeApp(extraArguments: ["--cloudnow-ui-service-chooser"])
        app.launchEnvironment["CLOUDNOW_FIXTURE_KEYCHAIN"] = scope
        let choice = app.buttons["Boosteroid"]
        let title = app.buttons["Fixture Racing"]
        app.launch()
        XCTAssertTrue(choice.waitForExistence(timeout: 8))
        focusAndSelect(choice, directions: [.right], pressesPerDirection: 3)
        let newCode = app.buttons["New Code"]
        let qrAppeared = newCode.waitForExistence(timeout: 4)
        try XCTSkipIf(!qrAppeared && app.staticTexts["keychain · OSStatus \(errSecMissingEntitlement)"].exists,
                      "The unsigned app lacks a Keychain access group. Run with simulator signing enabled.")
        XCTAssertTrue(qrAppeared)
        XCTAssertTrue(title.waitForExistence(timeout: 8))
        app.terminate()
        // The second process's recording transport rejects both QR and renewal.
        app.launchArguments.append("--cloudnow-ui-boosteroid-saved-login")
        app.launch()
        XCTAssertTrue(choice.waitForExistence(timeout: 8))
        focusAndSelect(choice, directions: [.right], pressesPerDirection: 3)
        XCTAssertTrue(title.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Boosteroid Fixture Player"].exists)
    }

    @MainActor
    func testBoosteroidCanLeavePendingCleanupAndRetryFromLibrary() {
        let app = makeApp(extraArguments: ["--cloudnow-ui-service-chooser", "--cloudnow-ui-boosteroid-recovery"])
        app.launch()
        let choice = app.buttons["Boosteroid"]
        XCTAssertTrue(choice.waitForExistence(timeout: 8))
        focusAndSelect(choice, directions: [.right], pressesPerDirection: 3)
        let end = app.buttons["End Session"]
        XCTAssertTrue(end.waitForExistence(timeout: 10))
        focusAndSelect(end, directions: [.up, .down], pressesPerDirection: 2)
        XCTAssertTrue(app.staticTexts["End Session · last-session/live · pending"].waitForExistence(timeout: 4))
        XCUIRemote.shared.press(.menu)
        let recovery = app.buttons["Session cleanup pending"]
        XCTAssertTrue(recovery.waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["Fixture Racing"].exists)
        focusAndSelect(recovery, directions: [.down, .up, .left, .down], pressesPerDirection: 3)
        XCTAssertTrue(end.waitForExistence(timeout: 4))
        focusAndSelect(end, directions: [.up, .down], pressesPerDirection: 2)
        XCTAssertTrue(app.buttons["Fixture Racing"].waitForExistence(timeout: 6))
        XCTAssertTrue(recovery.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testBoosteroidCanReturnToLibraryWhileEndIsCheckingStatus() {
        let app = makeApp(extraArguments: ["--cloudnow-ui-service-chooser", "--cloudnow-ui-boosteroid-recovery", "--cloudnow-ui-boosteroid-slow-cleanup"])
        app.launch()
        let choice = app.buttons["Boosteroid"]
        XCTAssertTrue(choice.waitForExistence(timeout: 8))
        focusAndSelect(choice, directions: [.right], pressesPerDirection: 3)
        let end = app.buttons["End Session"]
        XCTAssertTrue(end.waitForExistence(timeout: 10))
        focusAndSelect(end, directions: [.up, .down], pressesPerDirection: 2)
        XCTAssertTrue(app.staticTexts["last-session/live"].waitForExistence(timeout: 4))
        XCUIRemote.shared.press(.menu)
        let recovery = app.buttons["Session cleanup pending"]
        XCTAssertTrue(recovery.waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["Fixture Racing"].exists)
        XCTAssertTrue(recovery.waitForNonExistence(timeout: 12))
        XCTAssertTrue(app.buttons["Fixture Racing"].exists)
    }

    @MainActor
    func testBoosteroidCancelAndBackDuringRejoinReturnToRecovery() {
        let app = makeApp(extraArguments: ["--cloudnow-ui-service-chooser", "--cloudnow-ui-boosteroid-recovery", "--cloudnow-ui-boosteroid-slow-rejoin"])
        app.launch()
        let choice = app.buttons["Boosteroid"]
        XCTAssertTrue(choice.waitForExistence(timeout: 8))
        focusAndSelect(choice, directions: [.right], pressesPerDirection: 3)
        let rejoin = app.buttons["Rejoin Session"]
        XCTAssertTrue(rejoin.waitForExistence(timeout: 10))
        for button in [XCUIRemote.Button.select, .menu] {
            focusAndSelect(rejoin, directions: [.up, .down], pressesPerDirection: 2)
            let cancel = app.buttons["Cancel"]
            XCTAssertTrue(cancel.waitForExistence(timeout: 4))
            XCTAssertTrue(waitForFocus(cancel))
            XCUIRemote.shared.press(button)
            XCTAssertTrue(rejoin.waitForExistence(timeout: 4))
            XCTAssertTrue(app.buttons["End Session"].exists)
        }
    }

    @MainActor
    func testBoosteroidCanDeclineADiscoveredLiveSession() {
        let app = makeApp(extraArguments: ["--cloudnow-ui-service-chooser", "--cloudnow-ui-boosteroid-recovery", "--cloudnow-ui-boosteroid-discovered-game"])
        app.launch()
        let choice = app.buttons["Boosteroid"]
        XCTAssertTrue(choice.waitForExistence(timeout: 8))
        focusAndSelect(choice, directions: [.right], pressesPerDirection: 3)
        let rejoin = app.buttons["Rejoin Session"]
        XCTAssertTrue(rejoin.waitForExistence(timeout: 10))
        focusAndSelect(rejoin, directions: [.up, .down], pressesPerDirection: 2)
        let notice = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "may be open on another device")).firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["Cancel"].exists)
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(notice.waitForNonExistence(timeout: 4))
        XCTAssertTrue(app.buttons["End Session"].exists)
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(app.buttons["Session cleanup pending"].waitForExistence(timeout: 4))
    }

    @MainActor
    func testBoosteroidQRLibrarySurvivesSwitchesToGeForceNowAndXbox() {
        let app = makeApp(extraArguments: ["--cloudnow-ui-service-chooser", "--cloudnow-ui-xbox-configured"])
        app.launch()
        let choice = app.buttons["Boosteroid"]
        XCTAssertTrue(choice.waitForExistence(timeout: 8))
        focusAndSelect(choice, directions: [.right], pressesPerDirection: 3)
        let newCode = app.buttons["New Code"]
        XCTAssertTrue(newCode.waitForExistence(timeout: 4))
        XCTAssertTrue(app.staticTexts["Boosteroid Fixture Player"].waitForExistence(timeout: 8))
        let racing = app.buttons["Fixture Racing"]
        let adventure = app.buttons["boosteroid.502"]
        XCTAssertTrue(racing.waitForExistence(timeout: 4))
        XCTAssertTrue(adventure.exists)
        attachScreenshot(of: app, named: "boosteroid-library")
        XCTAssertLessThan(racing.frame.maxX, adventure.frame.minX)
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        focusAndSelect(racing, directions: [.down, .left, .down], pressesPerDirection: 3)
        XCTAssertTrue(app.staticTexts["Fixture Studio"].waitForExistence(timeout: 4))
        attachScreenshot(of: app, named: "boosteroid-game-detail")
        XCTAssertTrue(app.buttons["boosteroid.detail.play"].exists)
        XCTAssertFalse(element("boosteroid.settings.resolution", in: app).exists)
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(racing.waitForExistence(timeout: 4))

        let serviceMenu = app.buttons["Cloud Service"]
        for _ in 0 ..< 4 where !app.buttons["Library"].hasFocus && !app.buttons["Settings"].hasFocus {
            XCUIRemote.shared.press(.up)
        }
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: serviceMenu)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 3), .completed)
        openProviderMenu(serviceMenu, in: app, tabLabels: ["Library", "Settings"])
        XCTAssertTrue(element("provider-option.geforce-now", in: app).waitForExistence(timeout: 3))
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(element("home-screen", in: app).waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Boosteroid Fixture Player"].exists)
        // After a service switch, focus can return to the menu immediately before Home.
        selectTab(app.buttons["Settings"], movingRight: 4)
        focusAndSelect(labelContaining: "Switch to Boosteroid", in: app, directions: [.down, .up], pressesPerDirection: 10)
        XCTAssertTrue(app.staticTexts["Boosteroid Fixture Player"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["Fixture Racing"].exists)
        XCTAssertFalse(newCode.exists)

        selectTab(app.buttons["Settings"], movingRight: 2)
        XCTAssertTrue(element("boosteroid.settings.resolution", in: app).waitForExistence(timeout: 4))
        XCTAssertTrue(element("boosteroid.settings.codec", in: app).waitForExistence(timeout: 4))
        // tvOS gives focus to the Form cell surrounding the navigation link.
        let bitrate = app.cells.containing(.button, identifier: "boosteroid.settings.bitrate").firstMatch
        XCTAssertTrue(bitrate.waitForExistence(timeout: 4))
        focusAndSelect(bitrate, directions: [.down, .up], pressesPerDirection: 8)
        let automatic = element("boosteroid.bitrate.automatic", in: app)
        let manual = element("boosteroid.bitrate.value", in: app)
        XCTAssertTrue(automatic.waitForExistence(timeout: 4))
        let wasManual = manual.exists
        focusAndSelect(automatic, directions: [.up], pressesPerDirection: 4)
        XCTAssertTrue(wasManual ? manual.waitForNonExistence(timeout: 3) : manual.waitForExistence(timeout: 3))
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(bitrate.waitForExistence(timeout: 4))
        focusAndSelect(bitrate, directions: [.down, .up], pressesPerDirection: 8)
        XCTAssertTrue(automatic.waitForExistence(timeout: 4))
        XCTAssertEqual(manual.exists, wasManual)
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(bitrate.waitForExistence(timeout: 4))
        XCTAssertTrue(element("boosteroid.settings.rumble", in: app).waitForExistence(timeout: 4))
        XCTAssertTrue(element("boosteroid.settings.rumble-power", in: app).waitForExistence(timeout: 4))
        focusAndSelect(labelContaining: "Clear Cache", in: app, directions: [.down, .up], pressesPerDirection: 6)
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 4))
        focusAndSelect(focusedButton(labeled: "Clear Cache", in: app), directions: [.left, .right, .up, .down], pressesPerDirection: 2)
        XCTAssertTrue(app.staticTexts["Cached content was removed successfully."].waitForExistence(timeout: 4))
        XCTAssertTrue(focusedButton(labeled: "OK", in: app).waitForExistence(timeout: 4))
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.alerts.firstMatch.waitForNonExistence(timeout: 4))
        focusAndSelect(labelContaining: "Switch to Xbox Cloud Gaming", in: app, directions: [.up, .down], pressesPerDirection: 10)
        assertEmptyXboxHome(in: app)
        XCTAssertFalse(app.staticTexts["Boosteroid Fixture Player"].exists)
        XCTAssertFalse(app.buttons["Fixture Racing"].exists)
        openXboxSettings(in: app, settingsLabel: "Settings")
        focusAndSelect(labelContaining: "Switch to Boosteroid", in: app, directions: [.down, .up], pressesPerDirection: 10)
        XCTAssertTrue(app.staticTexts["Boosteroid Fixture Player"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["Fixture Racing"].exists)
        XCTAssertFalse(newCode.exists)
    }

    @MainActor
    func testSettingsSwitchesBetweenConfiguredServicesAndBack() {
        let app = makeApp(extraArguments: [
            "--cloudnow-ui-service-chooser",
            "--cloudnow-ui-xbox-configured",
        ])
        app.launch()

        let geForceNow = app.buttons["GeForce NOW"]
        XCTAssertTrue(geForceNow.waitForExistence(timeout: 8))
        XCTAssertTrue(waitForFocus(geForceNow))
        XCUIRemote.shared.press(.select)

        XCTAssertTrue(element("home-screen", in: app).waitForExistence(timeout: 5))
        openSettings(in: app)

        let switchToXbox = app.buttons["service-switch.xbox-cloud-gaming"]
        XCTAssertTrue(switchToXbox.waitForExistence(timeout: 3))
        focusAndSelect(
            labelContaining: "Switch to Xbox Cloud Gaming",
            in: app,
            directions: [.down, .up],
            pressesPerDirection: 8
        )

        assertEmptyXboxHome(in: app)
        openXboxSettings(in: app, settingsLabel: "Settings")

        let switchToGeForceNow = app.buttons["service-switch.geforce-now"]
        XCTAssertTrue(switchToGeForceNow.waitForExistence(timeout: 3))
        focusAndSelect(
            labelContaining: "Switch to GeForce NOW",
            in: app,
            directions: [.down, .up],
            pressesPerDirection: 8
        )

        XCTAssertTrue(element("home-screen", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Fixture Racer"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testMainTabsSwitchBetweenLibraryAndStore() {
        let app = makeApp()
        app.launch()

        let library = app.buttons["Library"]
        XCTAssertTrue(library.waitForExistence(timeout: 8))
        selectTab(library, movingRight: 1)
        XCTAssertTrue(element("library-screen", in: app).waitForExistence(timeout: 3))

        let store = app.buttons["Store"]
        XCTAssertTrue(store.waitForExistence(timeout: 3))
        selectTab(store, movingRight: 1)
        XCTAssertTrue(element("store-screen", in: app).waitForExistence(timeout: 3))
    }

    @MainActor
    func testGeForceNowStoreFootersDoNotRequireLibraryOrSubscription() {
        let app = makeApp()
        app.launch()

        let store = app.buttons["Store"]
        XCTAssertTrue(store.waitForExistence(timeout: 8))
        selectTab(store, movingRight: 2)
        XCTAssertTrue(element("store-screen", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["catalog-filter-button"].waitForExistence(timeout: 3))
        XCUIRemote.shared.press(.down)
        XCUIRemote.shared.press(.down)
        focusAndSelect(app.buttons["catalog-filter-button"], directions: [.right, .left], pressesPerDirection: 4)
        XCTAssertTrue(filterOptionButton(labeled: "My Library", in: app).waitForExistence(timeout: 3))
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(waitForFocus(app.buttons["catalog-filter-button"]))

        let racer = app.buttons["Fixture Racer"]
        focus(racer, directions: [.down, .left, .right], pressesPerDirection: 12)
        XCTAssertTrue((racer.value as? String)?.contains("Steam, Ubisoft Connect") == true)
        XCTAssertTrue((racer.value as? String)?.contains("Ubisoft+ Classics") == true)
        attachScreenshot(of: app, named: "GFN compact store and subscription rows")

        let strategy = app.buttons["Fixture Strategy"]
        focus(strategy, directions: [.right], pressesPerDirection: 2)
        XCTAssertTrue((strategy.value as? String)?.contains("Epic Games, Xbox") == true)
        XCTAssertFalse((strategy.value as? String)?.contains("Available with") == true)
        attachScreenshot(of: app, named: "GFN owned store footer without subscriptions")

        let unowned = app.buttons["Fixture Unowned"]
        focus(unowned, directions: [.right], pressesPerDirection: 2)
        XCTAssertTrue((unowned.value as? String)?.contains("Steam, Xbox, Ubisoft Connect, Epic Games") == true)
        XCTAssertFalse((unowned.value as? String)?.contains("In Library") == true)
        XCTAssertFalse((unowned.value as? String)?.contains("Available with") == true)
        attachScreenshot(of: app, named: "GFN unowned store footer with overflow")

        XCUIRemote.shared.press(.left)
        XCTAssertTrue(waitForFocus(strategy))
        XCTAssertFalse(unowned.hasFocus)
        attachScreenshot(of: app, named: "GFN unowned store footer hidden after focus moves")
    }

    @MainActor
    func testGeForceNowUnownedGameOffersOwnershipConfirmationAndStoreQR() {
        let app = makeApp()
        app.launch()

        let store = app.buttons["Store"]
        XCTAssertTrue(store.waitForExistence(timeout: 8))
        selectTab(store, movingRight: 2)
        XCTAssertTrue(element("store-screen", in: app).waitForExistence(timeout: 3))
        XCUIRemote.shared.press(.down)
        XCUIRemote.shared.press(.down)

        let unowned = app.buttons["Fixture Unowned"]
        XCTAssertTrue(unowned.waitForExistence(timeout: 3))
        let gridWidth = unowned.frame.width
        focusAndSelect(unowned, directions: [.down, .right, .left], pressesPerDirection: 12)
        let carouselUnowned = focusedButton(labeled: "Fixture Unowned", in: app)
        let carouselReady = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                carouselUnowned.exists && carouselUnowned.frame.width > gridWidth * 2
            },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [carouselReady], timeout: 3), .completed)
        XCUIRemote.shared.press(.select)

        let markAsOwned = app.buttons["game-mark-as-owned"]
        XCTAssertTrue(markAsOwned.waitForExistence(timeout: 3))
        XCTAssertTrue(markAsOwned.isEnabled)
        XCTAssertFalse(app.buttons["Play"].exists)
        XCTAssertTrue(app.buttons["Steam"].exists)
        XCTAssertTrue(app.buttons["Xbox"].exists)
        attachScreenshot(of: app, named: "GFN unowned game ownership and store actions")

        focusAndSelect(markAsOwned, directions: [.down, .up, .left, .right], pressesPerDirection: 6)
        let confirmation = app.alerts.firstMatch
        XCTAssertTrue(confirmation.waitForExistence(timeout: 3))
        XCTAssertTrue(confirmation.staticTexts.containing(NSPredicate(
            format: "label CONTAINS %@", "does not purchase a game license"
        )).firstMatch.exists)
        focusAndSelect(
            focusedButton(labeled: "Cancel", in: app),
            directions: [.left, .right],
            pressesPerDirection: 3
        )
        XCTAssertTrue(waitForFocus(markAsOwned))
        XCTAssertFalse(app.buttons["Play"].exists)

        let viewInStore = app.buttons["game-view-in-store"]
        focusAndSelect(viewInStore, directions: [.down, .right, .left, .up], pressesPerDirection: 6)
        XCTAssertTrue(element("game-store-qr", in: app).waitForExistence(timeout: 3))
        XCTAssertEqual(
            element("game-store-qr.code", in: app).value as? String,
            "https://store.example.invalid/game"
        )
        attachScreenshot(of: app, named: "GFN game store QR and phone instructions")
        focusAndSelect(
            app.buttons["game-store-qr.close"],
            directions: [.down, .up],
            pressesPerDirection: 3
        )
        XCTAssertTrue(viewInStore.waitForExistence(timeout: 3))
        XCTAssertTrue(waitForFocus(viewInStore))
        XCTAssertTrue(markAsOwned.isEnabled)
    }

    @MainActor
    func testGeForceNowSubscriptionLabelsFollowSelectedStore() {
        let app = makeApp()
        app.launch()

        let library = app.buttons["Library"]
        XCTAssertTrue(library.waitForExistence(timeout: 8))
        selectTab(library, movingRight: 1)
        let racer = app.buttons["Fixture Racer"]
        XCTAssertTrue(racer.waitForExistence(timeout: 3))
        XCTAssertTrue((racer.value as? String)?.contains("Available with Xbox Game Pass") == true)
        attachScreenshot(of: app, named: "GFN subscription footer hidden")
        XCUIRemote.shared.press(.down)
        XCUIRemote.shared.press(.down)
        focusAndSelect(app.buttons["catalog-filter-button"], directions: [.right, .left], pressesPerDirection: 4)
        let gamePass = filterOptionButton(labeled: "Xbox Game Pass", in: app)
        XCTAssertTrue(gamePass.waitForExistence(timeout: 3))
        focus(labelContaining: "Subscriptions", in: app, directions: [.down], pressesPerDirection: 10)
        XCUIRemote.shared.press(.down)
        let focusedSubscription = app.buttons.matching(NSPredicate(
            format: "hasFocus == true AND (label BEGINSWITH %@ OR label BEGINSWITH %@ OR label BEGINSWITH %@)",
            "Xbox Game Pass", "Ubisoft+ Premium", "Ubisoft+ Classics"
        )).firstMatch
        XCTAssertTrue(focusedSubscription.waitForExistence(timeout: 3))
        focusAndSelect(gamePass, directions: [.left], pressesPerDirection: 2)
        XCUIRemote.shared.press(.right)
        attachScreenshot(of: app, named: "GFN subscription filters")
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(racer.waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Fixture Strategy"].exists)
        let gridWidth = racer.frame.width
        focus(racer, directions: [.down, .left, .right], pressesPerDirection: 12)
        attachScreenshot(of: app, named: "GFN subscription footer focused")
        XCUIRemote.shared.press(.up)
        let footerUnfocused = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "hasFocus == false"),
            object: racer
        )
        XCTAssertEqual(XCTWaiter.wait(for: [footerUnfocused], timeout: 3), .completed)
        XCTAssertTrue((racer.value as? String)?.contains("Available with Xbox Game Pass") == true)
        attachScreenshot(of: app, named: "GFN subscription footer hidden after focus moves")
        focusAndSelect(racer, directions: [.down, .left, .right], pressesPerDirection: 12)
        let carouselRacer = focusedButton(labeled: "Fixture Racer", in: app)
        let carouselReady = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                carouselRacer.exists && carouselRacer.frame.width > gridWidth * 2
            },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [carouselReady], timeout: 3), .completed)
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.buttons["Play"].waitForExistence(timeout: 3))
        if app.buttons["Check availability"].hasFocus {
            XCUIRemote.shared.press(.down)
        }
        focus(app.buttons["Play"], directions: [.left, .up, .down], pressesPerDirection: 2)
        XCTAssertFalse(element("game-subscriptions-fixture-racer-steam", in: app).exists)
        XCTAssertFalse(element("game-subscriptions-fixture-racer-ubisoft", in: app).exists)

        let ubisoft = app.buttons["Ubisoft Connect"]
        XCTAssertTrue(ubisoft.waitForExistence(timeout: 3))
        // The store picker aligns with the secondary action row below Play.
        focus(app.buttons["game-connected-stores"], directions: [.down], pressesPerDirection: 1)
        focus(app.buttons["Steam"], directions: [.right], pressesPerDirection: 2)
        focus(ubisoft, directions: [.down], pressesPerDirection: 1)
        attachScreenshot(of: app, named: "GFN unselected store focus contrast")
        XCUIRemote.shared.press(.select)
        let labels = element("game-subscriptions-fixture-racer-ubisoft", in: app)
        XCTAssertTrue(labels.waitForExistence(timeout: 3))
        XCTAssertTrue(labels.label.contains("Available with Xbox Game Pass, Ubisoft+ Premium, Ubisoft+ Classics"))
        attachScreenshot(of: app, named: "GFN subscriptions for selected store")

        XCUIRemote.shared.press(.up)
        XCUIRemote.shared.press(.select)
        let steamSelected = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "selected == true"),
            object: app.buttons["Steam"]
        )
        XCTAssertEqual(XCTWaiter.wait(for: [steamSelected], timeout: 3), .completed)
        XCTAssertFalse(labels.exists)

        app.terminate()
        let frenchApp = makeApp(language: "fr", localeIdentifier: "fr_FR")
        frenchApp.launch()
        let store = frenchApp.buttons["Boutique"]
        XCTAssertTrue(store.waitForExistence(timeout: 8))
        selectTab(store, movingRight: 2)
        let frenchRacer = frenchApp.buttons["Fixture Racer"]
        XCTAssertTrue(frenchRacer.waitForExistence(timeout: 3))
        XCTAssertTrue((frenchRacer.value as? String)?.contains("Dans la bibliothèque") == true)
        attachScreenshot(of: frenchApp, named: "GFN library badge French")
    }

    @MainActor
    func testGeForceNowLibraryCarouselNavigatesCollapsesAndRestoresFocus() {
        let app = makeApp()
        app.launch()

        let library = app.buttons["Library"]
        XCTAssertTrue(library.waitForExistence(timeout: 8))
        selectTab(library, movingRight: 1)
        XCTAssertTrue(
            element("library-screen", in: app)
                .waitForExistence(timeout: 3)
        )

        let racer = app.buttons["Fixture Racer"]
        let strategy = app.buttons["Fixture Strategy"]
        XCTAssertTrue(racer.waitForExistence(timeout: 3))
        XCTAssertTrue(strategy.waitForExistence(timeout: 3))
        let strategyGridFrame = strategy.frame

        focusAndSelect(
            racer,
            directions: [.down, .left, .right],
            pressesPerDirection: 12
        )
        XCTAssertTrue(
            focusedButton(labeled: "Fixture Racer", in: app)
                .waitForExistence(timeout: 3)
        )

        XCUIRemote.shared.press(.right)
        let carouselStrategy = focusedButton(
            labeled: "Fixture Strategy",
            in: app
        )
        XCTAssertTrue(carouselStrategy.waitForExistence(timeout: 3))
        XCTAssertGreaterThan(
            carouselStrategy.frame.width,
            strategyGridFrame.width * 2
        )

        XCUIRemote.shared.press(.select)
        let play = app.buttons["Play"]
        XCTAssertTrue(play.waitForExistence(timeout: 3))
        // Offline fixtures can initially focus the metadata retry button above the action row.
        focus(play, directions: [.down, .left], pressesPerDirection: 1)

        XCUIRemote.shared.press(.menu)
        let collapsedStrategy = focusedButton(
            labeled: "Fixture Strategy",
            in: app
        )
        XCTAssertTrue(collapsedStrategy.waitForExistence(timeout: 3))
        let collapsedStrategyFrame = collapsedStrategy.frame
        XCTAssertGreaterThan(
            collapsedStrategyFrame.width,
            strategyGridFrame.width * 2
        )

        XCUIRemote.shared.press(.menu)
        let restoredStrategy = focusedButton(
            labeled: "Fixture Strategy",
            in: app
        )
        XCTAssertTrue(restoredStrategy.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(
            restoredStrategy.frame.width,
            strategyGridFrame.width
        )
        XCTAssertLessThan(
            restoredStrategy.frame.width,
            collapsedStrategyFrame.width
        )
        XCTAssertEqual(
            restoredStrategy.frame.midX,
            strategyGridFrame.midX,
            accuracy: 1
        )
    }

    @MainActor
    func testSettingsSurfaceOpensFromMainNavigation() {
        let app = makeApp()
        app.launch()

        openSettings(in: app)
        XCTAssertTrue(element("settings-screen", in: app).waitForExistence(timeout: 3))
    }

    @MainActor
    func testGFNNetworkTestShowsProbedEndpoint() {
        assertGFNNetworkTest(
            in: makeApp(),
            endpointName: "Germany",
            host: "fixture-de.example.com",
            screenshotName: "GFN Test Network - detected region"
        )
        assertGFNNetworkTest(
            in: makeApp(extraArguments: ["--cloudnow-ui-network-test-unmatched-region"]),
            endpointName: "Default service endpoint",
            host: "default-service.gfn.example.invalid",
            screenshotName: "GFN Test Network - default endpoint"
        )
    }

    @MainActor
    func testStoreConnectionsShowCapabilitiesAndCancelAuthorization() {
        let app = makeApp()
        app.launch()
        openStoreConnections(in: app)

        XCTAssertTrue(app.buttons["store-connections.resync.STEAM"].exists)
        XCTAssertTrue(app.buttons["store-connections.disconnect.STEAM"].exists)
        XCTAssertTrue(element("store-connections.status.STEAM", in: app).label.contains("Fixture Steam"))

        let connect = app.buttons["store-connections.connect.UBISOFT"]
        let connectRow = storeConnectionRow("store-connections.connect.UBISOFT", in: app)
        focusAndSelect(connectRow, directions: [.down], pressesPerDirection: 20)
        XCTAssertTrue(element("store-device-code-login", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(element("store-device-code-login.qr", in: app).exists)
        XCTAssertEqual(
            element("store-device-code-login.qr", in: app).value as? String,
            "https://example.invalid/activate?user_code=STORE123"
        )
        attachScreenshot(of: app, named: "GFN store connection phone sign-in")

        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(element("settings.store-connections.page", in: app).waitForExistence(timeout: 5))
        XCTAssertFalse(element("store-device-code-login.qr", in: app).exists)
        XCTAssertTrue(connect.isEnabled)
        XCTAssertFalse(app.buttons["store-connections.disconnect.UBISOFT"].exists)

        focusAndSelect(connectRow, directions: [.down, .up], pressesPerDirection: 12)
        let cancel = app.buttons["store-device-code-login.cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        focusAndSelect(cancel, directions: [.down], pressesPerDirection: 5)
        XCTAssertTrue(element("settings.store-connections.page", in: app).waitForExistence(timeout: 5))
        XCTAssertFalse(element("store-device-code-login.qr", in: app).exists)
        XCTAssertTrue(waitForFocus(connectRow))
        XCTAssertTrue(app.buttons["store-connections.disconnect.EPIC"].isEnabled)
        XCTAssertTrue(app.buttons["store-connections.connect.XBOX"].isEnabled)

        focusAndSelect(
            storeConnectionRow("store-connections.disconnect.EPIC", in: app),
            directions: [.down],
            pressesPerDirection: 4
        )
        let epicAlert = app.alerts.firstMatch
        XCTAssertTrue(epicAlert.waitForExistence(timeout: 3))
        XCTAssertEqual(epicAlert.label, "Disconnect Epic Games?")
        focusAndSelect(
            epicAlert.buttons.matching(identifier: "Cancel").firstMatch,
            directions: [.down, .up],
            pressesPerDirection: 3
        )
        XCTAssertFalse(app.buttons["store-connections.resync.EPIC"].exists)

        let reconnect = app.buttons["store-connections.connect.XBOX"]
        focus(
            labelContaining: "Reconnect",
            in: app,
            directions: [.down],
            pressesPerDirection: 12
        )
        XCTAssertTrue(reconnect.label.contains("Reconnect"))
        XCTAssertFalse(app.buttons["store-connections.resync.XBOX"].exists)

        let ea = element("store-connections.status.EA", in: app)
        focus(storeConnectionRow("store-connections.disconnect.XBOX", in: app), directions: [.down], pressesPerDirection: 4)
        XCTAssertTrue(ea.label.contains("Sign in when launching a game."))
        XCTAssertTrue(ea.isHittable)
        XCTAssertFalse(app.buttons["store-connections.connect.EA"].exists)
        XCTAssertFalse(app.buttons["store-connections.resync.EA"].exists)
        attachScreenshot(of: app, named: "GFN store connections and unsupported store guidance")
    }

    @MainActor
    func testStoreConnectionsUpReturnsToTopNavigation() {
        let app = makeApp()
        app.launch()
        openStoreConnections(in: app)

        let refresh = app.buttons["store-connections.refresh"]
        let refreshEnabled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "enabled == true"),
            object: refresh
        )
        XCTAssertEqual(XCTWaiter.wait(for: [refreshEnabled], timeout: 5), .completed)
        focus(
            storeConnectionRow("store-connections.disconnect.XBOX", in: app),
            directions: [.down],
            pressesPerDirection: 20
        )
        let refreshRow = storeConnectionRow("store-connections.refresh", in: app)
        focus(refreshRow, directions: [.up], pressesPerDirection: 20)

        XCUIRemote.shared.press(.up)
        // Native directional focus can choose either top control across tvOS versions.
        XCTAssertTrue(waitForFocusLoss(refreshRow, timeout: 3))
        let settings = app.tabBars.buttons["Settings"]
        let settingsFocused = waitForFocus(settings)
        let topControl = settingsFocused ? settings : app.buttons["provider-switcher"]
        let topNavigationVisible = XCTNSPredicateExpectation(
            predicate: NSPredicate { object, _ in
                guard let control = object as? XCUIElement else { return false }
                return control.exists && control.frame.minY > 1
            },
            object: topControl
        )
        XCTAssertEqual(XCTWaiter.wait(for: [topNavigationVisible], timeout: 3), .completed)
        if !settingsFocused {
            // Native Menu does not reliably expose hasFocus; opening it proves focus.
            XCUIRemote.shared.press(.select)
            XCTAssertTrue(
                element("provider-option.xbox-cloud-gaming", in: app)
                    .waitForExistence(timeout: 3)
            )
            XCUIRemote.shared.press(.menu)
        }
        attachScreenshot(of: app, named: "Connected Stores - Up returns to top navigation")

        XCUIRemote.shared.press(.down)
        XCTAssertTrue(element("settings.store-connections.page", in: app).exists)
        XCTAssertTrue(waitForFocus(refreshRow))
    }

    @MainActor
    func testStoreDisconnectRequiresConfirmationAndCancelKeepsConnection() {
        let app = makeApp()
        app.launch()
        openStoreConnections(in: app)

        let disconnect = app.buttons["store-connections.disconnect.STEAM"]
        focusAndSelect(
            storeConnectionRow("store-connections.disconnect.STEAM", in: app),
            directions: [.down],
            pressesPerDirection: 12
        )
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 3))
        XCTAssertEqual(alert.label, "Disconnect Steam?")
        let cancel = alert.buttons.matching(identifier: "Cancel").firstMatch
        focusAndSelect(cancel, directions: [.down, .up], pressesPerDirection: 3)

        XCTAssertTrue(element("settings.store-connections.page", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(disconnect.exists)
        XCTAssertTrue(app.buttons["store-connections.resync.STEAM"].isEnabled)
        XCTAssertFalse(app.buttons["store-connections.connect.STEAM"].exists)
        attachScreenshot(of: app, named: "GFN connected store library sync")
    }

    @MainActor
    func testCodecSelectionPageCommitsAndRestoresSelectedValue() {
        let app = makeApp()
        app.launch()

        openSettings(in: app)
        let codec = element("settings.stream-quality.codec", in: app)
        XCTAssertTrue(codec.waitForExistence(timeout: 3))
        XCTAssertEqual(codec.value as? String, "Automatic")

        let focusedCodec = focusedElement(labeled: "Codec", in: app)
        for _ in 0 ..< 30 {
            if focusedCodec.exists {
                break
            }
            XCUIRemote.shared.press(.down)
        }
        XCTAssertTrue(focusedCodec.waitForExistence(timeout: 3))
        XCUIRemote.shared.press(.select)

        let page = element("settings.stream-quality.codec.page", in: app)
        XCTAssertTrue(page.waitForExistence(timeout: 3))
        let automatic = element(
            "settings.stream-quality.codec.option.automatic",
            in: app
        )
        XCTAssertTrue(automatic.waitForExistence(timeout: 3))
        XCTAssertTrue(automatic.isSelected)

        let h264 = element(
            "settings.stream-quality.codec.option.H264",
            in: app
        )
        // Clamp at AV1 before selecting H264; Form focus queries can be stale on CI.
        for _ in 0 ..< 4 {
            XCUIRemote.shared.press(.down)
        }
        for _ in 0 ..< 2 {
            XCUIRemote.shared.press(.up)
        }
        XCUIRemote.shared.press(.select)

        let pageDismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: page
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [pageDismissed], timeout: 3),
            .completed
        )
        XCTAssertTrue(
            waitForAccessibilityText("H264", in: codec),
            "Expected remote navigation to commit H264"
        )

        XCTAssertTrue(focusedCodec.waitForExistence(timeout: 3))
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(page.waitForExistence(timeout: 3))
        XCTAssertTrue(h264.waitForExistence(timeout: 3))
        XCTAssertTrue(h264.isSelected)
        XCTAssertFalse(automatic.isSelected)
    }

    @MainActor
    func testChromaSamplingSelectionCommitsAndRestoresSelectedValue() {
        let app = makeApp()
        app.launch()
        openSettings(in: app)

        let chroma = element("settings.stream-quality.chroma-sampling", in: app)
        XCTAssertTrue(chroma.waitForExistence(timeout: 3))
        XCTAssertTrue(waitForAccessibilityText("4:4:4", in: chroma))
        let focusedChroma = focusedElement(labeled: "Chroma Sampling", in: app)
        for _ in 0 ..< 30 {
            if focusedChroma.exists {
                break
            }
            XCUIRemote.shared.press(.down)
        }
        XCTAssertTrue(focusedChroma.waitForExistence(timeout: 3))
        XCUIRemote.shared.press(.select)

        let page = element("settings.stream-quality.chroma-sampling.page", in: app)
        XCTAssertTrue(page.waitForExistence(timeout: 3))
        let yuv420Identifier = "settings.stream-quality.chroma-sampling.option.4:2:0"
        let yuv444Identifier = "settings.stream-quality.chroma-sampling.option.4:4:4"
        let yuv420 = app.buttons[yuv420Identifier]
        let yuv444 = app.buttons[yuv444Identifier]
        let yuv420Row = app.cells.containing(.button, identifier: yuv420Identifier).firstMatch
        let yuv444Row = app.cells.containing(.button, identifier: yuv444Identifier).firstMatch
        XCTAssertTrue(yuv444.waitForExistence(timeout: 3))
        XCTAssertTrue(yuv444.isSelected)
        attachScreenshot(of: app, named: "gfn-chroma-sampling-4-4-4-settings")
        // Verify the option's native Form cell owns focus before sending Select.
        focusAndSelect(yuv420Row, directions: [.up, .down], pressesPerDirection: 3)
        XCTAssertTrue(page.waitForNonExistence(timeout: 8))
        XCTAssertTrue(waitForAccessibilityText("4:2:0", in: chroma))

        XCTAssertTrue(focusedChroma.waitForExistence(timeout: 3))
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(page.waitForExistence(timeout: 3))
        XCTAssertTrue(yuv420.isSelected)
        XCTAssertFalse(yuv444.isSelected)

        focus(yuv444Row, directions: [.down, .up], pressesPerDirection: 3)
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(page.waitForNonExistence(timeout: 8))
        XCTAssertTrue(focusedChroma.waitForExistence(timeout: 3))
        XCTAssertTrue(waitForAccessibilityText("4:2:0", in: chroma))
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(page.waitForExistence(timeout: 3))
        XCTAssertTrue(yuv420.isSelected)
        focusAndSelect(yuv444Row, directions: [.down, .up], pressesPerDirection: 3)
        XCTAssertTrue(page.waitForNonExistence(timeout: 8))
        XCTAssertTrue(waitForAccessibilityText("4:4:4", in: chroma))
    }

    @MainActor
    func testAdaptiveFramePacingIsOptionalAndCanBeToggled() {
        let app = makeApp()
        app.launch()
        openSettings(in: app)

        let identifier = "settings.stream-quality.adaptive-frame-pacing"
        let pacing = app.switches[identifier]
        // Native tvOS Form cells own focus; the switch is an accessibility child.
        let row = app.cells.containing(.switch, identifier: identifier).firstMatch
        focus(
            row,
            directions: [.down],
            pressesPerDirection: 40
        )
        XCTAssertTrue(pacing.waitForExistence(timeout: 3))
        XCTAssertEqual(pacing.value as? String, "0")

        assertToggleChange(pacing, focusedRow: row, to: "1", in: app)
        attachScreenshot(of: app, named: "Adaptive Frame Pacing enabled")

        focus(row, directions: [.up, .down], pressesPerDirection: 40)
        assertToggleChange(pacing, focusedRow: row, to: "0", in: app)
    }

    @MainActor
    func testXboxAdaptiveFramePacingIsOptionalAndCanBeToggled() {
        let app = makeApp(extraArguments: [
            "--cloudnow-ui-service-chooser",
            "--cloudnow-ui-xbox-configured",
        ])
        app.launch()
        openConfiguredXboxSettings(in: app)

        let identifier = "xbox.settings.stream-quality.adaptive-frame-pacing"
        let pacing = app.switches[identifier]
        let row = app.cells.containing(.switch, identifier: identifier).firstMatch
        focus(
            row,
            directions: [.down],
            pressesPerDirection: 20
        )
        XCTAssertTrue(pacing.waitForExistence(timeout: 3))
        XCTAssertEqual(pacing.value as? String, "0")

        assertToggleChange(pacing, focusedRow: row, to: "1", in: app)
        attachScreenshot(of: app, named: "Xbox Adaptive Frame Pacing enabled")

        focus(row, directions: [.up, .down], pressesPerDirection: 20)
        assertToggleChange(pacing, focusedRow: row, to: "0", in: app)
    }

    @MainActor
    func testSurround71SelectionCommitsAndRestoresSelectedValue() {
        let app = makeApp()
        app.launch()
        openSettings(in: app)

        let audio = element("settings.stream-quality.audio-format", in: app)
        XCTAssertTrue(audio.waitForExistence(timeout: 3))
        let focusedAudio = focusedElement(labeled: "Audio Format", in: app)
        for _ in 0 ..< 30 {
            if focusedAudio.exists {
                break
            }
            XCUIRemote.shared.press(.down)
        }
        XCTAssertTrue(focusedAudio.waitForExistence(timeout: 3))
        XCUIRemote.shared.press(.select)

        let page = element("settings.stream-quality.audio-format.page", in: app)
        XCTAssertTrue(page.waitForExistence(timeout: 3))
        let surround71 = element("settings.stream-quality.audio-format.option.surround71", in: app)
        XCTAssertTrue(surround71.waitForExistence(timeout: 3))
        // Clamp to the final option, avoiding stale Form focus queries on CI.
        for _ in 0 ..< 5 {
            XCUIRemote.shared.press(.down)
        }
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(waitForAccessibilityText("7.1 Surround", in: audio))

        XCTAssertTrue(focusedAudio.waitForExistence(timeout: 3))
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(page.waitForExistence(timeout: 3))
        XCTAssertTrue(surround71.isSelected)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "gfn-surround-7-1-settings"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        for _ in 0 ..< 3 {
            XCUIRemote.shared.press(.up)
        }
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(waitForAccessibilityText("Automatic", in: audio))
    }

    @MainActor
    func testUnavailableGFNResolutionExplainsWhyWithoutChangingSelection() {
        let app = makeApp(extraArguments: [
            "--cloudnow-ui-gfn-free-membership",
        ])
        app.launch()

        openSettings(in: app)
        let resolution = element("settings.stream-quality.resolution", in: app)
        XCTAssertTrue(resolution.waitForExistence(timeout: 3))
        XCTAssertTrue(waitForAccessibilityText("1920x1080", in: resolution))

        let focusedResolution = focusedElement(labeled: "Resolution", in: app)
        for _ in 0 ..< 30 {
            if focusedResolution.exists {
                break
            }
            XCUIRemote.shared.press(.down)
        }
        XCTAssertTrue(focusedResolution.waitForExistence(timeout: 3))
        XCUIRemote.shared.press(.select)

        let page = element("settings.stream-quality.resolution.page", in: app)
        let fullHD = element(
            "settings.stream-quality.resolution.option.1920x1080",
            in: app
        )
        let fourK = element(
            "settings.stream-quality.resolution.option.3840x2160",
            in: app
        )
        XCTAssertTrue(page.waitForExistence(timeout: 3))
        XCTAssertTrue(fullHD.waitForExistence(timeout: 3))
        XCTAssertTrue(fullHD.isSelected)

        let focusedFourK = focusedElement(containing: "3840x2160", in: app)
        for _ in 0 ..< 5 {
            if focusedFourK.exists {
                break
            }
            XCUIRemote.shared.press(.down)
        }
        XCTAssertTrue(focusedFourK.waitForExistence(timeout: 3))
        XCTAssertTrue(fourK.waitForExistence(timeout: 3))
        XCTAssertFalse(fourK.isSelected)
        XCTAssertTrue(fourK.isEnabled)
        XCUIRemote.shared.press(.select)

        let reason = "3840x2160 is not included with your Free membership. "
            + "Choose another resolution or upgrade your membership."
        let reasonText = app.staticTexts[reason]
        XCTAssertTrue(reasonText.waitForExistence(timeout: 3))

        let ok = app.buttons["OK"]
        XCTAssertTrue(ok.waitForExistence(timeout: 3))
        XCUIRemote.shared.press(.select)

        XCTAssertTrue(page.waitForExistence(timeout: 3))
        XCTAssertTrue(fullHD.waitForExistence(timeout: 3))
        XCTAssertTrue(fourK.waitForExistence(timeout: 3))
        XCTAssertTrue(fullHD.isSelected)
        XCTAssertFalse(fourK.isSelected)
        XCTAssertTrue(focusedFourK.waitForExistence(timeout: 3))

        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(waitForAccessibilityText("1920x1080", in: resolution))
    }

    @MainActor
    func testSelectionPageTitleScrollsWithItsOptions() {
        let app = makeApp()
        app.launch()

        openSettings(in: app)
        let gameLanguage = element(
            "settings.stream-quality.game-language",
            in: app
        )
        XCTAssertTrue(gameLanguage.waitForExistence(timeout: 3))
        let focusedGameLanguage = focusedElement(
            labeled: "Game Language",
            in: app
        )
        for _ in 0 ..< 30 {
            if focusedGameLanguage.exists {
                break
            }
            XCUIRemote.shared.press(.down)
        }
        XCTAssertTrue(focusedGameLanguage.waitForExistence(timeout: 3))
        XCUIRemote.shared.press(.select)

        let page = element(
            "settings.stream-quality.game-language.page",
            in: app
        )
        let title = element(
            "settings.stream-quality.game-language.title",
            in: app
        )
        let bottomOption = element(
            "settings.stream-quality.game-language.option.uk_UA",
            in: app
        )
        XCTAssertTrue(page.waitForExistence(timeout: 3))
        XCTAssertTrue(title.waitForExistence(timeout: 3))
        let window = app.windows.firstMatch
        XCTAssertGreaterThan(visibleFraction(of: title, inside: window.frame), 0.9)

        let focusedBottomOption = focusedElement(containing: "Ukrainian", in: app)
        for _ in 0 ..< 40 {
            if focusedBottomOption.exists {
                break
            }
            XCUIRemote.shared.press(.down)
        }
        XCTAssertTrue(focusedBottomOption.waitForExistence(timeout: 3))
        XCTAssertTrue(page.exists)
        XCTAssertGreaterThan(
            visibleFraction(of: bottomOption, inside: window.frame),
            0.9
        )

        let titleScrolledOffscreen = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                self.visibleFraction(of: title, inside: window.frame) == 0
            },
            object: title
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [titleScrolledOffscreen], timeout: 3),
            .completed
        )
        attachScreenshot(of: app, named: "Settings title scrolls with options")
    }

    @MainActor
    func testServerLocationDrillsIntoServerBrowser() {
        let app = makeApp()
        app.launch()

        openSettings(in: app)
        let serverLocation = element("settings.server-location", in: app)
        XCTAssertTrue(serverLocation.waitForExistence(timeout: 3))
        let focusedServerLocation = focusedElement(
            containing: "Server location",
            in: app
        )
        for _ in 0 ..< 40 {
            if focusedServerLocation.exists {
                break
            }
            XCUIRemote.shared.press(.down)
        }
        XCTAssertTrue(focusedServerLocation.waitForExistence(timeout: 3))
        XCUIRemote.shared.press(.select)

        let rootPage = element("settings.server-location.page", in: app)
        XCTAssertTrue(rootPage.waitForExistence(timeout: 3))
        let region = element("settings.server-location.region", in: app)
        XCTAssertTrue(region.waitForExistence(timeout: 3))
        let focusedRegion = focusedElement(labeled: "Region", in: app)
        for _ in 0 ..< 3 {
            if focusedRegion.exists {
                break
            }
            XCUIRemote.shared.press(.down)
        }
        XCTAssertTrue(focusedRegion.waitForExistence(timeout: 3))
        XCUIRemote.shared.press(.select)

        let regionPage = element("settings.server-location.region.page", in: app)
        let fixtureRegion = element(
            "settings.server-location.region.Germany",
            in: app
        )
        XCTAssertTrue(regionPage.waitForExistence(timeout: 3))
        XCTAssertTrue(fixtureRegion.waitForExistence(timeout: 3))
        XCTAssertTrue(
            focusedElement(labeled: "Germany", in: app)
                .waitForExistence(timeout: 3)
        )

        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(rootPage.waitForExistence(timeout: 3))
        let servers = element("settings.server-location.servers", in: app)
        XCTAssertTrue(servers.waitForExistence(timeout: 3))
        let focusedServers = focusedElement(labeled: "Servers", in: app)
        for _ in 0 ..< 3 {
            if focusedServers.exists {
                break
            }
            XCUIRemote.shared.press(.down)
        }
        XCTAssertTrue(focusedServers.waitForExistence(timeout: 3))
        XCUIRemote.shared.press(.select)

        let serversPage = element(
            "settings.server-location.servers.page",
            in: app
        )
        let country = element("settings.server-location.country.DE", in: app)
        XCTAssertTrue(serversPage.waitForExistence(timeout: 3))
        XCTAssertTrue(country.waitForExistence(timeout: 3))
        XCTAssertTrue(
            focusedElement(labeled: "Germany", in: app)
                .waitForExistence(timeout: 3)
        )
        XCUIRemote.shared.press(.select)

        let countryPage = element(
            "settings.server-location.country.page",
            in: app
        )
        let city = element(
            "settings.server-location.city.DE.Frankfurt",
            in: app
        )
        XCTAssertTrue(countryPage.waitForExistence(timeout: 3))
        XCTAssertTrue(city.waitForExistence(timeout: 3))
        XCTAssertTrue(
            focusedElement(labeled: "Frankfurt", in: app)
                .waitForExistence(timeout: 3)
        )
        XCUIRemote.shared.press(.select)

        let cityPage = element("settings.server-location.city.page", in: app)
        let zone = element(
            "settings.server-location.zone.NP-FIXTURE-DE-FRK-1",
            in: app
        )
        XCTAssertTrue(cityPage.waitForExistence(timeout: 3))
        XCTAssertTrue(zone.waitForExistence(timeout: 3))
        XCTAssertTrue(
            focusedElement(containing: "NP-FIXTURE-DE-FRK-1", in: app)
                .waitForExistence(timeout: 3)
        )
        XCUIRemote.shared.press(.select)

        let cityPageDismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: cityPage
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [cityPageDismissed], timeout: 3),
            .completed
        )
        XCTAssertTrue(
            waitForAccessibilityText(
                "NP-FIXTURE-DE-FRK-1",
                in: serverLocation
            )
        )

        XCTAssertTrue(focusedServerLocation.waitForExistence(timeout: 3))
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(rootPage.waitForExistence(timeout: 3))
        XCTAssertTrue(focusedServers.waitForExistence(timeout: 3))
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(serversPage.waitForExistence(timeout: 3))
        XCTAssertTrue(
            focusedElement(labeled: "Germany", in: app)
                .waitForExistence(timeout: 3)
        )
        XCTAssertTrue(country.isSelected)
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(countryPage.waitForExistence(timeout: 3))
        XCTAssertTrue(
            focusedElement(labeled: "Frankfurt", in: app)
                .waitForExistence(timeout: 3)
        )
        XCTAssertTrue(city.isSelected)
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(cityPage.waitForExistence(timeout: 3))
        XCTAssertTrue(
            focusedElement(containing: "NP-FIXTURE-DE-FRK-1", in: app)
                .waitForExistence(timeout: 3)
        )
        XCTAssertTrue(zone.isSelected)
        attachScreenshot(of: app, named: "Server browser drill-down")
    }

    @MainActor
    func testStreamQualityUsesCloudNowRowsInBothModes() {
        let geForceNowApp = makeApp()
        geForceNowApp.launch()
        openSettings(in: geForceNowApp)
        let geForceNowResolution = element(
            "settings.stream-quality.resolution",
            in: geForceNowApp
        )
        let geForceNowCodec = element(
            "settings.stream-quality.codec",
            in: geForceNowApp
        )
        let geForceNowLanguage = element(
            "settings.stream-quality.game-language",
            in: geForceNowApp
        )
        XCTAssertTrue(geForceNowResolution.waitForExistence(timeout: 3))
        XCTAssertTrue(geForceNowResolution.isEnabled)
        XCTAssertTrue(geForceNowCodec.waitForExistence(timeout: 3))
        XCTAssertTrue(geForceNowCodec.isEnabled)
        XCTAssertTrue(geForceNowLanguage.waitForExistence(timeout: 3))
        XCTAssertTrue(geForceNowLanguage.isEnabled)
        geForceNowApp.terminate()

        let xboxApp = makeApp(extraArguments: [
            "--cloudnow-ui-service-chooser",
            "--cloudnow-ui-xbox-configured",
        ])
        xboxApp.launch()
        let xboxChoice = xboxApp.buttons["Xbox Cloud Gaming"]
        XCTAssertTrue(xboxChoice.waitForExistence(timeout: 8))
        XCUIRemote.shared.press(.right)
        XCTAssertTrue(waitForFocus(xboxChoice))
        XCUIRemote.shared.press(.select)

        let xboxSettings = xboxApp.buttons["Settings"]
        XCTAssertTrue(xboxSettings.waitForExistence(timeout: 5))
        selectTab(xboxSettings, movingRight: 3)
        let xboxLanguage = element(
            "settings.stream-quality.game-language",
            in: xboxApp
        )
        XCTAssertTrue(xboxLanguage.waitForExistence(timeout: 3))
        XCTAssertTrue(xboxLanguage.isEnabled)
        let xboxResolution = element(
            "settings.stream-quality.resolution",
            in: xboxApp
        )
        XCTAssertTrue(xboxResolution.waitForExistence(timeout: 3))
        XCTAssertTrue(xboxResolution.isEnabled)
        XCTAssertEqual(xboxResolution.value as? String, "Automatic")
        XCTAssertFalse(
            element("settings.stream-quality.frame-rate", in: xboxApp).exists
        )
        XCTAssertFalse(
            element("settings.stream-quality.codec", in: xboxApp).exists
        )
        XCTAssertFalse(xboxApp.buttons["Frame Rate"].exists)
        XCTAssertFalse(xboxApp.buttons["Codec"].exists)
        XCTAssertFalse(xboxApp.buttons["Color Mode"].exists)
        XCTAssertFalse(xboxApp.buttons["Audio Format"].exists)
        XCTAssertFalse(xboxApp.buttons["Max Bitrate"].exists)

        XCTAssertFalse(
            xboxApp.cells
                .matching(NSPredicate(format: "label == %@", "Standard"))
                .firstMatch.exists
        )
        XCTAssertFalse(
            xboxApp.cells
                .matching(NSPredicate(format: "label == %@", "Game Pass Ultimate"))
                .firstMatch.exists
        )
    }

    @MainActor
    func testXboxRequestedVersusDeliveredQualityHUD() {
        let app = makeApp(extraArguments: [
            "--cloudnow-ui-xbox-quality-hud",
        ])
        app.launch()

        XCTAssertTrue(
            element("xbox-quality-hud-fixture", in: app)
                .waitForExistence(timeout: 8)
        )
        let deliveredResolution = app.descendants(matching: .any)
            .matching(NSPredicate(
                format: "label == %@ AND value == %@",
                "Resolution",
                "2560×1440"
            ))
            .firstMatch
        let requestedResolution = app.descendants(matching: .any)
            .matching(NSPredicate(
                format: "label == %@ AND value == %@",
                "Max Stream Quality",
                "1440p"
            ))
            .firstMatch
        XCTAssertTrue(deliveredResolution.waitForExistence(timeout: 3))
        XCTAssertTrue(requestedResolution.waitForExistence(timeout: 3))
        let videoFormat = app.descendants(matching: .any)
            .matching(NSPredicate(
                format: "label == %@ AND value == %@",
                "Format",
                "H264 · SDR 8-bit"
            ))
            .firstMatch
        XCTAssertTrue(videoFormat.exists)
        for label in ["Requested color", "Server dynamic range", "Decoded format", "Fallback"] {
            XCTAssertFalse(element(label, in: app).exists)
        }
    }

    @MainActor
    func testControllerSettingsUseTheSameCloudNowRowsInBothModes() {
        let geForceNowApp = makeApp()
        geForceNowApp.launch()
        openSettings(in: geForceNowApp)
        XCTAssertTrue(
            element("settings-screen", in: geForceNowApp)
                .waitForExistence(timeout: 3)
        )

        let geForceNowRumble = geForceNowApp.switches["settings.rumble-enabled"]
        let geForceNowIntensity = geForceNowApp.staticTexts["settings.rumble-intensity"]
        let geForceNowDeadzone = geForceNowApp.staticTexts["settings.controller-deadzone"]
        XCTAssertTrue(geForceNowRumble.waitForExistence(timeout: 3))
        XCTAssertTrue(geForceNowIntensity.waitForExistence(timeout: 3))
        XCTAssertTrue(geForceNowDeadzone.waitForExistence(timeout: 3))
        let rumbleLabel = geForceNowRumble.label
        XCTAssertTrue(geForceNowIntensity.label.hasSuffix("×"))
        XCTAssertTrue(geForceNowDeadzone.label.hasSuffix("%"))
        geForceNowApp.terminate()

        let xboxApp = makeApp(extraArguments: [
            "--cloudnow-ui-service-chooser",
            "--cloudnow-ui-xbox-configured",
        ])
        xboxApp.launch()
        let xboxChoice = xboxApp.buttons["Xbox Cloud Gaming"]
        XCTAssertTrue(xboxChoice.waitForExistence(timeout: 8))
        XCUIRemote.shared.press(.right)
        XCTAssertTrue(waitForFocus(xboxChoice))
        XCUIRemote.shared.press(.select)

        let xboxSettings = xboxApp.buttons["Settings"]
        XCTAssertTrue(xboxSettings.waitForExistence(timeout: 5))
        selectTab(xboxSettings, movingRight: 3)
        XCTAssertTrue(
            element("xbox-settings-screen", in: xboxApp)
                .waitForExistence(timeout: 3)
        )
        XCTAssertFalse(element("settings.stream-quality.chroma-sampling", in: xboxApp).exists)

        let xboxRumble = xboxApp.switches["settings.rumble-enabled"]
        let xboxIntensity = xboxApp.staticTexts["settings.rumble-intensity"]
        let xboxDeadzone = xboxApp.staticTexts["settings.controller-deadzone"]
        XCTAssertTrue(xboxRumble.waitForExistence(timeout: 3))
        XCTAssertTrue(xboxIntensity.waitForExistence(timeout: 3))
        XCTAssertTrue(xboxDeadzone.waitForExistence(timeout: 3))
        XCTAssertEqual(xboxRumble.label, rumbleLabel)
        XCTAssertTrue(xboxIntensity.label.hasSuffix("%"))
        XCTAssertTrue(xboxDeadzone.label.hasSuffix("%"))
    }

    @MainActor
    func testTextInputShortcutSettingsCancelCaptureWithoutChanges() {
        let app = makeApp(extraArguments: [
            "--cloudnow-ui-controller-capture",
        ])
        app.launch()

        openSettings(in: app)
        XCTAssertTrue(element("settings-screen", in: app).waitForExistence(timeout: 3))

        let shortcutRow = element(
            "settings.controller.text-input-buttons",
            in: app
        )
        focus(
            labelContaining: "Text Input Buttons",
            in: app,
            directions: [.down],
            pressesPerDirection: 80
        )
        let initialShortcutValue = accessibilityValue(of: shortcutRow)
        XCTAssertTrue(initialShortcutValue.contains("Y"))
        XCTAssertTrue(initialShortcutValue.contains("Options/View"))

        let holdDelay = element(
            "settings.controller.text-input-hold-delay.value",
            in: app
        )
        XCTAssertTrue(holdDelay.waitForExistence(timeout: 3))
        XCTAssertEqual(accessibilityValue(of: holdDelay), "150 ms")

        XCUIRemote.shared.press(.select)
        XCTAssertTrue(
            element("settings.controller.text-input-buttons.page", in: app)
                .waitForExistence(timeout: 3)
        )
        XCTAssertTrue(
            element("settings.controller.text-input-buttons.title", in: app)
                .waitForExistence(timeout: 3)
        )
        XCTAssertTrue(
            element(
                "settings.controller.text-input-buttons.current-sequence",
                in: app
            ).waitForExistence(timeout: 3)
        )

        let startListening = element(
            "settings.controller.text-input-buttons.start-listening",
            in: app
        )
        XCTAssertTrue(startListening.waitForExistence(timeout: 3))
        XCTAssertTrue(waitForFocus(startListening))
        XCUIRemote.shared.press(.select)

        let cancel = element(
            "settings.controller.text-input-buttons.cancel",
            in: app
        )
        let status = element("settings.controller.text-input-buttons.status", in: app)
        XCTAssertTrue(status.waitForExistence(timeout: 3))
        XCTAssertTrue(waitForAccessibilityText("Press buttons now", in: status))
        XCTAssertTrue(cancel.waitForExistence(timeout: 3))
        XCTAssertTrue(waitForFocus(status))

        XCUIRemote.shared.press(.select)
        XCTAssertTrue(
            element("settings.controller.text-input-buttons.page", in: app).exists
        )
        XCTAssertTrue(status.exists)
        XCTAssertTrue(waitForFocus(status))

        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(startListening.waitForExistence(timeout: 3))
        XCTAssertTrue(waitForFocus(startListening))
        XCTAssertTrue(
            element("settings.controller.text-input-buttons.page", in: app).exists
        )

        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(element("settings-screen", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(shortcutRow.waitForExistence(timeout: 3))
        XCTAssertTrue(
            focusedElement(labeled: "Text Input Buttons", in: app)
                .waitForExistence(timeout: 3)
        )
        XCTAssertEqual(accessibilityValue(of: shortcutRow), initialShortcutValue)
    }

    @MainActor
    func testXboxSettingsLibraryRefreshShowsProgressAndCompletion() {
        let app = makeApp(extraArguments: [
            "--cloudnow-ui-service-chooser",
            "--cloudnow-ui-xbox-configured",
        ])
        app.launch()

        openConfiguredXboxSettings(in: app)
        let refreshRow = focusXboxLibraryRefreshRow(in: app)
        XCTAssertTrue(refreshRow.isEnabled)
        XCUIRemote.shared.press(.select)

        XCTAssertTrue(
            element("xboxLibraryRefreshProgress", in: app)
                .waitForExistence(timeout: 5)
        )
        XCTAssertTrue(
            element("xboxLibraryRefreshCatalogStep", in: app)
                .waitForExistence(timeout: 3)
        )
        XCTAssertTrue(
            element("xboxLibraryRefreshAccessStep", in: app)
                .waitForExistence(timeout: 3)
        )
        XCTAssertTrue(
            element("xboxLibraryRefreshSummary", in: app)
                .waitForExistence(timeout: 5)
        )

        let doneButton = app.buttons["xboxLibraryRefreshDoneButton"]
        XCTAssertTrue(doneButton.waitForExistence(timeout: 3))
        focusAndSelect(
            doneButton,
            directions: [.up, .left, .right, .down],
            pressesPerDirection: 8
        )

        XCTAssertTrue(
            element("xbox-settings-screen", in: app)
                .waitForExistence(timeout: 3)
        )
        _ = focusXboxLibraryRefreshRow(in: app)
    }

    @MainActor
    func testXboxSettingsLibraryRefreshRetriesAccessFailure() {
        let app = makeApp(extraArguments: [
            "--cloudnow-ui-service-chooser",
            "--cloudnow-ui-xbox-configured",
            "--cloudnow-ui-xbox-library-refresh-access-failure-once",
        ])
        app.launch()

        openConfiguredXboxSettings(in: app)
        let refreshRow = focusXboxLibraryRefreshRow(in: app)
        XCUIRemote.shared.press(.select)

        let warning = element("xboxLibraryRefreshWarning", in: app)
        XCTAssertTrue(warning.waitForExistence(timeout: 5))
        XCTAssertTrue(
            waitForAccessibilityText(
                "Access not confirmed",
                in: warning,
                timeout: 3
            )
        )
        XCTAssertTrue(element("xboxLibraryRefreshSummary", in: app).exists)

        let retryButton = app.buttons["xboxLibraryRefreshRetryButton"]
        XCTAssertTrue(retryButton.waitForExistence(timeout: 3))
        XCTAssertTrue(waitForFocus(retryButton))
        XCUIRemote.shared.press(.select)

        let accessStep = element("xboxLibraryRefreshAccessStep", in: app)
        XCTAssertTrue(
            waitForAccessibilityText("Synced", in: accessStep, timeout: 5)
        )
        let warningDismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: warning
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [warningDismissed], timeout: 3),
            .completed
        )
        XCTAssertFalse(retryButton.exists)

        let doneButton = app.buttons["xboxLibraryRefreshDoneButton"]
        XCTAssertTrue(doneButton.waitForExistence(timeout: 3))
        XCTAssertTrue(waitForFocus(doneButton))
        XCUIRemote.shared.press(.select)

        XCTAssertTrue(
            element("xbox-settings-screen", in: app)
                .waitForExistence(timeout: 3)
        )
        _ = focusXboxLibraryRefreshRow(in: app)
        XCTAssertTrue(refreshRow.isEnabled)
    }

    @MainActor
    func testXboxSettingsLibraryRefreshCanCloseAndReopenWhileRunning() {
        let app = makeApp(extraArguments: [
            "--cloudnow-ui-service-chooser",
            "--cloudnow-ui-xbox-configured",
            "--cloudnow-ui-xbox-library-refresh-running",
        ])
        app.launch()

        openConfiguredXboxSettings(in: app)
        let refreshRow = focusXboxLibraryRefreshRow(in: app)
        XCUIRemote.shared.press(.select)

        XCTAssertTrue(
            element("xboxLibraryRefreshProgress", in: app)
                .waitForExistence(timeout: 5)
        )
        XCTAssertFalse(element("xboxLibraryRefreshSummary", in: app).exists)

        let closeButton = app.buttons["xboxLibraryRefreshCloseButton"]
        XCTAssertTrue(closeButton.waitForExistence(timeout: 3))
        focusAndSelect(
            closeButton,
            directions: [.up, .left, .right, .down],
            pressesPerDirection: 8
        )

        XCTAssertTrue(
            element("xbox-settings-screen", in: app)
                .waitForExistence(timeout: 3)
        )
        _ = focusXboxLibraryRefreshRow(in: app)
        XCTAssertTrue(refreshRow.isEnabled)
        XCUIRemote.shared.press(.select)

        XCTAssertTrue(
            element("xboxLibraryRefreshProgress", in: app)
                .waitForExistence(timeout: 3)
        )
        XCTAssertTrue(
            element("xboxLibraryRefreshCatalogStep", in: app).exists
        )
        XCTAssertFalse(element("xboxLibraryRefreshSummary", in: app).exists)
    }

    @MainActor
    func testLibraryRefreshShowsProviderOutcomesAndRetry() {
        let app = makeApp(extraArguments: ["--cloudnow-ui-library-refresh-partial"])
        app.launch()

        openLibraryRefreshSheet(in: app)

        let steam = element("libraryRefreshProvider.STEAM", in: app)
        XCTAssertTrue(steam.exists)
        let initialSteamSync = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value CONTAINS '42'"),
            object: steam
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [initialSteamSync], timeout: 5),
            .completed
        )
        XCTAssertTrue(element("libraryRefreshProvider.XBOX", in: app).exists)
        XCTAssertTrue(element("libraryRefreshProvider.EPIC", in: app).exists)
        XCTAssertTrue(element("libraryRefreshFinalImport", in: app).exists)
        XCTAssertTrue(
            element("libraryRefreshSummary", in: app)
                .waitForExistence(timeout: 5)
        )
        let retryButton = app.buttons["libraryRefreshRetryFailedButton"]
        XCTAssertTrue(retryButton.exists)
        XCTAssertTrue(waitForFocus(retryButton))
        XCTAssertTrue(app.buttons["libraryRefreshDoneButton"].exists)
        XCTAssertFalse(app.buttons["Cancel"].exists)

        focusAndSelect(
            retryButton,
            directions: [.up, .right, .left],
            pressesPerDirection: 20
        )
        let retriedXbox = element("libraryRefreshProvider.XBOX", in: app)
        let syncedExpectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value CONTAINS '55'"),
            object: retriedXbox
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [syncedExpectation], timeout: 5),
            .completed
        )
        XCTAssertFalse(retryButton.exists)
        XCTAssertTrue(element("libraryRefreshSummary", in: app).exists)
        let doneButton = app.buttons["libraryRefreshDoneButton"]
        XCTAssertTrue(doneButton.exists)
        XCTAssertTrue(waitForFocus(doneButton))
    }

    @MainActor
    func testLibraryRefreshUsesFullViewportAndScrollsLongProviderList() {
        let app = makeApp(extraArguments: ["--cloudnow-ui-library-refresh-long-list"])
        app.launch()

        openLibraryRefreshSheet(in: app)

        let viewport = app.scrollViews["libraryRefreshProgressSheet"]
        XCTAssertTrue(viewport.waitForExistence(timeout: 5))
        let windowFrame = app.windows.firstMatch.frame
        XCTAssertGreaterThan(viewport.frame.width / windowFrame.width, 0.85)
        XCTAssertGreaterThan(viewport.frame.height / windowFrame.height, 0.75)
        XCTAssertTrue(element("libraryRefreshHeader", in: app).exists)
        XCTAssertTrue(
            waitForFocus(app.buttons["libraryRefreshCloseButton"])
        )
        XCTAssertTrue(
            accessibilityValue(
                of: element("libraryRefreshOverallProgress", in: app)
            ).contains("11 of 13 steps complete")
        )

        let finalProvider = element("libraryRefreshProvider.HOYOVERSE", in: app)
        focus(
            finalProvider,
            directions: [.down],
            pressesPerDirection: 30
        )
        XCTAssertGreaterThan(
            visibleFraction(of: finalProvider, inside: windowFrame),
            0.9
        )

        let finalImport = element("libraryRefreshFinalImport", in: app)
        focus(
            finalImport,
            directions: [.down],
            pressesPerDirection: 5
        )
        XCTAssertGreaterThan(
            visibleFraction(of: finalImport, inside: windowFrame),
            0.9
        )
        XCTAssertTrue(accessibilityValue(of: finalImport).contains("Queued"))
    }

    @MainActor
    func testClosingAndReopeningKeepsActiveRefreshProgress() {
        let app = makeApp(extraArguments: ["--cloudnow-ui-library-refresh-running"])
        app.launch()

        openLibraryRefreshSheet(in: app)
        let closeButton = app.buttons["libraryRefreshCloseButton"]
        XCTAssertTrue(closeButton.exists)
        XCTAssertTrue(waitForFocus(closeButton))
        XCTAssertTrue(
            accessibilityValue(
                of: element("libraryRefreshProvider.STEAM", in: app)
            ).contains("Syncing")
        )
        XCTAssertTrue(
            accessibilityValue(
                of: element("libraryRefreshFinalImport", in: app)
            ).contains("Queued")
        )

        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(element("settings-screen", in: app).waitForExistence(timeout: 3))
        openLibraryRefreshSheetFromSettings(in: app)

        XCTAssertTrue(app.buttons["libraryRefreshCloseButton"].exists)
        XCTAssertTrue(
            accessibilityValue(
                of: element("libraryRefreshProvider.STEAM", in: app)
            ).contains("Syncing")
        )
    }

    @MainActor
    func testRefreshWithoutConnectedProvidersShowsDirectImportResult() {
        let app = makeApp(extraArguments: ["--cloudnow-ui-library-refresh-empty"])
        app.launch()

        openLibraryRefreshSheet(in: app)

        XCTAssertTrue(element("libraryRefreshNoConnectedProviders", in: app).exists)
        XCTAssertTrue(element("libraryRefreshFinalImport", in: app).exists)
        XCTAssertTrue(element("libraryRefreshSummary", in: app).exists)
        let doneButton = app.buttons["libraryRefreshDoneButton"]
        XCTAssertTrue(doneButton.exists)
        XCTAssertTrue(waitForFocus(doneButton))

        XCUIRemote.shared.press(.select)
        XCTAssertTrue(
            element("settings-screen", in: app)
                .waitForExistence(timeout: 3)
        )
    }

    private enum UITestColorScheme: String {
        case light
        case dark
    }

    @MainActor
    private func makeApp(
        language: String = "en",
        localeIdentifier: String = "en_US",
        colorScheme: UITestColorScheme? = nil,
        extraArguments: [String] = []
    ) -> XCUIApplication {
        let app = XCUIApplication()
        var launchArguments = [
            "--cloudnow-ui-testing",
            "--cloudnow-ui-language",
            language,
            "-AppleLanguages",
            "(\(language))",
            "-AppleLocale",
            localeIdentifier,
        ]
        if let colorScheme {
            launchArguments += [
                "--cloudnow-ui-color-scheme",
                colorScheme.rawValue,
            ]
        }
        app.launchArguments = launchArguments + extraArguments
        app.launchEnvironment = [
            "CLOUDNOW_DISABLE_LIVE_SERVICES": "1",
            "CLOUDNOW_TESTING": "1",
            "CLOUDNOW_UI_TESTING": "1",
            "TZ": "UTC",
        ]
        return app
    }

    @MainActor
    private func assertServiceChooserAndXboxDeviceCodeAppearance(
        _ colorScheme: UITestColorScheme
    ) {
        let app = makeApp(
            colorScheme: colorScheme,
            extraArguments: ["--cloudnow-ui-service-chooser"]
        )
        app.launch()

        XCTAssertTrue(
            element("service-chooser", in: app)
                .waitForExistence(timeout: 8)
        )
        XCTAssertTrue(app.buttons["GeForce NOW"].exists)
        let xbox = app.buttons["Xbox Cloud Gaming"]
        XCTAssertTrue(xbox.exists)
        attachScreenshot(
            of: app,
            named: "Service Chooser - \(colorScheme.rawValue.capitalized)"
        )

        openXboxDeviceCodeLogin(in: app, xboxChoice: xbox)
        XCTAssertTrue(app.staticTexts["Sign in to Xbox Cloud Gaming"].exists)
        XCTAssertTrue(app.buttons["xbox-device-code-login.cancel"].exists)
        attachScreenshot(
            of: app,
            named: "Xbox Device Code - \(colorScheme.rawValue.capitalized)"
        )
    }

    @MainActor
    private func assertXboxLibraryRefreshProgressAppearance(
        _ colorScheme: UITestColorScheme
    ) {
        let app = makeApp(
            colorScheme: colorScheme,
            extraArguments: [
                "--cloudnow-ui-service-chooser",
                "--cloudnow-ui-xbox-configured",
                "--cloudnow-ui-xbox-library-refresh-running",
            ]
        )
        app.launch()

        openConfiguredXboxSettings(in: app)
        let refreshRow = focusXboxLibraryRefreshRow(in: app)
        XCTAssertTrue(refreshRow.isEnabled)
        XCUIRemote.shared.press(.select)

        let progress = element("xboxLibraryRefreshProgress", in: app)
        let overallProgress = element(
            "xboxLibraryRefreshOverallProgress",
            in: app
        )
        let catalogStep = element("xboxLibraryRefreshCatalogStep", in: app)
        let accessStep = element("xboxLibraryRefreshAccessStep", in: app)
        let closeButton = app.buttons["xboxLibraryRefreshCloseButton"]
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        XCTAssertTrue(overallProgress.waitForExistence(timeout: 3))
        XCTAssertTrue(catalogStep.waitForExistence(timeout: 3))
        XCTAssertTrue(accessStep.waitForExistence(timeout: 3))
        XCTAssertTrue(closeButton.waitForExistence(timeout: 3))
        XCTAssertFalse(element("xboxLibraryRefreshSummary", in: app).exists)
        XCTAssertTrue(
            waitForAccessibilityText(
                "Updating CloudNow library",
                in: overallProgress,
                timeout: 3
            )
        )
        XCTAssertEqual(catalogStep.label, "Xbox Cloud Catalog")
        XCTAssertTrue(accessibilityValue(of: catalogStep).contains("Syncing"))
        XCTAssertEqual(accessStep.label, "Cloud gaming access")
        XCTAssertEqual(accessibilityValue(of: accessStep), "Queued")

        let windowFrame = app.windows.firstMatch.frame
        for visibleElement in [
            overallProgress,
            catalogStep,
            accessStep,
            closeButton,
        ] {
            XCTAssertGreaterThan(
                visibleFraction(of: visibleElement, inside: windowFrame),
                0.9,
                "Expected \(visibleElement.identifier) to be fully visible."
            )
        }
        attachScreenshot(
            of: app,
            named: "Xbox Library Refresh - \(colorScheme.rawValue.capitalized)"
        )
    }

    @MainActor
    private func openXboxDeviceCodeLogin(
        in app: XCUIApplication,
        xboxChoice: XCUIElement
    ) {
        focusAndSelect(
            xboxChoice,
            directions: [.left, .right],
            pressesPerDirection: 4
        )
        XCTAssertTrue(
            element("xbox-device-code-login", in: app)
                .waitForExistence(timeout: 5)
        )
        XCTAssertTrue(element("xbox-device-code-login.qr", in: app).exists)
        XCTAssertTrue(element("xbox-device-code-login.code", in: app).exists)
    }

    @MainActor
    private func attachScreenshot(
        of app: XCUIApplication,
        named name: String
    ) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func openSettings(in app: XCUIApplication) {
        let settings = app.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        selectTab(settings, movingRight: 3)
    }

    @MainActor
    private func assertGFNNetworkTest(
        in app: XCUIApplication,
        endpointName: String,
        host: String,
        screenshotName: String
    ) {
        app.launch()
        defer { app.terminate() }

        openSettings(in: app)
        focusAndSelect(
            labelContaining: "Test Network",
            in: app,
            directions: [.down],
            pressesPerDirection: 40
        )

        let endpoint = element("network-test.endpoint", in: app)
        XCTAssertTrue(endpoint.waitForExistence(timeout: 5))
        XCTAssertTrue(waitForAccessibilityText("Test endpoint", in: endpoint))
        XCTAssertTrue(waitForAccessibilityText(endpointName, in: endpoint))
        XCTAssertTrue(waitForAccessibilityText(host, in: endpoint))
        XCTAssertFalse(endpoint.label.contains("South Central US"))
        XCTAssertFalse(accessibilityValue(of: endpoint).contains("South Central US"))

        let metrics = [
            ("response-time", "HTTP response time", "18 ms"),
            ("response-variation", "Response time variation", "0.0 ms"),
            ("failed-requests", "Failed requests", "0 %"),
        ]
        for (identifier, label, value) in metrics {
            let row = element("network-test.\(identifier)", in: app)
            XCTAssertTrue(row.waitForExistence(timeout: 3))
            XCTAssertTrue(waitForAccessibilityText(label, in: row))
            XCTAssertTrue(waitForAccessibilityText(value, in: row))
        }
        attachScreenshot(of: app, named: screenshotName)

        focusAndSelect(
            labelContaining: "Close",
            in: app,
            directions: [.down, .up],
            pressesPerDirection: 8
        )
        XCTAssertTrue(endpoint.waitForNonExistence(timeout: 3))
        XCTAssertTrue(element("settings-screen", in: app).exists)
    }

    @MainActor
    private func openStoreConnections(in app: XCUIApplication) {
        openSettings(in: app)
        focusAndSelect(
            labelContaining: "Connected Stores",
            in: app,
            directions: [.down],
            pressesPerDirection: 80
        )
        XCTAssertTrue(
            element("settings.store-connections.page", in: app)
                .waitForExistence(timeout: 5)
        )
        XCTAssertTrue(
            app.buttons["store-connections.resync.STEAM"]
                .waitForExistence(timeout: 5)
        )
    }

    @MainActor
    private func storeConnectionRow(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.cells.containing(.any, identifier: identifier).firstMatch
    }

    @MainActor
    private func openConfiguredXboxSettings(
        in app: XCUIApplication,
        settingsLabel: String = "Settings"
    ) {
        openConfiguredXbox(in: app)
        openXboxSettings(in: app, settingsLabel: settingsLabel)
    }

    @MainActor
    private func openConfiguredXbox(in app: XCUIApplication) {
        let xbox = app.buttons["Xbox Cloud Gaming"]
        XCTAssertTrue(xbox.waitForExistence(timeout: 8))
        focusAndSelect(
            xbox,
            directions: [.left, .right],
            pressesPerDirection: 4
        )
    }

    @MainActor
    private func openXboxSettings(
        in app: XCUIApplication,
        settingsLabel: String
    ) {
        let settings = app.buttons[settingsLabel]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        focusAndSelect(
            settings,
            directions: [.left, .right],
            pressesPerDirection: 5
        )
        XCTAssertTrue(
            element("xbox-settings-screen", in: app)
                .waitForExistence(timeout: 3)
        )
    }

    @MainActor
    private func focusXboxLibraryRefreshRow(
        in app: XCUIApplication
    ) -> XCUIElement {
        let refreshRow = app.buttons["xbox-settings.refresh-library"]
        XCTAssertTrue(refreshRow.waitForExistence(timeout: 5))
        let enabled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "enabled == true"),
            object: refreshRow
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [enabled], timeout: 5),
            .completed
        )
        let focusedRefreshRow = app.descendants(matching: .any)
            .matching(NSPredicate(
                format: "hasFocus == true AND label CONTAINS %@",
                "Refresh Library"
            ))
            .firstMatch
        for _ in 0 ..< 80 {
            if focusedRefreshRow.exists {
                break
            }
            XCUIRemote.shared.press(.down)
        }
        XCTAssertTrue(focusedRefreshRow.waitForExistence(timeout: 3))
        return refreshRow
    }

    @MainActor
    private func assertEmptyXboxHome(in app: XCUIApplication) {
        XCTAssertTrue(
            element("xbox-home-screen", in: app)
                .waitForExistence(timeout: 5)
        )
        let emptyTitle = app.staticTexts["Nothing here yet"]
        XCTAssertTrue(emptyTitle.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(
            visibleFraction(of: emptyTitle, inside: app.windows.firstMatch.frame),
            0.9
        )
        XCTAssertFalse(app.buttons["Fixture Racer"].exists)
    }

    @MainActor
    private func openLibraryRefreshSheet(in app: XCUIApplication) {
        openSettings(in: app)
        XCTAssertTrue(element("settings-screen", in: app).waitForExistence(timeout: 3))
        openLibraryRefreshSheetFromSettings(in: app)
    }

    @MainActor
    private func openLibraryRefreshSheetFromSettings(in app: XCUIApplication) {
        let button = app.buttons["libraryRefreshButton"]
        let focusedRefreshRow = app.descendants(matching: .any)
            .matching(NSPredicate(
                format: "hasFocus == true AND label CONTAINS %@",
                "Refresh Library"
            ))
            .firstMatch
        for _ in 0 ..< 80 {
            if focusedRefreshRow.exists {
                break
            }
            XCUIRemote.shared.press(.down)
        }
        XCTAssertTrue(button.exists)
        XCTAssertTrue(button.isEnabled)
        XCTAssertTrue(focusedRefreshRow.waitForExistence(timeout: 3))
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(
            app.scrollViews["libraryRefreshProgressSheet"]
                .waitForExistence(timeout: 5)
        )
    }

    @MainActor
    private func selectTab(_ tab: XCUIElement, movingRight pressCount: Int) {
        for _ in 0 ..< pressCount {
            if tab.hasFocus {
                break
            }
            XCUIRemote.shared.press(.right)
        }
        XCTAssertTrue(waitForFocus(tab))
        XCUIRemote.shared.press(.select)
    }

    @MainActor
    private func focusAndSelect(
        _ element: XCUIElement,
        directions: [XCUIRemote.Button],
        pressesPerDirection: Int
    ) {
        focus(
            element,
            directions: directions,
            pressesPerDirection: pressesPerDirection
        )
        XCUIRemote.shared.press(.select)
    }

    @MainActor
    private func focusAndSelect(
        labelContaining label: String,
        in app: XCUIApplication,
        directions: [XCUIRemote.Button],
        pressesPerDirection: Int
    ) {
        focus(
            labelContaining: label,
            in: app,
            directions: directions,
            pressesPerDirection: pressesPerDirection
        )
        XCUIRemote.shared.press(.select)
    }

    @MainActor
    private func focus(
        labelContaining label: String,
        in app: XCUIApplication,
        directions: [XCUIRemote.Button],
        pressesPerDirection: Int
    ) {
        let focusedElement = app.descendants(matching: .any)
            .matching(NSPredicate(
                format: "hasFocus == true AND label CONTAINS %@",
                label
            ))
            .firstMatch
        for direction in directions {
            for _ in 0 ..< pressesPerDirection {
                if focusedElement.exists {
                    break
                }
                XCUIRemote.shared.press(direction)
            }
            if focusedElement.exists {
                break
            }
        }
        let currentFocus = app.descendants(matching: .any)
            .matching(NSPredicate(format: "hasFocus == true"))
            .firstMatch
        XCTAssertTrue(
            focusedElement.waitForExistence(timeout: 3),
            "Expected focus on a control containing \(label); current focus: \(currentFocus.debugDescription)"
        )
    }

    /// SwiftUI's native tvOS `Menu` exposes its button to accessibility, but
    /// XCTest does not report `hasFocus` for that node even while the system
    /// focus effect is visible. Focus can also restore to this menu after a
    /// mode transition. Opening it and observing its options is the reliable
    /// accessibility-level assertion for this system control.
    @MainActor
    private func openProviderMenu(
        _ menu: XCUIElement,
        in app: XCUIApplication,
        tabLabels: [String]
    ) {
        XCTAssertTrue(menu.exists && menu.isEnabled)

        let focusedElement = app.descendants(matching: .any)
            .matching(NSPredicate(format: "hasFocus == true"))
            .firstMatch
        if !focusedElement.exists || menu.hasFocus {
            XCUIRemote.shared.press(.select)
            return
        }

        let firstTab = app.buttons[tabLabels[0]]
        if !firstTab.hasFocus {
            // Focus normally stays on the provider menu across a mode switch,
            // but XCTest does not expose `hasFocus` for a native tvOS Menu.
            // Moving right is a safe probe because the menu sits immediately
            // before the first native tab in the focus row.
            XCUIRemote.shared.press(.right)
        }
        for _ in 0 ..< 8 {
            if firstTab.hasFocus {
                break
            }
            XCUIRemote.shared.press(.up)
        }
        for _ in 0 ..< tabLabels.count {
            if firstTab.hasFocus {
                break
            }
            XCUIRemote.shared.press(.left)
        }
        XCTAssertTrue(waitForFocus(firstTab))

        XCUIRemote.shared.press(.left)
        XCTAssertTrue(waitForFocusLoss(firstTab, timeout: 3))
        XCUIRemote.shared.press(.select)
    }

    @MainActor
    private func assertLeadingProviderSwitcher(
        _ switcher: XCUIElement,
        firstTab: XCUIElement,
        in app: XCUIApplication
    ) {
        XCTAssertTrue(firstTab.exists)
        let switcherFrame = switcher.frame
        let firstTabFrame = firstTab.frame
        let windowFrame = app.windows.firstMatch.frame

        XCTAssertLessThanOrEqual(switcherFrame.maxX + 24, firstTabFrame.minX)
        XCTAssertEqual(switcherFrame.midY, firstTabFrame.midY, accuracy: 12)
        // XCTest exposes the native tab label, while its focus chrome extends
        // about 30 points per side. Compare equivalent visual footprints.
        let nativeTabVisualWidth = firstTabFrame.width + 60
        XCTAssertGreaterThanOrEqual(
            switcherFrame.width / nativeTabVisualWidth,
            1.05
        )
        XCTAssertLessThanOrEqual(
            switcherFrame.width / nativeTabVisualWidth,
            1.25
        )
        XCTAssertLessThan(switcherFrame.width / windowFrame.width, 0.13)
    }

    @MainActor
    private func assertProviderSwitcherFollowsNativeNavigation(
        in app: XCUIApplication,
        selectedTab: XCUIElement
    ) {
        let switcher = app.buttons["Cloud Service"]
        let bottomSetting = element("settings.sign-out", in: app)
        let focusedBottomSetting = app.descendants(matching: .any)
            .matching(NSPredicate(
                format: "hasFocus == true AND label == %@",
                "Sign Out"
            ))
            .firstMatch
        for _ in 0 ..< 12 {
            if selectedTab.hasFocus {
                break
            }
            XCUIRemote.shared.press(.up)
        }
        for _ in 0 ..< 5 {
            if selectedTab.hasFocus {
                break
            }
            XCUIRemote.shared.press(.right)
        }
        let initialFocusedElement = app.descendants(matching: .any)
            .matching(NSPredicate(format: "hasFocus == true"))
            .firstMatch
        XCTAssertTrue(
            waitForFocus(selectedTab),
            "Expected native tab focus; current focus: \(initialFocusedElement.debugDescription)"
        )
        XCTAssertTrue(switcher.waitForExistence(timeout: 3))

        for _ in 0 ..< 80 {
            if focusedBottomSetting.exists {
                break
            }
            XCUIRemote.shared.press(.down)
        }
        XCTAssertTrue(bottomSetting.exists)
        let focusedElement = app.descendants(matching: .any)
            .matching(NSPredicate(format: "hasFocus == true"))
            .firstMatch
        XCTAssertTrue(
            focusedBottomSetting.waitForExistence(timeout: 3),
            "Expected Sign Out focus; current focus: \(focusedElement.debugDescription)"
        )
        XCTAssertTrue(waitForFocusLoss(selectedTab, timeout: 3))
        let nativeNavigationRetracted = XCTNSPredicateExpectation(
            predicate: NSPredicate { object, _ in
                guard let element = object as? XCUIElement else { return false }
                return element.frame.maxY <= 1
            },
            object: selectedTab
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [nativeNavigationRetracted], timeout: 3),
            .completed
        )
        let switcherRetracted = XCTNSPredicateExpectation(
            predicate: NSPredicate { object, _ in
                guard let element = object as? XCUIElement else { return false }
                return !element.exists || element.frame.maxY <= 1
            },
            object: switcher
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [switcherRetracted], timeout: 3),
            .completed
        )

        // The native tvOS tab bar is restored with Menu. Repeated Up presses
        // can stop at the first enabled setting when the provider row above it
        // is disabled, so they do not deterministically exercise this system
        // transition.
        XCUIRemote.shared.press(.menu)
        let nativeNavigationReturned = XCTNSPredicateExpectation(
            predicate: NSPredicate { object, _ in
                guard let element = object as? XCUIElement else { return false }
                return element.frame.minY > 1
            },
            object: selectedTab
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [nativeNavigationReturned], timeout: 3),
            .completed
        )
        XCTAssertTrue(switcher.waitForExistence(timeout: 3))
        XCTAssertGreaterThan(switcher.frame.minY, 1)
        XCTAssertEqual(switcher.frame.midY, selectedTab.frame.midY, accuracy: 12)
    }

    @MainActor
    private func focus(
        _ element: XCUIElement,
        directions: [XCUIRemote.Button],
        pressesPerDirection: Int
    ) {
        for direction in directions {
            for _ in 0 ..< pressesPerDirection {
                if element.exists, element.hasFocus {
                    break
                }
                XCUIRemote.shared.press(direction)
            }
            if element.exists, element.hasFocus {
                break
            }
        }
        XCTAssertTrue(waitForFocus(element))
    }

    @MainActor
    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[identifier]
    }

    @MainActor
    private func accessibilityValue(of element: XCUIElement) -> String {
        element.value as? String ?? ""
    }

    @MainActor
    private func waitForAccessibilityText(
        _ text: String,
        in element: XCUIElement,
        timeout: TimeInterval = 3
    ) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { object, _ in
                guard let element = object as? XCUIElement else { return false }
                let value = element.value as? String ?? ""
                return "\(element.label) \(value)".contains(text)
            },
            object: element
        )
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    @MainActor
    private func assertToggleChange(
        _ toggle: XCUIElement,
        focusedRow: XCUIElement,
        to expectedValue: String,
        in app: XCUIApplication,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        func reportFailure(_ stage: String) {
            let focused = app.descendants(matching: .any)
                .matching(NSPredicate(format: "hasFocus == true"))
                .firstMatch
            attachScreenshot(of: app, named: "Toggle transition failure")
            let identifier = toggle.exists ? toggle.identifier : "missing switch"
            let value = toggle.exists ? String(describing: toggle.value) : "missing"
            let currentFocus = focused.exists ? focused.debugDescription : "none"
            XCTFail(
                "\(stage): \(identifier), expected \(expectedValue), value \(value); focus: \(currentFocus)",
                file: file,
                line: line
            )
        }

        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate { object, _ in
                guard let element = object as? XCUIElement else { return false }
                return element.exists && focusedRow.hasFocus && element.isEnabled && element.isHittable
            },
            object: toggle
        )
        guard XCTWaiter.wait(for: [ready], timeout: 8) == .completed else {
            reportFailure("Toggle was not ready for Select")
            return
        }

        XCUIRemote.shared.press(.select)
        let changed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", expectedValue),
            object: toggle
        )
        guard XCTWaiter.wait(for: [changed], timeout: 8) == .completed else {
            reportFailure("Toggle value did not change")
            return
        }
    }

    @MainActor
    private func waitForFocus(
        _ element: XCUIElement,
        timeout: TimeInterval = 3
    ) -> Bool {
        if element.exists, element.hasFocus {
            return true
        }
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "hasFocus == true"),
            object: element
        )
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    @MainActor
    private func focusedButton(
        labeled label: String,
        in app: XCUIApplication
    ) -> XCUIElement {
        app.buttons
            .matching(NSPredicate(
                format: "label == %@ AND hasFocus == true",
                label
            ))
            .firstMatch
    }

    @MainActor
    private func focusedElement(
        labeled label: String,
        in app: XCUIApplication
    ) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(
                format: "label == %@ AND hasFocus == true",
                label
            ))
            .firstMatch
    }

    @MainActor
    private func focusedElement(
        containing labelFragment: String,
        in app: XCUIApplication
    ) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(
                format: "label CONTAINS %@ AND hasFocus == true",
                labelFragment
            ))
            .firstMatch
    }

    @MainActor
    private func filterOptionButton(
        labeled label: String,
        in app: XCUIApplication
    ) -> XCUIElement {
        app.buttons
            .matching(NSPredicate(
                format: "label == %@ OR label BEGINSWITH %@",
                label,
                "\(label),"
            ))
            .firstMatch
    }

    @MainActor
    private func waitForFocusLoss(
        _ element: XCUIElement,
        timeout: TimeInterval
    ) -> Bool {
        if !element.hasFocus {
            return true
        }
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "hasFocus == false"),
            object: element
        )
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    @MainActor
    private func visibleFraction(
        of element: XCUIElement,
        inside containerFrame: CGRect
    ) -> CGFloat {
        let elementFrame = element.frame
        guard elementFrame.width > 0, elementFrame.height > 0 else { return 0 }
        let intersection = elementFrame.intersection(containerFrame)
        guard !intersection.isNull else { return 0 }
        return intersection.width * intersection.height
            / (elementFrame.width * elementFrame.height)
    }
}
