import AppKit
import WinkEngine

/// Builds the Chromium configuration: privacy-hardened, performance-tuned.
enum EngineConfiguration {
    /// The configuration the engine was started with. Its profile preferences
    /// are what each profile made from now on starts with (a private window's):
    /// they follow the settings (ContentBlockerService.applyProfilePreferences).
    @MainActor private(set) static var current: WinkRuntimeConfiguration?

    /// The languages the user reads, as the Mac lists them, first first.
    /// (A test run names its own, WINK_DEBUG_LANGUAGES: the same on every Mac.)
    static var languages: [String] {
        let environment = ProcessInfo.processInfo.environment
        if environment["WINK_DEBUG_DIR"] != nil, let named = environment["WINK_DEBUG_LANGUAGES"], !named.isEmpty {
            return named.components(separatedBy: ",")
        }
        let preferred = Array(Locale.preferredLanguages.prefix(4))
        return preferred.isEmpty ? ["en-US"] : preferred
    }

    /// The languages to check spelling in: those of the user's own that the
    /// Mac's spelling checker has, named as it names them ("en", "fr", "pt-BR";
    /// for "fr-LU", "fr"), which is how Chromium knows to leave them to that
    /// checker rather than look for a dictionary of its own. (Which language
    /// a word is in, the checker tells by itself, as in every Mac app.)
    /// None until `findSpellingLanguages`, once the app is up: the checker
    /// takes a few milliseconds to answer the first time, which launch
    /// doesn't wait for.
    @MainActor private(set) static var spellingLanguages: [String] = []

    @MainActor static func findSpellingLanguages() {
        let available = Set(NSSpellChecker.shared.availableLanguages)  // "en", "en_GB", "fr", "pt_BR"…
        var chosen: [String] = []
        for tag in languages {
            let parts = tag.split(separator: "-").map(String.init)
            guard let language = parts.first, language.count == 2 else { continue }
            let regional = parts.count > 1 && parts[1].count == 2 ? "\(language)_\(parts[1])" : nil
            // The language as spoken there, or the language as such, or as spoken elsewhere.
            let found = [regional, language].compactMap { $0 }.first(where: available.contains)
                ?? available.filter { $0.hasPrefix(language + "_") }.sorted().first
            if let code = found?.replacingOccurrences(of: "_", with: "-"), !chosen.contains(code) {
                chosen.append(code)
            }
        }
        spellingLanguages = chosen.isEmpty && available.contains("en") ? ["en"] : chosen
    }

    @MainActor static func make(paths: WinkPaths) -> WinkRuntimeConfiguration {
        let config = WinkRuntimeConfiguration()
        current = config
        config.userDataPath = paths.userData.path
        config.defaultProfilePath = paths.defaultProfile.path
        config.logFilePath = paths.logs.appendingPathComponent("engine.log").path
        config.verboseLogging = ProcessInfo.processInfo.environment["WINK_VERBOSE"] != nil

        config.locale = languages.first ?? "en-US"
        config.acceptLanguageList = languages.joined(separator: ",")

        // Features that phone home, profile users for ads, or broadcast on the
        // local network. Unknown names are ignored by Chromium.
        config.disabledFeatures = [
            // Privacy Sandbox ad APIs (Topics, Protected Audience, attribution).
            "BrowsingTopics", "BrowsingTopicsDocumentAPI", "BrowsingTopicsXHR",
            "InterestGroupStorage", "AdInterestGroupAPI", "Fledge",
            "FledgeBiddingAndAuctionServer", "PrivacySandboxAdsAPIsOverride",
            "PrivateAggregationApi", "SharedStorageAPI", "AttributionReportingCrossAppWeb",
            "CookieDeprecationFacilitatedTesting",
            // Google service calls.
            "OptimizationHints", "OptimizationHintsFetching", "OptimizationGuideModelDownloading",
            "OptimizationGuideOnDeviceModel", "AutofillServerCommunication",
            // Asked Google at every launch, before any page: the list of
            // on-device AI models (an update check plus a download), and
            // whether this country may use Google's AI Mode.
            "OptimizationGuideManifestBroker", "OptimizationGuideModelExecution",
            "OptimizationGuideRemoteFetching", "OptimizationTargetPrediction",
            "AimEnabled", "AimServerEligibilityEnabled", "AimServerRequestOnStartupEnabled",
            "AimServerRequestOnIdentityChangeEnabled",
            "NetworkTimeServiceQuerying", "InterestFeedContentSuggestions",
            // Google's own buttons in the PDF viewer, with no Google account
            // in Wink behind them: Save to Drive (and its survey) and
            // Gemini's Summarize.
            "PdfSaveToDrive", "PdfSaveToDriveSurvey", "PdfGlicSummarize", "PdfSummarizeButton",
            // Cast / local-network discovery chatter.
            "MediaRouter", "DialMediaRouteProvider", "CastMediaRouteProvider",
            // Network error reporting to third parties.
            "NetworkErrorLogging", "Reporting",
            // A page's own picture-in-picture window of HTML (Document
            // Picture-in-Picture): in the engine's Alloy mode it came up as a
            // blank tab and the page's request never answered, so pages aren't
            // offered it and use what they have without it. A video's own
            // picture in picture works (a video's right-click menu, View menu).
            "DocumentPictureInPictureAPI",
        ]
        config.enabledFeatures = [
            "ReduceAcceptLanguage",
        ]
        // A page plays no sound by itself until it has been clicked or typed in
        // (muted video may), as in Safari and Chrome. Chromium's own default
        // today, said here so that no change of default undoes it.
        config.switches["autoplay-policy"] = "document-user-activation-required"
        // A hidden Wink (an agent's own browser, or a test copy) never takes the
        // Mac's media keys or Control Center's Now Playing from whoever is at the
        // Mac: its pages' sound is no one's to pause there. (An everyday Wink
        // keeps the engine's: what a tab plays shows in Now Playing, and the
        // play/pause and track keys reach it, as in Chrome.)
        if DebugDriver.isHeadless { config.disabledFeatures.append("HardwareMediaKeyHandling") }

        // A test run (the debug driver is on) can record everything the engine
        // sends over the network, to check that nothing goes out unasked.
        let environment = ProcessInfo.processInfo.environment
        if environment["WINK_DEBUG_DIR"] != nil, let log = environment["WINK_DEBUG_NETLOG"], !log.isEmpty {
            config.switches["log-net-log"] = log
            config.switches["net-log-capture-mode"] = "Everything"
        }
        // ...point a name at a local test server ("MAP shop.dev 127.0.0.1")...
        if environment["WINK_DEBUG_DIR"] != nil, let rules = environment["WINK_DEBUG_RESOLVER_RULES"], !rules.isEmpty {
            config.switches["host-resolver-rules"] = rules
        }
        // ...trust the key of a test server's certificate, as if an authority had signed it (a test's
        // stand-in for a site with a real certificate: the Mac's own trust settings are never touched)...
        if environment["WINK_DEBUG_DIR"] != nil, let keys = environment["WINK_DEBUG_TRUSTED_KEYS"], !keys.isEmpty {
            config.switches["ignore-certificate-errors-spki-list"] = keys
        }
        // ...and try the engine with more features off, to find which one talks.
        if environment["WINK_DEBUG_DIR"] != nil, let extra = environment["WINK_DEBUG_DISABLE_FEATURES"] {
            config.disabledFeatures += extra.split(separator: ",").map(String.init)
        }

        // Per-profile Chromium preferences, applied when each profile starts.
        let settings = WinkSettings.shared
        config.profilePreferences = PrivacyPreferences.chromiumPreferences(for: settings)
        config.browserPreferences = [
            // Chromium's own switch for "do not download the on-device AI model"
            // (the GenAILocalFoundationalModelSettings policy): 1 = don't.
            "optimization_guide.gen_ai_local_foundational_model_settings": 1,
        ]
        return config
    }
}

/// Maps Wink's privacy settings onto Chromium preference names.
enum PrivacyPreferences {
    @MainActor static func chromiumPreferences(for settings: WinkSettings) -> [String: Any] {
        [
            // 0 = allow all, 1 = block third-party, 2 = block third-party in incognito
            "profile.cookie_controls_mode": settings.blockThirdPartyCookies ? 1 : 0,
            // Never leak local IP addresses over WebRTC.
            "webrtc.ip_handling_policy": "default_public_interface_only",
            "search.suggest_enabled": false,
            "https_only_mode_enabled": false,  // Wink upgrades itself, with fallback
            // Chromium's helpers for failed pages ask Google: on a certificate
            // error, whether this is a Wi-Fi sign-in page (a request to
            // connectivitycheck.gstatic.com, in the clear). Wink asks nobody.
            "alternate_error_pages.enabled": false,
            "privacy_sandbox.m1.topics_enabled": false,
            "privacy_sandbox.m1.fledge_enabled": false,
            "privacy_sandbox.m1.ad_measurement_enabled": false,
            // Spelling is checked on this Mac, by the spelling checker every
            // Mac app uses, and never by Google's online spelling service.
            // Chromium checks only once it has a language to check in.
            "browser.enable_spellchecking": settings.checkSpellingWhileTyping,
            "spellcheck.dictionaries": EngineConfiguration.spellingLanguages,
            "spellcheck.use_spelling_service": false,
            // Wink's history is the only one: Chromium keeps none of its own,
            // which Clear Browsing Data, Forget This Site and the history's
            // keeping time would never reach (PrivacyActions.removeChromiumHistory).
            "history.saving_disabled": true,
            // Chromium keeps a download in its folder while the download waits to be told its place (Ask where
            // to save each download): Wink's download folder, so that's where it is meanwhile.
            "download.default_directory": DownloadManager.folder.path,
            // The smallest text a page shows (Settings › General); 0, Chromium's own, is any size.
            "webkit.webprefs.minimum_font_size": settings.minimumFontSize,
            // The zoom every site shows unless zoomed by hand (Settings › General), which Chromium takes as Wink
            // starts (PageZoom).
            "partition.default_zoom_level": PageZoom.preference(settings.pageZoom),
        ]
    }
}
