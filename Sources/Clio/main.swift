import AVFAudio
import AVFoundation
import Accelerate
import Combine
import CoreAudio
import CoreMedia
import DiskArbitration
import Foundation
import SwiftUI

// MARK: - Design System
// Design tokens (AppColors, AppSpacing, AppRadius) have been extracted to
// `Design/DesignTokens.swift`. Glass styles (GlassButtonStyle,
// HoverButtonStyle, glassEffectIfAvailable) are in `Design/GlassStyles.swift`.
// Window chrome is documented in `Design/WindowChrome.swift`.
// See `Design/README.md` for the rules around that folder.

// MARK: - App Entry Point
struct ClioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        // Default WindowGroup — SwiftUI auto-opens this on launch.
        // AppDelegate immediately hides it, shows the chromeless splash,
        // then fades this window back in after startup completes.
        WindowGroup {
            MainView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .tint(AppColors.accent)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1200, height: 800)

        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .help) {
                Button(AppCopy.Menu.logViewer) {
                    NotificationCenter.default.post(name: .init("ClioShowLogViewer"), object: nil)
                }
                .keyboardShortcut("l", modifiers: .command)

                Button(AppCopy.Menu.designSystem) {
                    NotificationCenter.default.post(name: .init("ClioShowDesignShowcase"), object: nil)
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])

                Button(AppCopy.Menu.settingsWithEllipsis) {
                    NotificationCenter.default.post(name: .init("ClioShowSettings"), object: nil)
                }
                .keyboardShortcut(",", modifiers: .command)

                Divider()

                Button(AppCopy.AppLock.lockNowMenuItem) {
                    AppLockManager.shared.lockNow()
                }
                .keyboardShortcut("l", modifiers: [.command, .control])
            }
        }

        // Secondary scene: transcript editor opens here as its own macOS
        // window, keyed by recording id. SwiftUI dedupes by `value:` so
        // double-opening the same recording brings the existing window to
        // front instead of duplicating.
        WindowGroup(id: "transcript-editor", for: UUID.self) { $recordingId in
            if let id = recordingId {
                TranscriptEditorWindow(recordingId: id)
                    .tint(AppColors.accent)
            }
        }
        .defaultSize(width: 1200, height: 800)
    }
}

// MARK: - App Delegate for Launch Configuration
@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {

    /// Held strongly so the notification observer survives.
    private var toolbarObserver: NSObjectProtocol?

    private let splashController   = SplashWindowController()
    private let startupCoordinator = StartupCoordinator()
    private var mainWindow: NSWindow?
    private var splashShown = false   // fix 4 — guard against multiple splash windows

    /// Secondary (transcript-editor) windows ordered out while locked, so
    /// they can be restored on unlock instead of staying hidden forever.
    private var hiddenSecondaryWindows: [NSWindow] = []
    private var appLockSubscription: AnyCancellable?

    func applicationWillFinishLaunching(_ notification: Notification) {}

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !splashShown else { return }   // fix 4
        splashShown = true

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        print("🖥️ Clio Desktop v\(version) (build \(build))")
        #if DEBUG
        let branch = AppRuntimeInfo.buildInfo()?.branch ?? Bundle.main.infoDictionary?["GitBranch"] as? String ?? "unknown"
        let hash = AppRuntimeInfo.buildInfo()?.hash ?? Bundle.main.infoDictionary?["GitCommitHash"] as? String ?? "unknown"
        print("🧪 Debug runtime: \(branch) @ \(hash)")
        #endif

        print("✅ App delegate did finish launching")

        // Register default values so UserDefaults.standard.integer(forKey:)
        // returns the correct fallback even before the user opens Settings.
        UserDefaults.standard.register(defaults: [
            "transcription.defaultModel":    TranscriptionModel.large.rawValue,
            "transcription.verbatim":        false,
            "transcription.language":        "no",
            "transcription.validateMode":    "warn",
            "transcription.accuracyLevel":   TranscriptionAccuracyLevel.default.rawValue,
            "transcription.autoDiarization": true,
            "transcription.defaultSpeakers": 2,
            "transcription.diarizationEngine": "vibevoice",
            "beta.enabled":                  false,
        ])

        // Ensure storage directories exist
        try? StorageLayout.ensureDirectoriesExist()

        // Bonjour confirmation server + Nearby-Mac (MultipeerConnectivity)
        // advertiser: paused, not deleted. Both require the
        // com.apple.security.network.server entitlement (currently absent —
        // confirmed via codesign -d --entitlements-), and iOS's "Send to
        // Mac" nearby-transfer picker (the only client of either) has been
        // removed for now since its confirmation handshake was never
        // finished. The real, actively-used transfer path is
        // MobileTransferBrowser/MobileTransferClient below, which only
        // needs an outgoing (client) connection. Re-enable these two if the
        // Nearby-Mac flow is revived — see Clio Recorder's
        // NearbyMacTransferService.swift (also currently unused).
        // BonjourConfirmationServer.shared.start()

        // Watch ~/Downloads for recordings AirDropped from Clio Recorder iOS
        // and import them into the library automatically.
        AirDropImportWatcher.shared.start()

        // NearbyTransferAdvertiser.shared.start()

        // 30-day retention: DISABLED until grace period logic is added.
        // Enabling this without a grace period would retroactively delete
        // all pre-existing recordings whose createdAt is older than 30 days,
        // which is destructive for migrated recordings that were never
        // subject to a 30-day policy. The expiry manager itself is ready
        // (RecordingExpiryManager.swift) — it just needs a "policy start
        // date" check so recordings created before the feature was enabled
        // get a fresh 30-day window from their first launch under the new
        // policy, not from their original createdAt.
        // RecordingExpiryManager.shared.checkAndExpire()

        // Ensure the app appears in the Dock and App Switcher
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        // Store and hide the SwiftUI main window — it will be faded in
        // by revealMainWindow() after the splash completes.
        mainWindow = mainWindows().first
        mainWindow?.orderOut(nil)

        // App lock: mandatory, always-on. Registers sleep/screen-lock
        // observers and immediately attempts the first unlock — the app
        // starts locked on every launch (see AppLockManager for why).
        // Wired up only now that `mainWindow` is captured, so the lock
        // subscription's first (synchronous, at-subscribe-time) event
        // never mistakes the not-yet-assigned main window for a
        // secondary window to hide.
        observeAppLockState()
        AppLockManager.shared.start()

        // Show the chromeless splash and kick off startup checks.
        splashController.onDismiss = { [weak self] in self?.revealMainWindow() }
        splashController.show(coordinator: startupCoordinator)

        // Kick off the startup sequence (drives the splash status line).
        Task { await startupCoordinator.runStartupSequence() }

        // Disable NSToolbar user customisation on every window. The
        // chrome trigger we add in `ClioApp.body` (a
        // zero-size `.principal` toolbar item — required for
        // `.windowToolbarStyle(.unified(showsTitle: false))` to
        // engage) keeps surfacing a visible button next to the
        // traffic lights because NSToolbar dresses it up as a
        // display-mode picker. Suppressing customisation removes
        // the picker (and with it the button itself).
        //
        // This is AppKit toolbar configuration. The Design rule-2
        // ban on AppDelegate AppKit work is specifically about four
        // NSWindow properties (titlebarAppearsTransparent,
        // fullSizeContentView, titleVisibility, styleMask) — NSToolbar
        // is a separate object and not on the ban-list. Documented
        // in `Design/README.md` alongside the rest of the chrome
        // pipeline.
        toolbarObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard let window = notification.object as? NSWindow else { return }

            // SwiftUI adds toolbar items asynchronously after the window
            // becomes key, so deferring to the next run-loop pass ensures
            // the sidebar-toggle item exists before we try to remove it.
            // Without this delay the cleanup runs on first launch before
            // the items are populated, leaving the button visible until
            // the next activation cycle.
            DispatchQueue.main.async {
                guard let toolbar = window.toolbar else { return }
                toolbar.allowsUserCustomization = false
                toolbar.autosavesConfiguration = false
                toolbar.displayMode = .iconOnly

                // Diagnostic + corrective: log every toolbar item we see
                // so we can target precisely if the heuristic below
                // doesn't match, then remove anything that looks like a
                // sidebar toggle. Apple keeps these identifiers private
                // ("com.apple.SwiftUI.…" style) so we match heuristically
                // on the substring rather than hard-coding a constant.
                let items = toolbar.items
                if !items.isEmpty {
                    let ids = items.map { $0.itemIdentifier.rawValue }.joined(separator: ", ")
                    print("ARM toolbar items for window \(window.title.isEmpty ? "<untitled>" : window.title): \(ids)")
                }
                for index in stride(from: items.count - 1, through: 0, by: -1) {
                    let id = items[index].itemIdentifier.rawValue
                    if id.localizedCaseInsensitiveContains("togglesidebar")
                        || id.localizedCaseInsensitiveContains("sidebartoggle")
                        || id.localizedCaseInsensitiveContains("sidebartracking")
                        || id.localizedCaseInsensitiveContains("toggle sidebar")
                    {
                        toolbar.removeItem(at: index)
                        print("ARM: removed toolbar item \(id)")
                    }
                }
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        BonjourConfirmationServer.shared.stop()
        AirDropImportWatcher.shared.stop()
        NearbyTransferAdvertiser.shared.stop()
        return true
    }

    /// Frees whisper.cpp's cached Metal-backed contexts before the process
    /// actually exits — see `WhisperCppEngine.shutdown()` for the full
    /// crash this fixes (a real `GGML_ASSERT` abort on normal quit,
    /// confirmed from a live user report and traced to whisper.cpp's own
    /// Metal residency-set cleanup). `WhisperCppEngine` is an actor, so
    /// this can't run synchronously here; `.terminateLater` plus
    /// `NSApp.reply(toApplicationShouldTerminate:)` is the standard macOS
    /// pattern for async cleanup before quit — the app genuinely does not
    /// quit until that reply is sent.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await WhisperCppEngine.shared.shutdown()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Starts the 5-minute idle-lock countdown. Fires whenever the app
    /// loses focus, including brief switches (e.g. a Finder dialog) —
    /// `AppLockManager` only locks if the app is *still* inactive when
    /// the timer elapses, not immediately.
    func applicationWillResignActive(_ notification: Notification) {
        AppLockManager.shared.handleWillResignActive()
    }

    /// Cancels the pending idle-lock countdown if the user returned
    /// before it fired.
    func applicationDidBecomeActive(_ notification: Notification) {
        AppLockManager.shared.handleDidBecomeActive()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows {
            sender.windows.first?.makeKeyAndOrderFront(nil)
        }
        return true
    }

    private func revealMainWindow() {
        guard let win = mainWindow else { return }
        win.alphaValue = 0
        win.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.30
            win.animator().alphaValue = 1
        }
    }

    private func mainWindows() -> [NSWindow] {
        // Fix 3 — filter by identity, not by window level (level can be reset by system)
        NSApp.windows.filter { $0 !== splashController.window && !($0 is NSPanel) }
    }

    // MARK: - App lock window handling

    /// While locked, the main window stays visible (it hosts the
    /// `LockScreenView` overlay itself) but is excluded from screen
    /// recording / Cmd+Tab / Mission Control previews via `sharingType`.
    /// Secondary transcript-editor windows have no lock overlay of their
    /// own, so they're ordered out entirely and restored on unlock.
    private func observeAppLockState() {
        appLockSubscription = AppLockManager.shared.$isLocked
            .removeDuplicates()
            .sink { [weak self] isLocked in
                self?.handleAppLockStateChanged(isLocked)
            }
    }

    private func handleAppLockStateChanged(_ isLocked: Bool) {
        if isLocked {
            mainWindow?.sharingType = .none
            hiddenSecondaryWindows = mainWindows().filter { $0 !== mainWindow && $0.isVisible }
            hiddenSecondaryWindows.forEach { $0.orderOut(nil) }
        } else {
            mainWindow?.sharingType = .readOnly
            hiddenSecondaryWindows.forEach { $0.makeKeyAndOrderFront(nil) }
            hiddenSecondaryWindows.removeAll()
        }
    }
}

// AudioFileManager deleted — all storage now goes through RecordingStore.
// See ADR-1014 and Phase 0 tasks D5/D6.

// MARK: - Glass Effect Helpers
// `glassEffectIfAvailable`, `GlassButtonStyle`, and `HoverButtonStyle` have
// been extracted to `Design/GlassStyles.swift`. See `Design/README.md`.

// MARK: - View Helpers
// `SplitViewIntrospector`, `CursorHostingView`, `CursorTrackingView`, and the
// `View.cursor()` / `View.introspectSplitView()` extensions have been extracted
// to `Utils/ViewHelpers.swift`.

ClioApp.main()
