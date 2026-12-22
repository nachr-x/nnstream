import AppKit
import Combine
import NNStreamCoreBridge
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private static let closeWindowMenuItemTag = 48990

    weak var session: StreamSession?
    private weak var mainWindow: NSWindow?
    private var windowObservers: [NSObjectProtocol] = []
    private var appLifecycleObservers: [NSObjectProtocol] = []
    private var isShowingCloseAlert = false
    private var isShowingQuitAlert = false
    private var isEnteringFullScreen = false
    private var isExitingFullScreen = false
    private var pendingExitFullScreenAfterEnter = false
    private var pendingEnterFullScreenAfterExit = false
    private var isTerminatingApp = false
    private var justDismissedCloseSheet = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Prevent AppKit from auto-injecting Dictation / Emoji items into the trimmed Edit menu.
        UserDefaults.standard.set(true, forKey: "NSDisabledDictationMenuItem")
        UserDefaults.standard.set(true, forKey: "NSDisabledCharacterPaletteMenuItem")

        let info = Bundle.main.infoDictionary
        let ver = (info?["CFBundleShortVersionString"] as? String) ?? "dev"
        let build = (info?["CFBundleVersion"] as? String) ?? "0"
        let osVer = ProcessInfo.processInfo.operatingSystemVersionString
        ClientLogger.shared.info("=== nnStream v\(ver) (\(build)) started on macOS \(osVer) ===")
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        installAppLifecycleObservers()
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            for window in NSApp.windows {
                window.makeKeyAndOrderFront(nil)
            }
            if let win = self.resolveMainWindow() {
                self.attachWindow(win)
            }
            self.pruneMainMenu()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let session = session,
              session.isConnected || session.hasPendingWarmVirtualDisplay else {
            return .terminateNow
        }
        guard !isShowingQuitAlert else {
            return .terminateCancel
        }

        isShowingQuitAlert = true
        let l10n = session.l10n

        // Dismiss any active disconnect confirmation sheet before transitioning to quit confirmation.
        if let win = resolveMainWindow(), let sheet = win.attachedSheet {
            win.endSheet(sheet, returnCode: .cancel)
            isShowingCloseAlert = false
        }

        // Release local grabs before showing confirmation while keeping the active stream running.
        if session.isConnected {
            session.showStatsPopover = false
            session.metalView.releaseAllPressedKeys()
            session.metalView.setRelativeMouseMode(false)
        }

        let win = resolveMainWindow()
        DispatchQueue.main.async { [weak self] in
            self?.presentQuitConfirmationAlert(window: win, l10n: l10n)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let session = session {
            session.stopAllWakeMonitoring(clearStatus: true)
            session.stopPresenceMonitoring()
            if session.isConnected {
                session.disconnect(forceRestoreDisplay: true)
            }
        }
        removeWindowObservers()
        removeAppLifecycleObservers()
    }

    func applicationWillUpdate(_ notification: Notification) {
        guard let mainMenu = NSApp.mainMenu else { return }
        for (idx, item) in mainMenu.items.enumerated() {
            if idx == 0 || item.isHidden { continue }
            guard let sub = item.submenu else { continue }
            if isCustomStreamMenu(item: item, submenu: sub)
                || isEditMenu(sub, item: item)
                || isWindowMenu(sub, item: item) {
                continue
            }
            if isHelpMenu(sub, item: item)
                || isFileMenu(sub, item: item)
                || isFormatMenu(sub, item: item)
                || isViewMenu(sub, item: item) {
                pruneMainMenu()
                return
            }
        }
    }

    private func installAppLifecycleObservers() {
        removeAppLifecycleObservers()
        let nc = NotificationCenter.default
        let activeObs = nc.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.session?.setAppForegroundActive(!NSApp.isHidden)
            }
        }
        let resignObs = nc.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.session?.setAppForegroundActive(false)
            }
        }
        let hideObs = nc.addObserver(
            forName: NSApplication.didHideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.session?.setAppForegroundActive(false)
            }
        }
        let unhideObs = nc.addObserver(
            forName: NSApplication.didUnhideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.session?.setAppForegroundActive(NSApp.isActive)
            }
        }
        let menuAddObs = nc.addObserver(
            forName: NSMenu.didAddItemNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            guard Thread.isMainThread else { return }
            MainActor.assumeIsolated {
                guard let self = self,
                      let menu = note.object as? NSMenu,
                      menu === NSApp.mainMenu else {
                    return
                }
                let hiddenNames = self.hideUnwantedTopLevelMenus(in: menu)
                if !hiddenNames.isEmpty {
                    let visibleNames = menu.items.filter { !$0.isHidden }.map { item in
                        let subTitle = item.submenu?.title ?? ""
                        return subTitle.isEmpty ? item.title : subTitle
                    }
                    ClientLogger.shared.info(
                        "Hidden top-level menus: hidden=[\(hiddenNames.joined(separator: ", "))], visible=[\(visibleNames.joined(separator: ", "))]"
                    )
                }
            }
        }
        let screenParamsObs = nc.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.session?.refreshMatchedDisplayDimensions(for: self?.resolveMainWindow()?.screen)
            }
        }
        appLifecycleObservers = [activeObs, resignObs, hideObs, unhideObs, menuAddObs, screenParamsObs]
    }

    private func removeAppLifecycleObservers() {
        let nc = NotificationCenter.default
        for obs in appLifecycleObservers {
            nc.removeObserver(obs)
        }
        appLifecycleObservers.removeAll()
    }

    func attach(session: StreamSession, window: NSWindow? = nil) {
        self.session = session
        session.applyAppearance()
        session.setAppForegroundActive(NSApp.isActive && !NSApp.isHidden)
        session.metalView.onRequestCloseConfirm = { [weak self] in
            self?.requestCloseCurrentWindow()
        }
        session.metalView.onRequestToggleFullScreen = { [weak self] in
            self?.toggleFullScreen()
        }
        session.metalView.onWindowAttached = { [weak self] win in
            self?.attachWindow(win)
        }
        session.metalView.onMouseInteraction = { [weak session] in
            guard let session = session else { return }
            if session.showStatsPopover && !session.pinStatsOverlay {
                session.showStatsPopover = false
            }
        }
        if let win = window ?? resolveMainWindow() {
            attachWindow(win)
        }
        pruneMainMenu()
    }

    func attachWindow(_ window: NSWindow) {
        guard !(window is NSPanel) else { return }
        if mainWindow !== window {
            removeWindowObservers()
            mainWindow = window
            let nc = NotificationCenter.default
            let fullScreenWillEnterObs = nc.addObserver(
                forName: NSWindow.willEnterFullScreenNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.isEnteringFullScreen = true
                }
            }
            let fullScreenEnterObs = nc.addObserver(
                forName: NSWindow.didEnterFullScreenNotification,
                object: window,
                queue: .main
            ) { [weak self, weak window] _ in
                Task { @MainActor in
                    guard let self = self, let win = window else { return }
                    self.isEnteringFullScreen = false
                    self.isExitingFullScreen = false
                    self.session?.isFullScreen = true
                    self.hookCloseButton(for: win)
                    self.pruneMainMenu()
                    if self.pendingExitFullScreenAfterEnter {
                        self.pendingExitFullScreenAfterEnter = false
                        if self.session?.isConnected != true {
                            self.exitFullScreenIfNeeded()
                            return
                        }
                    }
                    if let session = self.session,
                       session.isConnected,
                       win.attachedSheet == nil,
                       !self.isShowingCloseAlert,
                       !self.isShowingQuitAlert {
                        win.makeFirstResponder(session.metalView)
                    }
                }
            }
            let fullScreenWillExitObs = nc.addObserver(
                forName: NSWindow.willExitFullScreenNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.isExitingFullScreen = true
                }
            }
            let fullScreenDidExitObs = nc.addObserver(
                forName: NSWindow.didExitFullScreenNotification,
                object: window,
                queue: .main
            ) { [weak self, weak window] _ in
                Task { @MainActor in
                    guard let self = self, let win = window else { return }
                    self.isEnteringFullScreen = false
                    self.isExitingFullScreen = false
                    self.session?.isFullScreen = false
                    self.hookCloseButton(for: win)
                    self.pruneMainMenu()
                    if self.pendingEnterFullScreenAfterExit {
                        self.pendingEnterFullScreenAfterExit = false
                        if let session = self.session, session.isConnected, session.autoFullScreenOnConnect {
                            self.enterFullScreenIfNeeded()
                            return
                        }
                    }
                    if let session = self.session,
                       session.isConnected,
                       win.attachedSheet == nil,
                       !self.isShowingCloseAlert,
                       !self.isShowingQuitAlert {
                        win.makeFirstResponder(session.metalView)
                    }
                }
            }
            let changeScreenObs = nc.addObserver(
                forName: NSWindow.didChangeScreenNotification,
                object: window,
                queue: .main
            ) { [weak self, weak window] _ in
                Task { @MainActor in
                    self?.session?.refreshMatchedDisplayDimensions(for: window?.screen)
                }
            }
            windowObservers.append(contentsOf: [
                fullScreenWillEnterObs,
                fullScreenEnterObs,
                fullScreenWillExitObs,
                fullScreenDidExitObs,
                changeScreenObs,
            ])
        }
        session?.refreshMatchedDisplayDimensions(for: window.screen)
        session?.isFullScreen = window.styleMask.contains(.fullScreen)
        hookCloseButton(for: window)
    }

    func menuWillOpen(_ menu: NSMenu) {
        if isEditMenu(menu) {
            trimEditMenu(menu)
        } else if isWindowMenu(menu) {
            trimWindowMenu(menu)
        }
    }

    /// Hides unused SwiftUI/AppKit default top-level menus (File, Format, View, Help) in place
    /// instead of removing them, so SwiftUI's menu reconciler does not repeatedly re-insert them.
    @discardableResult
    private func hideUnwantedTopLevelMenus(in mainMenu: NSMenu) -> [String] {
        var hiddenNames: [String] = []
        for (idx, item) in mainMenu.items.enumerated() {
            // Always preserve index 0 (the nnStream application menu).
            if idx == 0 { continue }
            guard let sub = item.submenu else { continue }

            // Preserve our custom Stream control, Edit, and Window menus intact.
            if isCustomStreamMenu(item: item, submenu: sub)
                || isEditMenu(sub, item: item)
                || isWindowMenu(sub, item: item) {
                continue
            }

            let isHelp = isHelpMenu(sub, item: item)
            if isHelp {
                NSApp.helpMenu = nil
            }

            if isHelp
                || isFileMenu(sub, item: item)
                || isFormatMenu(sub, item: item)
                || isViewMenu(sub, item: item) {
                if !item.isHidden {
                    item.isHidden = true
                    let subTitle = sub.title
                    hiddenNames.append(subTitle.isEmpty ? item.title : subTitle)
                }
            }
        }
        return hiddenNames
    }

    /// Hides unused SwiftUI/AppKit default top-level menus (File, Format, View, Help) and trims
    /// Edit / Window down to practical items while keeping Cmd+W routed through our close confirmation guard.
    func pruneMainMenu() {
        guard let mainMenu = NSApp.mainMenu else { return }

        let hiddenNames = hideUnwantedTopLevelMenus(in: mainMenu)

        for (idx, item) in mainMenu.items.enumerated() {
            if idx == 0 || item.isHidden { continue }
            guard let sub = item.submenu else { continue }

            if isCustomStreamMenu(item: item, submenu: sub) {
                continue
            }

            if isEditMenu(sub, item: item) {
                trimEditMenu(sub)
                sub.delegate = self
                continue
            }

            if isWindowMenu(sub, item: item) {
                trimWindowMenu(sub)
                sub.delegate = self
                continue
            }
        }

        if !hiddenNames.isEmpty {
            let visibleNames = mainMenu.items.filter { !$0.isHidden }.map { item in
                let subTitle = item.submenu?.title ?? ""
                return subTitle.isEmpty ? item.title : subTitle
            }
            ClientLogger.shared.info(
                "Hidden top-level menus: hidden=[\(hiddenNames.joined(separator: ", "))], visible=[\(visibleNames.joined(separator: ", "))]"
            )
        }

        recursivelyHookCloseMenu(in: mainMenu)
    }

    private func matchesMenuTitle(_ item: NSMenuItem?, submenu: NSMenu, titles: Set<String>) -> Bool {
        if titles.contains(submenu.title) { return true }
        if let itemTitle = item?.title, titles.contains(itemTitle) { return true }
        return false
    }

    private func isCustomStreamMenu(item: NSMenuItem?, submenu: NSMenu) -> Bool {
        matchesMenuTitle(item, submenu: submenu, titles: ["串流控制", "Stream"])
    }

    private func isWindowMenu(_ menu: NSMenu, item: NSMenuItem? = nil) -> Bool {
        if NSApp.windowsMenu === menu { return true }
        let titles: Set<String> = ["Window", "窗口", "視窗"]
        if matchesMenuTitle(item, submenu: menu, titles: titles) { return true }
        return menu.items.contains { $0.action == #selector(NSWindow.performMiniaturize(_:)) }
    }

    private func isFileMenu(_ menu: NSMenu, item: NSMenuItem? = nil) -> Bool {
        if isWindowMenu(menu, item: item) { return false }
        let titles: Set<String> = ["File", "文件", "檔案"]
        if matchesMenuTitle(item, submenu: menu, titles: titles) { return true }
        return menu.items.contains { $0.action == #selector(NSWindow.performClose(_:)) }
    }

    private func isHelpMenu(_ menu: NSMenu, item: NSMenuItem? = nil) -> Bool {
        if NSApp.helpMenu === menu { return true }
        let titles: Set<String> = ["Help", "帮助", "輔助說明"]
        if matchesMenuTitle(item, submenu: menu, titles: titles) { return true }
        return menu.items.contains { $0.action == #selector(NSApplication.showHelp(_:)) }
    }

    private func isEditMenu(_ menu: NSMenu, item: NSMenuItem? = nil) -> Bool {
        let titles: Set<String> = ["Edit", "编辑", "編輯"]
        if matchesMenuTitle(item, submenu: menu, titles: titles) { return true }
        return menu.items.contains {
            $0.action == #selector(NSText.copy(_:)) || $0.action == #selector(NSText.paste(_:))
        }
    }

    private func isFormatMenu(_ menu: NSMenu, item: NSMenuItem? = nil) -> Bool {
        let titles: Set<String> = ["Format", "格式"]
        if matchesMenuTitle(item, submenu: menu, titles: titles) { return true }
        return menu.items.contains { subItem in
            if let sub = subItem.submenu {
                let subTitles: Set<String> = ["Font", "Text", "字体", "字體", "文本", "文字"]
                if subTitles.contains(sub.title) { return true }
            }
            return subItem.action == #selector(NSFontManager.orderFrontFontPanel(_:))
                || subItem.action == #selector(NSText.alignLeft(_:))
        }
    }

    private func isViewMenu(_ menu: NSMenu, item: NSMenuItem? = nil) -> Bool {
        let titles: Set<String> = ["View", "显示", "顯示方式", "檢視"]
        if matchesMenuTitle(item, submenu: menu, titles: titles) { return true }
        return menu.items.contains { $0.action == #selector(NSWindow.toggleFullScreen(_:)) }
    }

    private func trimEditMenu(_ menu: NSMenu) {
        let allowedSelectors: Set<Selector> = [
            #selector(NSText.cut(_:)),
            #selector(NSText.copy(_:)),
            #selector(NSText.paste(_:)),
            #selector(NSText.delete(_:)),
            #selector(NSResponder.selectAll(_:)),
        ]
        for item in menu.items {
            if item.isSeparatorItem { continue }
            guard let act = item.action, allowedSelectors.contains(act) else {
                menu.removeItem(item)
                continue
            }
        }
        normalizeSeparators(in: menu)
    }

    private func trimWindowMenu(_ menu: NSMenu) {
        for item in menu.items {
            if item.isSeparatorItem { continue }
            if let act = item.action {
                let name = NSStringFromSelector(act)
                if name.contains("Tab")
                    || name == "mergeAllWindows:"
                    || name == "toggleToolbarShown:"
                    || name == "runToolbarCustomizationPalette:" {
                    menu.removeItem(item)
                }
            }
        }

        // Ensure a single managed Close Window (Cmd+W) item lives in Window menu.
        let closeTitle = session?.l10n.menuCloseWindow ?? "Close Window"
        if let existing = menu.items.first(where: { $0.tag == Self.closeWindowMenuItemTag }) {
            existing.title = closeTitle
            existing.target = self
            existing.action = #selector(handleCloseMenuAction(_:))
        } else {
            let closeItem = NSMenuItem(
                title: closeTitle,
                action: #selector(handleCloseMenuAction(_:)),
                keyEquivalent: "w"
            )
            closeItem.keyEquivalentModifierMask = [.command]
            closeItem.target = self
            closeItem.tag = Self.closeWindowMenuItemTag

            if let zoomIdx = menu.items.firstIndex(where: { $0.action == #selector(NSWindow.performZoom(_:)) }) {
                menu.insertItem(closeItem, at: zoomIdx + 1)
            } else if let minIdx = menu.items.firstIndex(where: { $0.action == #selector(NSWindow.performMiniaturize(_:)) }) {
                menu.insertItem(closeItem, at: minIdx + 1)
            } else {
                menu.insertItem(closeItem, at: 0)
            }
        }

        normalizeSeparators(in: menu)
    }

    private func normalizeSeparators(in menu: NSMenu) {
        // Remove leading separators
        while let first = menu.items.first, first.isSeparatorItem {
            menu.removeItem(first)
        }
        // Remove trailing separators
        while let last = menu.items.last, last.isSeparatorItem {
            menu.removeItem(last)
        }
        // Collapse consecutive separators
        var prevWasSep = false
        for item in menu.items {
            if item.isSeparatorItem {
                if prevWasSep {
                    menu.removeItem(item)
                } else {
                    prevWasSep = true
                }
            } else {
                prevWasSep = false
            }
        }
    }

    private func recursivelyHookCloseMenu(in menu: NSMenu) {
        for item in menu.items {
            if item.action == #selector(NSWindow.performClose(_:)) {
                item.target = self
                item.action = #selector(handleCloseMenuAction(_:))
            }
            if let sub = item.submenu {
                recursivelyHookCloseMenu(in: sub)
            }
        }
    }

    private func hookCloseButton(for window: NSWindow) {
        guard let closeButton = window.standardWindowButton(.closeButton) else { return }
        closeButton.target = self
        closeButton.action = #selector(handleCloseButtonAction(_:))
    }

    private func removeWindowObservers() {
        let nc = NotificationCenter.default
        for obs in windowObservers {
            nc.removeObserver(obs)
        }
        windowObservers.removeAll()
    }

    private func resolveMainWindow() -> NSWindow? {
        if let mainWindow = mainWindow {
            return mainWindow
        }
        if let key = NSApp.keyWindow, !(key is NSPanel) {
            return key
        }
        if let main = NSApp.mainWindow, !(main is NSPanel) {
            return main
        }
        return NSApp.windows.first { !($0 is NSPanel) && $0.canBecomeMain }
    }

    @objc private func handleCloseMenuAction(_ sender: Any?) {
        requestCloseCurrentWindow()
    }

    @objc private func handleCloseButtonAction(_ sender: Any?) {
        requestCloseCurrentWindow()
    }

    func requestCloseCurrentWindow() {
        guard let session = session else {
            resolveMainWindow()?.close()
            return
        }

        // Home screen (disconnected): close directly unless a warm virtual display needs teardown confirmation.
        guard session.isConnected else {
            if session.hasPendingWarmVirtualDisplay {
                NSApp.terminate(nil)
            } else {
                resolveMainWindow()?.close()
            }
            return
        }

        guard !isShowingCloseAlert && !isShowingQuitAlert else { return }
        isShowingCloseAlert = true

        session.showStatsPopover = false
        session.metalView.releaseAllPressedKeys()
        session.metalView.setRelativeMouseMode(false)

        let l10n = session.l10n
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = l10n.alertDisconnectTitle
        if session.activeStreamKeepsVirtualDisplayOnDisconnect {
            alert.informativeText = l10n.alertDisconnectKeepVddMessage
        } else if session.activeStreamUsesVirtualDisplay {
            alert.informativeText = l10n.alertDisconnectRestoreMessage
        } else {
            alert.informativeText = l10n.alertDisconnectPlainMessage
        }
        alert.addButton(withTitle: l10n.alertDisconnectConfirm)
        let cancelBtn = alert.addButton(withTitle: l10n.alertCancel)
        cancelBtn.keyEquivalent = "\u{1b}"

        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self = self else { return }
            self.isShowingCloseAlert = false
            guard let session = self.session else { return }
            if response == .alertFirstButtonReturn {
                ClientLogger.shared.info("User confirmed disconnect via close confirmation")
                self.justDismissedCloseSheet = true
                session.disconnect()
            } else if session.isConnected {
                if session.showStatsHud && session.pinStatsOverlay {
                    session.showStatsPopover = true
                }
                DispatchQueue.main.async {
                    session.metalView.window?.makeFirstResponder(session.metalView)
                    session.metalView.restoreRelativeMouseIfNeeded()
                }
            }
        }

        if let win = resolveMainWindow() {
            alert.beginSheetModal(for: win, completionHandler: completion)
        } else {
            completion(alert.runModal())
        }
    }

    /// Toggles macOS native full screen for the main window on both home screen and active streams.
    func toggleFullScreen() {
        guard !isShowingCloseAlert && !isShowingQuitAlert && !isTerminatingApp else { return }
        guard !isEnteringFullScreen && !isExitingFullScreen else { return }
        guard let win = resolveMainWindow(), win.attachedSheet == nil else { return }

        if let session = session, session.isConnected {
            session.metalView.releaseAllPressedKeys()
        }
        win.toggleFullScreen(nil)
    }

    /// Automatically enters macOS native full screen when a stream connects and the global option is enabled.
    func enterFullScreenIfNeeded() {
        pendingExitFullScreenAfterEnter = false
        guard let session = session,
              session.isConnected,
              session.autoFullScreenOnConnect else {
            pendingEnterFullScreenAfterExit = false
            return
        }
        guard !isShowingCloseAlert && !isShowingQuitAlert && !isTerminatingApp else { return }
        guard let win = resolveMainWindow() else { return }

        if isExitingFullScreen {
            pendingEnterFullScreenAfterExit = true
            return
        }

        guard !win.styleMask.contains(.fullScreen), !isEnteringFullScreen else { return }

        // Avoid stealing focus or triggering invalid transitions when the app is hidden, backgrounded, or miniaturized.
        guard NSApp.isActive,
              !NSApp.isHidden,
              win.isVisible,
              !win.isMiniaturized,
              win.attachedSheet == nil else {
            ClientLogger.shared.info("Auto full screen skipped (window not active/visible or sheet attached)")
            return
        }

        isEnteringFullScreen = true
        session.metalView.releaseAllPressedKeys()
        ClientLogger.shared.info("Stream connected with auto full screen enabled: entering full screen")
        win.toggleFullScreen(nil)

        // Safety reset in case AppKit declines or drops the enter full-screen transition.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.isEnteringFullScreen = false
        }
    }

    /// Automatically exits macOS native full screen when returning from an active stream
    /// back to the home screen so the setup panel is shown in its normal window frame.
    func exitFullScreenIfNeeded() {
        pendingEnterFullScreenAfterExit = false
        // Quit flow already owns exiting full screen and termination cleanup.
        guard !isShowingQuitAlert && !isTerminatingApp else {
            justDismissedCloseSheet = false
            return
        }
        guard let win = resolveMainWindow() else {
            justDismissedCloseSheet = false
            return
        }

        let hadSheet = justDismissedCloseSheet || (win.attachedSheet != nil)
        justDismissedCloseSheet = false

        if isEnteringFullScreen {
            pendingExitFullScreenAfterEnter = true
            return
        }

        guard win.styleMask.contains(.fullScreen), !isExitingFullScreen else { return }

        // Wait briefly if a confirmation sheet just dismissed so AppKit does not ignore toggleFullScreen(_:).
        if hadSheet {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self, weak win] in
                guard let self = self, let win = win else { return }
                self.performExitFullScreenWhenReady(window: win, remainingAttempts: 6)
            }
        } else {
            DispatchQueue.main.async { [weak self, weak win] in
                guard let self = self, let win = win else { return }
                self.performExitFullScreenWhenReady(window: win, remainingAttempts: 6)
            }
        }
    }

    private func performExitFullScreenWhenReady(window win: NSWindow, remainingAttempts: Int) {
        guard !isShowingQuitAlert && !isTerminatingApp else { return }
        guard session?.isConnected != true else { return }
        guard win.styleMask.contains(.fullScreen), !isExitingFullScreen else { return }

        if win.attachedSheet != nil && remainingAttempts > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self, weak win] in
                guard let self = self, let win = win else { return }
                self.performExitFullScreenWhenReady(window: win, remainingAttempts: remainingAttempts - 1)
            }
            return
        }

        isExitingFullScreen = true
        ClientLogger.shared.info("Stream disconnected in full screen: exiting full screen for home screen")
        win.toggleFullScreen(nil)

        // Safety reset in case AppKit declines or drops the exit full-screen transition.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.isExitingFullScreen = false
        }
    }

    private func presentQuitConfirmationAlert(window: NSWindow?, l10n: L10n) {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = l10n.alertQuitTitle
        if session?.isConnected == true && session?.activeStreamUsesVirtualDisplay == true {
            alert.informativeText = l10n.alertQuitStreamingWithVddMessage
        } else if session?.isConnected == true {
            alert.informativeText = l10n.alertQuitStreamingMessage
        } else {
            alert.informativeText = l10n.alertQuitWarmVddMessage
        }
        alert.addButton(withTitle: l10n.alertQuitConfirm)
        let cancelBtn = alert.addButton(withTitle: l10n.alertCancel)
        cancelBtn.keyEquivalent = "\u{1b}"

        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self = self else {
                NSApp.reply(toApplicationShouldTerminate: response == .alertFirstButtonReturn)
                return
            }
            let shouldQuit = (response == .alertFirstButtonReturn)
            if shouldQuit {
                self.isTerminatingApp = true
                ClientLogger.shared.info("User confirmed quit: tearing down stream and forcing immediate virtual display restore")
                if let session = self.session, session.isConnected {
                    session.disconnect(forceRestoreDisplay: true)
                    self.isShowingQuitAlert = false
                    NSApp.reply(toApplicationShouldTerminate: true)
                } else if let session = self.session, session.hasPendingWarmVirtualDisplay {
                    session.forceRestoreWarmVirtualDisplayIfNeeded {
                        self.isShowingQuitAlert = false
                        NSApp.reply(toApplicationShouldTerminate: true)
                    }
                } else {
                    self.isShowingQuitAlert = false
                    NSApp.reply(toApplicationShouldTerminate: true)
                }
            } else {
                self.isShowingQuitAlert = false
                ClientLogger.shared.info("Quit cancelled by user")
                if let session = self.session, session.isConnected {
                    if session.showStatsHud && session.pinStatsOverlay {
                        session.showStatsPopover = true
                    }
                    DispatchQueue.main.async {
                        session.metalView.window?.makeFirstResponder(session.metalView)
                        session.metalView.restoreRelativeMouseIfNeeded()
                    }
                }
                NSApp.reply(toApplicationShouldTerminate: false)
            }
        }

        if let win = window, win.isVisible {
            alert.beginSheetModal(for: win, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }

    func confirmDeleteDevice(_ device: DeviceProfile) {
        guard let session = session,
              !session.isConnecting,
              !session.isConnected,
              session.devices.count > 1 else {
            return
        }
        if device.isBlank {
            session.deleteDevice(id: device.id)
            return
        }
        guard !isShowingCloseAlert && !isShowingQuitAlert else { return }

        let l10n = session.l10n
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = l10n.alertDeleteDeviceTitle(device.displayTitle(l10n: l10n))
        alert.informativeText = l10n.alertDeleteDeviceMessage
        let deleteBtn = alert.addButton(withTitle: l10n.alertDeleteConfirm)
        deleteBtn.hasDestructiveAction = true
        let cancelBtn = alert.addButton(withTitle: l10n.alertCancel)
        cancelBtn.keyEquivalent = "\u{1b}"

        let finish: (NSApplication.ModalResponse) -> Void = { [weak session] response in
            if response == .alertFirstButtonReturn {
                session?.deleteDevice(id: device.id)
            }
        }

        if let win = resolveMainWindow(), win.attachedSheet == nil {
            alert.beginSheetModal(for: win, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }

    func confirmPowerAction(_ action: NNPowerAction, for device: DeviceProfile) {
        guard let session = session,
              !session.isConnecting,
              !session.isConnected,
              !isShowingCloseAlert,
              !isShowingQuitAlert,
              !device.trimmedHost.isEmpty,
              session.devicePresence(for: device.id) == .online,
              !session.hasPendingPowerAction(for: device.id) else {
            return
        }

        let isRestart = (action == .restart)
        let l10n = session.l10n
        let displayTitle = device.displayTitle(l10n: l10n)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = isRestart
            ? l10n.alertRestartDeviceTitle(displayTitle)
            : l10n.alertShutdownDeviceTitle(displayTitle)
        alert.informativeText = isRestart
            ? l10n.alertRestartDeviceMessage(device.trimmedHost)
            : l10n.alertShutdownDeviceMessage(device.trimmedHost)
        let confirmBtn = alert.addButton(withTitle: isRestart ? l10n.alertRestartConfirm : l10n.alertShutdownConfirm)
        confirmBtn.hasDestructiveAction = true
        confirmBtn.keyEquivalent = ""
        let cancelBtn = alert.addButton(withTitle: l10n.alertCancel)
        cancelBtn.keyEquivalent = "\u{1b}"

        let showFailureAlert: (String) -> Void = { [weak self, weak session] reason in
            guard let self = self, let session = session else { return }
            let errAlert = NSAlert()
            errAlert.alertStyle = .warning
            errAlert.messageText = isRestart
                ? session.l10n.alertRestartFailedTitle
                : session.l10n.alertShutdownFailedTitle
            errAlert.informativeText = reason
            errAlert.addButton(withTitle: "OK")
            if let win = self.resolveMainWindow(), win.attachedSheet == nil {
                errAlert.beginSheetModal(for: win, completionHandler: nil)
            } else {
                errAlert.runModal()
            }
        }

        let finish: (NSApplication.ModalResponse) -> Void = { [weak session] response in
            if response == .alertFirstButtonReturn {
                session?.performPowerAction(action, for: device.id, onError: showFailureAlert)
            }
        }

        if let win = resolveMainWindow(), win.attachedSheet == nil {
            alert.beginSheetModal(for: win, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }

    func clearTextFocus() {
        guard let win = resolveMainWindow() else { return }
        win.makeFirstResponder(nil)
    }
}

/// Narrow menu-bar state mirror so high-frequency StreamSession updates (1 Hz stats, presence polls)
/// do not invalidate NNStreamApp.body or trigger SwiftUI .commands / NSMenu reconciliation.
@MainActor
final class MenuCommandState: ObservableObject {
    @Published private(set) var appLanguage: AppLanguage
    @Published private(set) var isConnected: Bool
    @Published private(set) var isFullScreen: Bool
    @Published private(set) var relativeMouseActive: Bool
    @Published private(set) var showStatsHud: Bool
    @Published private(set) var clipboardSyncEnabled: Bool
    @Published private(set) var hostSupportsClipboardText: Bool
    @Published private(set) var muteHostAudio: Bool
    @Published private(set) var hostHasVirtualAudio: Bool
    @Published private(set) var autoFullScreenOnConnect: Bool
    @Published private(set) var preserveAspectRatio: Bool
    @Published private(set) var tripleBufferingEnabled: Bool

    let session: StreamSession
    private var cancellables: Set<AnyCancellable> = []

    convenience init() {
        self.init(session: StreamSession())
    }

    init(session: StreamSession) {
        self.session = session
        self.appLanguage = session.appLanguage
        self.isConnected = session.isConnected
        self.isFullScreen = session.isFullScreen
        self.relativeMouseActive = session.relativeMouseActive
        self.showStatsHud = session.showStatsHud
        self.clipboardSyncEnabled = session.clipboardSyncEnabled
        self.hostSupportsClipboardText = session.hostSupportsClipboardText
        self.muteHostAudio = session.muteHostAudio
        self.hostHasVirtualAudio = session.hostHasVirtualAudio
        self.autoFullScreenOnConnect = session.autoFullScreenOnConnect
        self.preserveAspectRatio = session.preserveAspectRatio
        self.tripleBufferingEnabled = session.tripleBufferingEnabled

        session.$appLanguage.removeDuplicates().dropFirst()
            .sink { [weak self] in self?.appLanguage = $0 }.store(in: &cancellables)
        session.$isConnected.removeDuplicates().dropFirst()
            .sink { [weak self] in self?.isConnected = $0 }.store(in: &cancellables)
        session.$isFullScreen.removeDuplicates().dropFirst()
            .sink { [weak self] in self?.isFullScreen = $0 }.store(in: &cancellables)
        session.$relativeMouseActive.removeDuplicates().dropFirst()
            .sink { [weak self] in self?.relativeMouseActive = $0 }.store(in: &cancellables)
        session.$showStatsHud.removeDuplicates().dropFirst()
            .sink { [weak self] in self?.showStatsHud = $0 }.store(in: &cancellables)
        session.$clipboardSyncEnabled.removeDuplicates().dropFirst()
            .sink { [weak self] in self?.clipboardSyncEnabled = $0 }.store(in: &cancellables)
        session.$hostSupportsClipboardText.removeDuplicates().dropFirst()
            .sink { [weak self] in self?.hostSupportsClipboardText = $0 }.store(in: &cancellables)
        session.$muteHostAudio.removeDuplicates().dropFirst()
            .sink { [weak self] in self?.muteHostAudio = $0 }.store(in: &cancellables)
        session.$hostHasVirtualAudio.removeDuplicates().dropFirst()
            .sink { [weak self] in self?.hostHasVirtualAudio = $0 }.store(in: &cancellables)
        session.$autoFullScreenOnConnect.removeDuplicates().dropFirst()
            .sink { [weak self] in self?.autoFullScreenOnConnect = $0 }.store(in: &cancellables)
        session.$preserveAspectRatio.removeDuplicates().dropFirst()
            .sink { [weak self] in self?.preserveAspectRatio = $0 }.store(in: &cancellables)
        session.$tripleBufferingEnabled.removeDuplicates().dropFirst()
            .sink { [weak self] in self?.tripleBufferingEnabled = $0 }.store(in: &cancellables)
    }

    var l10n: L10n { L10n(isChinese: appLanguage.isChinese) }
}

@main
struct NNStreamApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var menuState = MenuCommandState()

    var body: some Scene {
        let session = menuState.session
        let l10n = menuState.l10n
        WindowGroup("nnStream") {
            ContentView(session: session, appDelegate: appDelegate)
                .frame(minWidth: 960, minHeight: 620)
                .onAppear {
                    NSApp.setActivationPolicy(.regular)
                    NSApp.activate(ignoringOtherApps: true)
                    DispatchQueue.main.async {
                        appDelegate.attach(session: session)
                    }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1080, height: 740)
        .commands {
            // Remove unused default SwiftUI command groups for this single-session streaming app.
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .saveItem) {}
            CommandGroup(replacing: .printItem) {}
            CommandGroup(replacing: .importExport) {}
            CommandGroup(replacing: .undoRedo) {}
            CommandGroup(replacing: .textFormatting) {}
            CommandGroup(replacing: .toolbar) {}
            CommandGroup(replacing: .sidebar) {}
            CommandGroup(replacing: .help) {}
            CommandGroup(replacing: .appSettings) {
                Button(l10n.menuGlobalSettings) {
                    session.hostEditor.dismiss()
                    session.globalSettings.open()
                }
                .keyboardShortcut(",", modifiers: [.command])
                .disabled(menuState.isConnected)
            }

            CommandMenu(l10n.menuStreamControl) {
                Button(menuState.relativeMouseActive ? l10n.menuExitMouseLock : l10n.menuEnterMouseLock) {
                    session.metalView.setRelativeMouseMode(!session.relativeMouseActive)
                }
                .keyboardShortcut("g", modifiers: [.command, .option])
                .disabled(!menuState.isConnected)

                Button(l10n.menuShowStats) {
                    if session.showStatsHud {
                        session.toggleStatsPopover()
                    } else {
                        session.statusBar.togglePopover(nil)
                    }
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(!menuState.isConnected)

                Button(l10n.menuRequestIdr) {
                    session.core.requestIdr()
                }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(!menuState.isConnected)

                Button(l10n.menuDisconnect) {
                    session.disconnect()
                }
                .keyboardShortcut("e", modifiers: [.command, .option])
                .disabled(!menuState.isConnected)

                Button(menuState.isFullScreen ? l10n.menuExitFullScreen : l10n.menuEnterFullScreen) {
                    appDelegate.toggleFullScreen()
                }
                .keyboardShortcut("f", modifiers: [.control, .command])

                Toggle(
                    l10n.menuShowHud,
                    isOn: Binding(
                        get: { menuState.showStatsHud },
                        set: { enabled in
                            session.showStatsHud = enabled
                        }
                    )
                )
                .keyboardShortcut("o", modifiers: [.command, .option])

                Toggle(
                    l10n.menuClipboardSync,
                    isOn: Binding(
                        get: { menuState.isConnected ? (menuState.clipboardSyncEnabled && menuState.hostSupportsClipboardText) : menuState.clipboardSyncEnabled },
                        set: { session.setClipboardSyncEnabledLive($0) }
                    )
                )
                .disabled(menuState.isConnected && !menuState.hostSupportsClipboardText)

                Toggle(
                    l10n.menuMuteHostAudio,
                    isOn: Binding(
                        get: { menuState.isConnected ? (menuState.muteHostAudio && menuState.hostHasVirtualAudio) : menuState.muteHostAudio },
                        set: { session.setMuteHostAudioLive($0) }
                    )
                )
                .disabled(menuState.isConnected && !menuState.hostHasVirtualAudio)

                Toggle(
                    l10n.menuAutoFullScreen,
                    isOn: Binding(
                        get: { menuState.autoFullScreenOnConnect },
                        set: { session.autoFullScreenOnConnect = $0 }
                    )
                )

                Toggle(
                    l10n.menuPreserveAspectRatio,
                    isOn: Binding(
                        get: { menuState.preserveAspectRatio },
                        set: { enabled in
                            session.preserveAspectRatio = enabled
                            ClientLogger.shared.info("Preserve aspect ratio set to \(enabled ? "ON (letterbox)" : "OFF (stretch)")")
                        }
                    )
                )

                Toggle(
                    l10n.menuTripleBuffering,
                    isOn: Binding(
                        get: { menuState.tripleBufferingEnabled },
                        set: { enabled in
                            session.tripleBufferingEnabled = enabled
                            ClientLogger.shared.info("Metal triple buffering set to \(enabled ? "ON (3 drawables)" : "OFF (2 drawables)")")
                        }
                    )
                )

                Divider()

                Button(l10n.menuOpenLog) {
                    ClientLogger.shared.openLogFile()
                }
            }
        }
    }
}

@MainActor
final class StatusBarController: NSObject, NSPopoverDelegate {
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private weak var session: StreamSession?

    func update(connected: Bool, session: StreamSession) {
        self.session = session
        if connected {
            if let existing = statusItem {
                existing.button?.toolTip = session.l10n.statusBarTooltip
                return
            }
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            if let button = item.button {
                button.image = NSImage(systemSymbolName: "display", accessibilityDescription: "nnStream")
                button.image?.isTemplate = true
                button.toolTip = session.l10n.statusBarTooltip
                button.target = self
                button.action = #selector(togglePopover(_:))
            }
            let pop = NSPopover()
            pop.behavior = .transient
            pop.delegate = self
            pop.contentViewController = NSHostingController(
                rootView: StreamStatsPopover(session: session, showPinButton: false)
            )
            self.statusItem = item
            self.popover = pop
        } else {
            popover?.performClose(nil)
            popover = nil
            if let item = statusItem {
                NSStatusBar.system.removeStatusItem(item)
                statusItem = nil
            }
        }
    }

    @objc func togglePopover(_ sender: AnyObject?) {
        guard let pop = popover, let button = statusItem?.button else { return }
        if pop.isShown {
            pop.performClose(sender)
        } else {
            pop.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    func popoverDidClose(_ notification: Notification) {
        guard let session = session, session.isConnected else { return }
        DispatchQueue.main.async {
            session.metalView.window?.makeFirstResponder(session.metalView)
        }
    }
}

struct ContentView: View {
    @ObservedObject var session: StreamSession
    let appDelegate: AppDelegate

    private var l10n: L10n { session.l10n }

    var body: some View {
        Group {
            if session.isConnected {
                ZStack(alignment: .topLeading) {
                    MetalStreamView(viewRef: session.metalView)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if session.showStatsHud {
                        VStack(alignment: .leading, spacing: 8) {
                            Button {
                                session.toggleStatsPopover()
                            } label: {
                                minimalHudPill
                            }
                            .buttonStyle(.plain)
                            .help(l10n.hudPillTooltip)

                            if session.showStatsPopover {
                                StreamStatsPopover(session: session, showPinButton: true)
                                    .background(
                                        VisualEffectBackground(material: .hudWindow, cornerRadius: 12)
                                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .strokeBorder(
                                                LinearGradient(
                                                    colors: [.white.opacity(0.24), .white.opacity(0.08)],
                                                    startPoint: .top,
                                                    endPoint: .bottom
                                                ),
                                                lineWidth: 0.75
                                            )
                                    )
                                    .shadow(color: .black.opacity(0.35), radius: 16, x: 0, y: 8)
                                    .environment(\.colorScheme, .dark)
                            }
                        }
                        .padding(12)
                        .allowsHitTesting(!session.relativeMouseActive)
                    }
                }
                .background(Color.black.ignoresSafeArea())
            } else {
                HomeSetupView(
                    session: session,
                    hostEditor: session.hostEditor,
                    globalSettings: session.globalSettings,
                    gamepadManager: session.gamepadManager,
                    appDelegate: appDelegate
                )
            }
        }
        .navigationTitle(session.isConnected ? "nnStream · \(session.activeSessionDisplayName)" : "nnStream")
        .onChange(of: session.isConnected) { wasConnected, connected in
            if connected {
                session.hostEditor.dismiss()
                session.globalSettings.dismiss()
            } else {
                session.showStatsPopover = false
            }
            session.statusBar.update(connected: connected, session: session)
            DispatchQueue.main.async {
                appDelegate.pruneMainMenu()
                if !wasConnected && connected && session.autoFullScreenOnConnect {
                    appDelegate.enterFullScreenIfNeeded()
                } else if wasConnected && !connected {
                    appDelegate.exitFullScreenIfNeeded()
                }
            }
        }
        .onChange(of: session.appLanguage) { _, _ in
            DispatchQueue.main.async {
                appDelegate.pruneMainMenu()
            }
        }
        .onChange(of: session.showStatsPopover) { _, shown in
            if !shown && session.isConnected {
                DispatchQueue.main.async {
                    session.metalView.window?.makeFirstResponder(session.metalView)
                }
            }
        }
        .onChange(of: session.selectedDeviceId) { _, _ in
            DispatchQueue.main.async {
                appDelegate.clearTextFocus()
            }
        }
    }

    private var minimalHudPill: some View {
        ZStack {
            // Reserve full-width pill sizing so digit changes do not resize the capsule.
            hudMetricsRow(fpsText: "120 FPS", latencyText: "12.4 ms", bitrateText: "200 Mbps")
                .hidden()
                .accessibilityHidden(true)

            hudMetricsRow(
                fpsText: String(format: "%.0f FPS", session.stats.fps),
                latencyText: session.formattedTotalLatency,
                bitrateText: String(format: "%.0f Mbps", session.stats.bitrateMbps)
            )
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .foregroundStyle(.white.opacity(0.96))
        .shadow(color: .black.opacity(0.35), radius: 1.5, x: 0, y: 0.5)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
            VisualEffectBackground(material: .hudWindow, isCapsule: true)
                .clipShape(Capsule())
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.28), .white.opacity(0.10)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.75
                )
        )
        .shadow(color: .black.opacity(0.28), radius: 8, x: 0, y: 3)
        .environment(\.colorScheme, .dark)
    }

    private func hudMetricsRow(fpsText: String, latencyText: String, bitrateText: String) -> some View {
        HStack(spacing: 8) {
            Text(fpsText)
            Text("·")
                .foregroundStyle(.white.opacity(0.55))
            Text(latencyText)
            Text("·")
                .foregroundStyle(.white.opacity(0.55))
            Text(bitrateText)
            if session.relativeMouseActive {
                Text("·")
                    .foregroundStyle(.white.opacity(0.55))
                Image(systemName: "computermouse.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.green)
            }
        }
    }

}
private final class RoundedVisualEffectView: NSVisualEffectView {
    var cornerRadius: CGFloat = 0
    var isCapsule: Bool = false

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func layout() {
        super.layout()
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerCurve = .continuous
        layer?.cornerRadius = isCapsule ? (bounds.height * 0.5) : cornerRadius
    }
}

private struct VisualEffectBackground: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    var cornerRadius: CGFloat = 0
    var isCapsule: Bool = false

    func makeNSView(context: Context) -> RoundedVisualEffectView {
        let view = RoundedVisualEffectView()
        view.material = material
        view.blendingMode = .withinWindow
        view.state = .active
        view.appearance = NSAppearance(named: .darkAqua)
        view.cornerRadius = cornerRadius
        view.isCapsule = isCapsule
        return view
    }

    func updateNSView(_ nsView: RoundedVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = .withinWindow
        nsView.state = .active
        nsView.appearance = NSAppearance(named: .darkAqua)
        nsView.cornerRadius = cornerRadius
        nsView.isCapsule = isCapsule
        nsView.needsLayout = true
    }
}

private struct StreamStatsPopover: View {
    @ObservedObject var session: StreamSession
    let showPinButton: Bool

    init(session: StreamSession, showPinButton: Bool = false) {
        self.session = session
        self.showPinButton = showPinButton
    }

    private var l10n: L10n { session.l10n }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.serverGpuName.isEmpty ? session.hostAddress : session.serverGpuName)
                        .font(.headline)
                        .lineLimit(1)
                    Text(session.activeModeSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)

                if showPinButton {
                    Button {
                        session.pinStatsOverlay.toggle()
                        DispatchQueue.main.async {
                            session.metalView.window?.makeFirstResponder(session.metalView)
                        }
                    } label: {
                        Image(systemName: session.pinStatsOverlay ? "pin.fill" : "pin")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(session.pinStatsOverlay ? Color.accentColor : Color.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(session.pinStatsOverlay ? l10n.popoverUnpinTooltip : l10n.popoverPinTooltip)
                }
            }

            Divider()

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow {
                    metricCell(title: l10n.metricFps, value: String(format: "%.0f FPS", session.stats.fps))
                    metricCell(title: l10n.metricBitrate, value: String(format: "%.1f Mbps", session.stats.bitrateMbps))
                }
                GridRow {
                    metricCell(title: l10n.metricTotalLatency, value: session.formattedTotalLatency)
                    metricCell(title: l10n.metricRtt, value: String(format: "%.2f ms", session.stats.rttMs))
                }
                GridRow {
                    metricCell(title: l10n.metricHostEncode, value: String(format: "%.2f ms", session.stats.hostEncodeMs))
                    metricCell(title: l10n.metricLocalDecode, value: String(format: "%.2f ms", session.stats.decodeMs))
                }
                GridRow {
                    metricCell(
                        title: l10n.metricPacketLoss,
                        value: String(format: "%.1f%%", session.stats.packetLossPercent)
                    )
                    metricCell(
                        title: l10n.metricFecDropped,
                        value: "\(session.stats.fecRecoveredStripes) / \(session.stats.droppedFrames)"
                    )
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(l10n.popoverBrightness)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(String(format: "%.2fx", session.brightnessScale))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Slider(value: $session.brightnessScale, in: 0.7...1.5, step: 0.05)
                    .controlSize(.small)
                    .onChange(of: session.brightnessScale) { _, newVal in
                        session.metalView.updateColorCalibration(
                            sdrWhiteNits: Float(session.hostSdrWhiteNits),
                            brightnessScale: Float(newVal)
                        )
                    }
            }

            HStack(spacing: 8) {
                Toggle(l10n.popoverShowPill, isOn: $session.showStatsHud)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                Spacer()
                Button(l10n.popoverRequestIdr) {
                    session.core.requestIdr()
                    DispatchQueue.main.async {
                        session.metalView.window?.makeFirstResponder(session.metalView)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Divider()

            Button {
                session.showStatsPopover = false
                session.disconnect()
            } label: {
                HStack {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                    Text(l10n.menuDisconnect)
                    Spacer()
                    Text("⌥⌘E")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
        }
        .padding(14)
        .frame(width: 280)
    }

    private func metricCell(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.callout, design: .monospaced))
                .fontWeight(.medium)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
