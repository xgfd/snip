import AppKit
import Darwin
import ScreenCaptureKit
import SnipCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {

    private var statusItem: NSStatusItem?
    private let snipHotkey = Hotkey(id: 1)
    private var backendChangeObserver: NSObjectProtocol?
    private var sigtermSource: DispatchSourceSignal?
    private var lastNotifiedWarningKey: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installSigtermHandler()
        UserDefaults.standard.set(150, forKey: "NSInitialToolTipDelay")
        setUpEditMenu()
        setUpStatusItem()
        ScreenCapture.pruneOldCaptures()
        CLIBackendProvider.pruneOldAttachments()

        snipHotkey.register { Task { @MainActor in OverlayController.shared.toggle() } }

        OverlayController.shared.onSelection = { context in
            ChatPanelController.shared.handleCapturedSelection(context)
        }
        OverlayController.shared.onWillCapture = {
            let shouldPrewarm = !ChatPanelController.shared.isPresented
            ChatPanelController.shared.suspendIfOpenForAdditionalCapture()
            if shouldPrewarm {
                CascadeClient.prewarm()
            }
        }
        OverlayController.shared.onCancel = { restoreFocus in
            ChatPanelController.shared.resumeIfSuspendedAfterCancel(activate: restoreFocus)
        }

        backendChangeObserver = NotificationCenter.default.addObserver(
            forName: .snipActiveBackendDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshConnectionStatusUI(allowToast: false)
                let provider = BackendRegistry.provider(for: CascadeClient.backend)
                await provider.probeConnectionHealth()
            }
        }

        for provider in BackendRegistry.allProviders {
            provider.startConnectionMonitor { [weak self] in
                self?.refreshConnectionStatusUI(allowToast: true)
            }
        }
        refreshConnectionStatusUI(allowToast: false)

        // Trigger real ScreenCaptureKit TCC registration on launch when missing
        // so Snip appears in Screen & System Audio Recording immediately.
        if !Permissions.screenRecordingGranted() {
            Task {
                _ = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        sigtermSource?.cancel()
        sigtermSource = nil
        if let obs = backendChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            backendChangeObserver = nil
        }
        ConnectionToastController.shared.dismiss()
        ChatPanelController.shared.prepareForTermination()
        OverlayController.shared.cancel(restoreFocus: false)
        CascadeClient.shutdownBackends()
    }

    /// Routes SIGTERM (for example from package uninstallers) through
    /// `NSApp.terminate` so `applicationWillTerminate` shuts down backends cleanly.
    ///
    /// Uses a caught no-op handler instead of `SIG_IGN` so POSIX `exec()` resets
    /// `SIGTERM` to `SIG_DFL` in spawned child processes (such as `ssh`), and listens
    /// on a background queue so active modal alerts can be aborted instead of stalling.
    nonisolated static func makeSigtermSource(
        onSignal: @escaping @Sendable () -> Void
    ) -> DispatchSourceSignal {
        Darwin.signal(SIGTERM, { _ in })
        let source = DispatchSource.makeSignalSource(
            signal: SIGTERM,
            queue: DispatchQueue.global(qos: .userInitiated)
        )
        source.setEventHandler(handler: onSignal)
        source.resume()
        return source
    }

    nonisolated static func resetSigtermHandler() {
        Darwin.signal(SIGTERM, SIG_DFL)
    }

    nonisolated static func sendSigtermToSelf() {
        _ = Darwin.kill(Darwin.getpid(), SIGTERM)
    }

    /// Aborts any active modal loop on the main `CFRunLoop` (which services `.modalPanel`
    /// even when `DispatchQueue.main` is blocked inside `runModal`) before scheduling
    /// termination on `DispatchQueue.main` once `runModal()` has unwound.
    nonisolated static func abortModalAndScheduleMainTermination(
        terminate: @escaping @MainActor @Sendable () -> Void = { NSApp.terminate(nil) }
    ) {
        let modes: [CFString] = [
            RunLoop.Mode.modalPanel.rawValue as CFString,
            RunLoop.Mode.eventTracking.rawValue as CFString,
            CFRunLoopMode.commonModes.rawValue,
        ]
        CFRunLoopPerformBlock(CFRunLoopGetMain(), modes as CFArray) {
            MainActor.assumeIsolated {
                if NSApp?.modalWindow != nil {
                    NSApp.abortModal()
                }
            }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                terminate()
            }
        }
    }

    private func installSigtermHandler() {
        sigtermSource = Self.makeSigtermSource {
            Self.abortModalAndScheduleMainTermination()
        }
    }

    private func setUpEditMenu() {
        let mainMenu = NSMenu()
        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        NSApp.mainMenu = mainMenu
    }

    private func setUpStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        rebuildStatusMenu(menu)

        item.menu = menu
        statusItem = item
        updateStatusItemIcon(warning: nil)
    }

    private func updateStatusItemIcon(warning: BackendConnectionWarning?) {
        guard let button = statusItem?.button else { return }
        if let warning {
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
                .applying(.init(paletteColors: [.white, .systemOrange]))
            if let img = NSImage(
                systemSymbolName: "exclamationmark.triangle.fill",
                accessibilityDescription: "Snip — \(warning.summary)"
            )?.withSymbolConfiguration(config) {
                img.isTemplate = false
                button.image = img
            }
            button.toolTip = warning.summary
        } else {
            let img = NSImage(systemSymbolName: "viewfinder", accessibilityDescription: "Snip")
            img?.isTemplate = true
            button.image = img
            button.toolTip = "Snip"
        }
    }

    private func refreshConnectionStatusUI(allowToast: Bool) {
        let activeBackend = CascadeClient.backend
        let provider = BackendRegistry.provider(for: activeBackend)
        let warning = provider.connectionWarning

        updateStatusItemIcon(warning: warning)

        guard let warning else {
            lastNotifiedWarningKey = nil
            ConnectionToastController.shared.dismiss()
            return
        }

        let key = "\(activeBackend.rawValue):\(warning.summary)"
        if allowToast && warning.shouldNotifyUser && lastNotifiedWarningKey != key {
            lastNotifiedWarningKey = key
            if !ChatPanelController.shared.isPresented {
                ConnectionToastController.shared.show(warning: warning) { [weak self] in
                    self?.reconnectActiveBackend()
                }
            }
        }
    }

    private func rebuildStatusMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(withTitle: "Snip  ⌥⌘S", action: #selector(snipNow), keyEquivalent: "").target = self

        let active = CascadeClient.backend
        let activeProvider = BackendRegistry.provider(for: active)
        if let warning = activeProvider.connectionWarning {
            menu.addItem(.separator())
            let warnItem = NSMenuItem(title: "⚠ \(warning.summary)", action: nil, keyEquivalent: "")
            warnItem.isEnabled = false
            warnItem.toolTip = warning.detail ?? warning.summary
            menu.addItem(warnItem)

            let reconnectItem = NSMenuItem(title: "Reconnect", action: #selector(reconnectFromMenu), keyEquivalent: "")
            reconnectItem.target = self
            menu.addItem(reconnectItem)
        }

        let providers = BackendRegistry.availableProviders
        if providers.count > 1 {
            menu.addItem(.separator())
            for provider in providers {
                let menuItem = NSMenuItem(
                    title: provider.statusMenuTitle(),
                    action: #selector(selectBackend(_:)),
                    keyEquivalent: ""
                )
                menuItem.target = self
                menuItem.representedObject = provider.backend.rawValue
                menuItem.state = (active == provider.backend) ? .on : .off
                menu.addItem(menuItem)
            }
        }

        menu.addItem(.separator())
        menu.addItem(withTitle: "Screen Recording Settings…", action: #selector(openSC), keyEquivalent: "").target = self
        menu.addItem(.separator())
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let versionItem = NSMenuItem(title: "Version \(version)", action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        menu.addItem(versionItem)
        menu.addItem(withTitle: "Quit Snip", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    func menuWillOpen(_ menu: NSMenu) {
        CLIBackendProvider.claudeCode.invalidateExecutableCache()
        CLIBackendProvider.codex.invalidateExecutableCache()
        rebuildStatusMenu(menu)
    }

    @objc private func snipNow() { OverlayController.shared.begin() }

    @objc private func reconnectFromMenu() {
        reconnectActiveBackend()
    }

    private func reconnectActiveBackend() {
        let active = CascadeClient.backend
        let provider = BackendRegistry.provider(for: active)
        Task { @MainActor in
            await provider.probeConnectionHealth()
            _ = try? await CascadeClient.listSessions(backend: active, limit: 40, forceRefresh: true)
        }
    }

    @objc private func selectBackend(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let chosen = BackendRegistry.backend(rawValue: raw) else {
            return
        }
        let wasAlreadySelected = (CascadeClient.backend == chosen)
        CascadeClient.backend = chosen
        BackendRegistry.provider(for: chosen).didSelectInStatusMenu(wasAlreadySelected: wasAlreadySelected)
    }

    @objc private func openSC() { Permissions.openScreenRecordingSettings() }
}
