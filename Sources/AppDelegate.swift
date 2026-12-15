import Cocoa
import UniformTypeIdentifiers
import WebKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {

    private(set) static var shared: AppDelegate!

    /// Override with: defaults write com.kushmodi.rocket Homepage "https://example.com"
    static var homepage: URL {
        if let custom = UserDefaults.standard.string(forKey: "Homepage"), let url = URL(string: custom) {
            return url
        }
        return URL(string: "https://www.google.com")!
    }

    private var controllers: [BrowserWindowController] = []
    private let bookmarksMenu = NSMenu(title: "Bookmarks")
    private let suggestionsMenu = NSMenu(title: "New Tab Suggestions")
    private let securityMenu = NSMenu(title: "Download Scanning")
    private let passwordsMenu = NSMenu(title: "Passwords")
    private let activityMenu = NSMenu(title: "Tab Activity")
    private let readAloudMenu = NSMenu(title: "Read Aloud")
    private let watchesMenu = NSMenu(title: "Watches")
    private let compareMenu = NSMenu(title: "Compare")
    /// The launch notification for changed watches, held while it is on screen.
    private var watchPopover: NSPopover?
    /// Recently closed tabs, newest last — the ⇧⌘T stack.
    private var closedTabs: [(url: URL, title: String?)] = []
    /// The session as it was at launch, read once and kept.
    ///
    /// It cannot be re-read from disk on demand: the live session overwrites
    /// session.json within seconds of launch, so by the time anyone reaches
    /// "Reopen Last Session" the file describes the empty tab they are looking at.
    /// Holding the launch-time copy in memory keeps the command working all run.
    private var previousSession: SavedSession?

    override init() {
        super.init()
        AppDelegate.shared = self
    }

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = true
        NSApp.mainMenu = buildMainMenu()

        IncognitoSession.purgeLeftoverStores()
        // Picks up a key file (project folder or Application Support) into the keychain.
        VirusTotal.importKeyFromFileIfAvailable()

        observePasswordLockTriggers()
        // The manager window knows nothing about tabs; opening a site goes through here.
        PasswordsWindowController.openURL = { [weak self] url in
            guard let self else { return }
            if let front = self.frontNormalBrowserController {
                front.openInNewTab(url)
            } else {
                self.openNewWindow(url: url)
            }
        }

        ContentBlocker.shared.applyToAllWebViews = { [weak self] in
            guard let self else { return }
            for controller in self.controllers {
                ContentBlocker.shared.apply(to: controller.webView, isIncognito: controller.isPrivate)
                controller.webView.reload()
            }
        }
        ContentBlocker.shared.prepare { [weak self] in
            guard let self else { return }
            for controller in self.controllers {
                ContentBlocker.shared.apply(to: controller.webView, isIncognito: controller.isPrivate)
            }
        }

        SuggestionEngine.shared.retrainIfDue { [weak self] trained in
            if trained { self?.reloadNewTabPages() }
        }

        // MCP for AI agents. Incognito is filtered right here so no tool can see it.
        AgentServer.shared.context = AgentContext(
            tabs: { [weak self] in self?.controllers.filter { !$0.isPrivate } ?? [] },
            front: { [weak self] in self?.frontNormalBrowserController },
            open: { [weak self] url in
                guard let self else { fatalError("app delegate gone") }
                if let front = self.frontNormalBrowserController { return front.openInNewTab(url) }
                return self.openNewWindow(url: url)
            })
        if AgentServer.isEnabled { AgentServer.shared.start() }

        // A few syscalls per tab. It has to run whether or not anyone is looking,
        // because a CPU rate is a difference between two samples.
        let sampler = Timer.scheduledTimer(withTimeInterval: TabActivity.sampleInterval,
                                           repeats: true) { [weak self] _ in
            guard let self else { return }
            TabActivity.refresh(pids: self.controllers.compactMap { TabActivity.processID(of: $0.webView) })
        }
        sampler.tolerance = 10

        // Watched values. The timer only decides *when* a watch is due; the interval
        // that matters is the per-watch one, and the shortest of those is an hour.
        let watcher = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in
            PageWatchChecker.shared.checkDue()
        }
        watcher.tolerance = 60
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
            PageWatchChecker.shared.checkDue()
        }
        NotificationCenter.default.addObserver(forName: .watchesDidChange, object: nil,
                                               queue: .main) { [weak self] _ in
            let unread = PageWatchStore.shared.unreadCount
            NSApp.dockTile.badgeLabel = unread > 0 ? "\(unread)" : nil
            self?.reloadComparisonPages()
        }
        NotificationCenter.default.addObserver(forName: .comparisonLeaderChanged, object: nil,
                                               queue: .main) { [weak self] notification in
            self?.announceLeaderChange(notification)
        }
        let unread = PageWatchStore.shared.unreadCount
        NSApp.dockTile.badgeLabel = unread > 0 ? "\(unread)" : nil

        previousSession = SessionStore.shared.load()
        // ⇧⌘T picks up where the last run left off, not from an empty stack.
        closedTabs = (previousSession?.closedTabs ?? []).compactMap { tab in
            URL(string: tab.url).map { (url: $0, title: tab.title) }
        }

        if SessionStore.restoresOnLaunch, let session = previousSession, !session.isEmpty {
            restore(session)
        } else {
            openNewWindow(url: nil)
        }

        // Don't steal focus when launched hidden (e.g. `open -gj` for background testing).
        if !NSApp.isHidden {
            NSApp.activate()
        }
        // After the window is actually on screen: a popover has nothing to hang from
        // until then.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.announceWatchChanges()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        SuggestionEngine.shared.retrainIfDue { [weak self] trained in
            if trained { self?.reloadNewTabPages() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        PasswordStore.shared.lockNow()
        HistoryStore.shared.flush()
        SessionStore.shared.flush { currentSessionSnapshot() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { openNewWindow(url: nil) }
        return true
    }

    /// Links opened from other apps (Rocket can be chosen as the default browser).
    /// Always routed to a normal window — a link from Mail must never land in
    /// (or be influenced by) someone's incognito session.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if let front = frontNormalBrowserController {
                front.openInNewTab(url)
            } else {
                openNewWindow(url: url)
            }
        }
    }

    // MARK: - Window management

    var frontBrowserController: BrowserWindowController? {
        (NSApp.keyWindow?.windowController as? BrowserWindowController)
            ?? (NSApp.mainWindow?.windowController as? BrowserWindowController)
            ?? controllers.last
    }

    var frontNormalBrowserController: BrowserWindowController? {
        if let front = frontBrowserController, !front.isPrivate { return front }
        return controllers.last { !$0.isPrivate }
    }

    @discardableResult
    func openNewWindow(url: URL?,
                       configuration: WKWebViewConfiguration? = nil,
                       incognitoSession: IncognitoSession? = nil) -> BrowserWindowController {
        let controller = BrowserWindowController(
            configuration: configuration ?? BrowserWindowController.makeConfiguration(),
            incognitoSession: incognitoSession)
        register(controller)
        controller.showWindow(nil)
        if let url {
            controller.load(url)
        } else {
            controller.openNewTabPage()
        }
        return controller
    }

    /// Finds the controller owning a web view — used to route new tab page messages
    /// back to the tab that actually sent them.
    func controller(for webView: WKWebView) -> BrowserWindowController? {
        controllers.first { $0.webView === webView }
    }

    func register(_ controller: BrowserWindowController) {
        controllers.append(controller)
    }

    func unregister(_ controller: BrowserWindowController) {
        controllers.removeAll { $0 === controller }
    }

    // MARK: - Session

    /// Walks the live windows in the order they are shown — tab groups in the order
    /// their first tab was registered, tabs in tab-bar order — and reduces them to the
    /// plain values `SessionSnapshot` filters. Incognito windows and blank start pages
    /// are dropped there, not here.
    func currentSessionSnapshot() -> SavedSession {
        var entries: [SessionSnapshot.Entry] = []
        var emitted = Set<ObjectIdentifier>()
        var nextGroupKey = 0

        for controller in controllers {
            guard let window = controller.window,
                  !emitted.contains(ObjectIdentifier(controller)) else { continue }
            let groupKey = nextGroupKey
            nextGroupKey += 1

            // tabGroup.windows is the tab bar's own order; a lone window has no group.
            for tabWindow in window.tabGroup?.windows ?? [window] {
                guard let tabController = tabWindow.windowController as? BrowserWindowController,
                      controllers.contains(where: { $0 === tabController }),
                      emitted.insert(ObjectIdentifier(tabController)).inserted else { continue }
                entries.append(SessionSnapshot.Entry(
                    url: tabController.webView.url?.absoluteString ?? "",
                    title: tabController.webView.title,
                    groupKey: groupKey,
                    isPrivate: tabController.isPrivate,
                    isNewTabPage: NewTabPage.isNewTabURL(tabController.webView.url)))
            }
        }

        let closed = closedTabs.map { SessionTab(url: $0.url.absoluteString, title: $0.title) }
        return SessionSnapshot.build(from: entries, closedTabs: closed)
    }

    /// Called as tabs navigate and close. The write itself is debounced inside the
    /// store, and the snapshot is taken when the timer fires rather than now.
    func scheduleSessionSave() {
        SessionStore.shared.scheduleSave { [weak self] in
            self?.currentSessionSnapshot()
                ?? SavedSession(windows: [], closedTabs: [], savedAt: Date())
        }
    }

    /// Reopens a saved session: one window per saved window, its tabs in order.
    private func restore(_ session: SavedSession) {
        for savedWindow in session.windows {
            var host: BrowserWindowController?
            for tab in savedWindow.tabs {
                guard let url = URL(string: tab.url) else { continue }
                if let host {
                    host.openInNewTab(url)
                } else {
                    host = openNewWindow(url: url)
                }
            }
        }
        // A session of nothing but unparseable URLs must not leave a browser with no
        // window at all — there would be no way back except the Dock icon.
        if controllers.isEmpty {
            openNewWindow(url: nil)
        }
    }

    @objc func reopenLastSession(_ sender: Any?) {
        guard let previousSession, !previousSession.isEmpty else { return }
        restore(previousSession)
    }

    @objc func toggleSessionRestore(_ sender: Any?) {
        SessionStore.restoresOnLaunch.toggle()
    }

    // MARK: - AI agents

    @objc func toggleAgentAccess(_ sender: Any?) {
        AgentServer.isEnabled.toggle()
        if AgentServer.isEnabled { AgentServer.shared.start() } else { AgentServer.shared.stop() }
    }

    @objc func copyClaudeCodeSetup(_ sender: Any?) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(AgentServer.claudeCodeSetupCommand, forType: .string)
    }

    @objc func copyCodexSetup(_ sender: Any?) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(AgentServer.codexSetupSnippet, forType: .string)
    }

    // MARK: - Passwords

    @objc func showPasswordsWindow(_ sender: Any?) {
        PasswordsWindowController.shared.show()
    }

    @objc func importPasswords(_ sender: Any?) {
        PasswordFlows.importCSV(from: NSApp.keyWindow)
    }

    @objc func importChromePasswords(_ sender: Any?) {
        PasswordFlows.importFromChrome(from: NSApp.keyWindow)
    }

    @objc func exportPasswords(_ sender: Any?) {
        PasswordFlows.exportCSV(from: NSApp.keyWindow)
    }

    @objc func lockPasswords(_ sender: Any?) {
        PasswordStore.shared.lockNow()
    }

    @objc func togglePasswordAutofill(_ sender: Any?) {
        PasswordFlows.autofillEnabled.toggle()
    }

    @objc func togglePasswordSaving(_ sender: Any?) {
        PasswordFlows.offersToSave.toggle()
    }

    @objc func togglePasswordSubmit(_ sender: Any?) {
        PasswordFlows.submitsAfterFill.toggle()
    }

    @objc func setPasswordsLockAfter(_ sender: NSMenuItem) {
        PasswordFlows.lockAfterSeconds = sender.tag
    }

    @objc func changeRecoveryKey(_ sender: Any?) {
        PasswordFlows.changeRecoveryKey(from: NSApp.keyWindow)
    }

    @objc func restorePasswords(_ sender: Any?) {
        PasswordFlows.promptRestore(from: NSApp.keyWindow) { _ in }
    }

    /// The decrypted vault key never survives the Mac going to sleep, the screen
    /// locking, or the session switching away — whatever "Require Authentication" says.
    private func observePasswordLockTriggers() {
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification,
                     NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { _ in
                PasswordStore.shared.lockNow()
            }
        }
        // Once per launch: every save re-detects it, and one warning is enough to act on.
        var warnedRecoveryDamaged = false
        NotificationCenter.default.addObserver(forName: .passwordRecoveryDamaged, object: nil, queue: .main) { _ in
            guard !warnedRecoveryDamaged else { return }
            warnedRecoveryDamaged = true
            PasswordFlows.warnRecoveryDamaged(in: NSApp.keyWindow)
        }
        // Not posted on the workspace centre: screen lock is a distributed notification.
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { _ in
            PasswordStore.shared.lockNow()
        }
    }

    // MARK: - History window

    @objc func showHistoryWindow(_ sender: Any?) {
        HistoryWindowController.shared.show()
    }

    // MARK: - Actions

    @objc func newWindow(_ sender: Any?) {
        openNewWindow(url: nil)
    }

    /// Each incognito window starts its own session: a fresh UUID-identified data
    /// store on disk, destroyed when the session's last window closes. Tabs and
    /// popups spawned from the window share the session (configuration copies keep
    /// the same store); separate ⇧⌘N windows can't see each other's cookies.
    @objc func newIncognitoWindow(_ sender: Any?) {
        let session = IncognitoSession()
        let configuration = BrowserWindowController.makeConfiguration()
        if let dataStore = session.dataStore {
            configuration.websiteDataStore = dataStore
        }
        openNewWindow(url: nil, configuration: configuration, incognitoSession: session)
    }

    // MARK: - Reopening closed tabs

    /// Called by each window as it closes. Incognito tabs are never recorded.
    func recordClosedTab(url: URL, title: String?) {
        closedTabs.append((url, title))
        if closedTabs.count > 25 { closedTabs.removeFirst() }
    }

    @objc func reopenClosedTab(_ sender: Any?) {
        guard let last = closedTabs.popLast() else { return }
        if let front = frontNormalBrowserController {
            front.openInNewTab(last.url)
        } else {
            openNewWindow(url: last.url)
        }
    }

    // MARK: - Downloads

    @objc func showDownloadsWindow(_ sender: Any?) {
        frontBrowserController?.showDownloads(sender)
    }

    // MARK: - Download scanning (VirusTotal)

    @objc func setVirusTotalKey(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "VirusTotal API Key"
        alert.informativeText = """
        Paste your personal VirusTotal API key. It is stored in your login keychain, \
        not in a preferences file. Leave the box empty to remove the stored key.
        """
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = VirusTotal.apiKey ?? ""
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        VirusTotal.apiKey = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Points Rocket at a text file containing the key; it is re-read every launch.
    @objc func importVirusTotalKeyFile(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.message = "Choose a text file containing your VirusTotal API key"
        panel.allowedContentTypes = [.plainText, .text]
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        VirusTotal.keyFilePath = url.path
        let alert = NSAlert()
        if VirusTotal.importKeyFromFileIfAvailable() {
            alert.messageText = "API key imported"
            alert.informativeText = "Rocket will re-read \(url.lastPathComponent) at every launch."
        } else {
            alert.messageText = "Couldn’t read a key from that file"
            alert.informativeText = "The file must contain just the API key as plain text."
        }
        alert.runModal()
    }

    @objc func setScanPolicy(_ sender: NSMenuItem) {
        switch sender.tag {
        case 1: VirusTotal.policy = .riskyOrLarge
        case 2: VirusTotal.policy = .everything
        default: VirusTotal.policy = .off
        }
    }

    @objc func toggleVirusTotalUploads(_ sender: Any?) {
        // Turning this on means unknown files are sent to VirusTotal, where they are
        // retained and shareable — worth an explicit confirmation, once.
        if !VirusTotal.uploadsUnknownFiles {
            let alert = NSAlert()
            alert.messageText = "Upload unknown files to VirusTotal?"
            alert.informativeText = """
            Rocket normally sends only a file's SHA-256 hash, which reveals nothing about \
            its contents. Uploading sends the file itself; VirusTotal keeps uploaded files \
            and shares them with its security-vendor partners. Only enable this for files \
            you would be comfortable making public.
            """
            alert.addButton(withTitle: "Enable Uploads")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        VirusTotal.uploadsUnknownFiles.toggle()
    }

    @objc func toggleSearchSuggestions(_ sender: Any?) {
        AddressSuggestionProvider.remoteEnabled.toggle()
    }

    @objc func toggleChunkedDownloads(_ sender: Any?) {
        ChunkedDownload.isEnabled.toggle()
    }

    /// Cmd+T falls through to here when no browser window is open.
    @objc func newWindowForTab(_ sender: Any?) {
        openNewWindow(url: nil)
    }

    // MARK: - Default browser

    /// Compares by bundle identifier, not path: Launch Services stores the default
    /// handler by identifier, so a second copy of Rocket elsewhere still counts.
    var isDefaultBrowser: Bool {
        guard let probe = URL(string: "https://example.com"),
              let handler = NSWorkspace.shared.urlForApplication(toOpen: probe) else { return false }
        return Bundle(url: handler)?.bundleIdentifier == Bundle.main.bundleIdentifier
    }

    /// Asks macOS directly instead of going through System Settings — this works even
    /// when the Settings dropdown misses Rocket (duplicate/stale Launch Services
    /// records for one bundle id are enough to confuse that list). macOS shows its own
    /// confirmation panel; setting https also settles http, so the second call
    /// normally completes without a further prompt.
    @objc func setAsDefaultBrowser(_ sender: Any?) {
        let appURL = Bundle.main.bundleURL

        // Running from build/ is a trap: build.sh deletes that bundle on every build,
        // which strands the default-browser setting on a path that no longer exists.
        if !appURL.path.hasPrefix("/Applications/") {
            let alert = NSAlert()
            alert.messageText = "Set this copy as the default browser?"
            alert.informativeText = """
            This copy of Rocket is running from:
            \(appURL.path)

            Rebuilding deletes and recreates that bundle, which can break the default \
            browser setting. Installing Rocket in /Applications and setting that copy \
            is more reliable.
            """
            alert.addButton(withTitle: "Set Anyway")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }

        let workspace = NSWorkspace.shared
        workspace.setDefaultApplication(at: appURL, toOpenURLsWithScheme: "https") { [weak self] error in
            DispatchQueue.main.async {
                if let error {
                    self?.presentDefaultBrowserFailure(error)
                    return
                }
                workspace.setDefaultApplication(at: appURL, toOpenURLsWithScheme: "http") { error in
                    DispatchQueue.main.async {
                        if let error {
                            self?.presentDefaultBrowserFailure(error)
                        }
                    }
                }
            }
        }
    }

    private func presentDefaultBrowserFailure(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Couldn’t set Rocket as the default browser"
        alert.informativeText = """
        \(error.localizedDescription)

        Stale Launch Services records are the usual cause — several registrations of \
        one app confuse the default-browser machinery. Re-registering this copy \
        usually clears it:

        lsregister -f -u <old path>
        """
        alert.runModal()
    }

    @objc func toggleBookmarksBar(_ sender: Any?) {
        let shown = UserDefaults.standard.object(forKey: "ShowBookmarksBar") as? Bool ?? true
        UserDefaults.standard.set(!shown, forKey: "ShowBookmarksBar")
        for controller in controllers {
            controller.updateBookmarksBarVisibility()
        }
    }

    @objc func toggleAdBlocking(_ sender: Any?) {
        ContentBlocker.shared.adsEnabled.toggle()
    }

    @objc func toggleCookieBanners(_ sender: Any?) {
        ContentBlocker.shared.cookieBannersHidden.toggle()
    }

    /// Strips "install Chrome" cards from Google's services (and the same shape of
    /// browser pitch anywhere else).
    @objc func togglePromoBlocking(_ sender: Any?) {
        PromoBlocker.isEnabled.toggle()
        ContentBlocker.shared.applyToAllWebViews?()
    }

    /// Takes effect from the next Read Aloud; a passage already playing finishes as it is.
    @objc func setReadAloudVoice(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let voice = ReadAloud.Voice(rawValue: raw) else { return }
        ReadAloud.voice = voice
    }

    @objc func toggleForceDarkMode(_ sender: Any?) {
        DarkMode.isEnabled.toggle()
        ContentBlocker.shared.applyToAllWebViews?()
    }

    /// After View ▸ Dark Mode for This Site: every tab gets the new site list for its next
    /// load, and only the tabs showing that site reload now.
    func reapplyDarkMode(reloading site: String) {
        for controller in controllers {
            ContentBlocker.shared.apply(to: controller.webView, isIncognito: controller.isPrivate)
            guard let key = DarkMode.siteKey(for: controller.webView.url),
                  key == site || key.hasSuffix("." + site) else { continue }
            controller.webView.reload()
        }
    }

    @objc func toggleFingerprintProtection(_ sender: Any?) {
        PrivacyShield.isEnabled.toggle()
        ContentBlocker.shared.applyToAllWebViews?()
    }

    /// Whether ⌘F also reads the text inside pictures. Local, on-device Vision work —
    /// the toggle is about the CPU it costs, not about anything leaving the machine.
    @objc func toggleImageTextSearch(_ sender: Any?) {
        ImageTextScanner.isEnabled.toggle()
    }

    @objc func chooseWallpaper(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.canChooseDirectories = false
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try NewTabPage.setWallpaper(from: url)
                self?.reloadNewTabPages()
            } catch {
                let alert = NSAlert()
                alert.messageText = "Couldn’t set wallpaper"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(panel.runModal())
        }
    }

    @objc func resetWallpaper(_ sender: Any?) {
        NewTabPage.clearWallpaper()
        reloadNewTabPages()
    }

    private func reloadNewTabPages() {
        for controller in controllers where NewTabPage.isNewTabURL(controller.webView.url) {
            NewTabPage.open(in: controller.webView)
        }
    }

    // MARK: - Suggestions

    @objc func toggleSuggestions(_ sender: Any?) {
        SuggestionEngine.shared.isEnabled.toggle()
        if SuggestionEngine.shared.isEnabled {
            SuggestionEngine.shared.retrainIfDue { [weak self] trained in
                if trained { self?.reloadNewTabPages() }
            }
        }
        reloadNewTabPages()
    }

    @objc func retrainSuggestions(_ sender: Any?) {
        SuggestionEngine.shared.retrain { [weak self] _ in
            self?.reloadNewTabPages()
        }
    }

    /// Drops a currently-suggested host straight from the menu.
    @objc func stopSuggestingHost(_ sender: NSMenuItem) {
        guard let host = sender.representedObject as? String else { return }
        SuggestionEngine.shared.excludeHost(host)
        reloadNewTabPages()
    }

    @objc func excludeCurrentSite(_ sender: Any?) {
        guard let host = frontBrowserController?.webView.url?.host else { return }
        SuggestionEngine.shared.excludeHost(host)
        reloadNewTabPages()
    }

    @objc func includeSite(_ sender: NSMenuItem) {
        guard let host = sender.representedObject as? String else { return }
        SuggestionEngine.shared.includeHost(host)
    }

    @objc func resetSuggestions(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "Reset Suggestions?"
        alert.informativeText = "This deletes the locally stored visit history and the trained model. Bookmarks and website logins are not affected."
        alert.addButton(withTitle: "Reset")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        SuggestionEngine.shared.reset()
        reloadNewTabPages()
    }

    @objc func openBookmark(_ sender: NSMenuItem) {
        guard let bookmark = sender.representedObject as? Bookmark,
              let urlString = bookmark.url,
              let url = URL(string: urlString) else { return }
        if let front = frontBrowserController {
            front.load(url)
            front.window?.makeKeyAndOrderFront(nil)
        } else {
            openNewWindow(url: url)
        }
    }

    @objc func deleteBookmark(_ sender: NSMenuItem) {
        guard let bookmark = sender.representedObject as? Bookmark else { return }
        BookmarkStore.shared.removeItem(id: bookmark.id)
    }

    // MARK: - Menus

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === bookmarksMenu {
            rebuildBookmarksMenu()
        } else if menu === suggestionsMenu {
            rebuildSuggestionsMenu()
        } else if menu === securityMenu {
            rebuildSecurityMenu()
        } else if menu === passwordsMenu {
            rebuildPasswordsMenu()
        } else if menu === activityMenu {
            rebuildActivityMenu()
        } else if menu === watchesMenu {
            rebuildWatchesMenu()
        } else if menu === compareMenu {
            rebuildCompareMenu()
        } else if menu === readAloudMenu {
            rebuildReadAloudMenu()
        }
    }

    /// Before the engine is installed, the menu is the way to get it and says what it
    /// costs; afterwards it holds the voices and the way to give the space back.
    private func rebuildReadAloudMenu() {
        readAloudMenu.removeAllItems()
        let sizes = ByteCountFormatter()
        if let progress = ReadAloudEngine.progress {
            let status = readAloudMenu.addItem(withTitle: "Downloading", action: nil, keyEquivalent: "")
            let percent = "\(Int(progress * 100))%"
            MenuReadout.apply(to: status, label: "Downloading", readouts: [percent],
                              columns: MenuReadout.columns(for: [["Downloading", "100%"]]),
                              spoken: "Downloading, \(percent)")
            status.isEnabled = false
            readAloudMenu.addItem(withTitle: "Cancel Download", action: #selector(cancelReadAloudDownload(_:)), keyEquivalent: "")
        } else if ReadAloud.isAvailable {
            for voice in ReadAloud.Voice.allCases {
                let item = readAloudMenu.addItem(withTitle: voice.title,
                                                 action: #selector(setReadAloudVoice(_:)), keyEquivalent: "")
                item.representedObject = voice.rawValue
            }
            readAloudMenu.addItem(.separator())
            readAloudMenu.addItem(withTitle: "Remove Read Aloud (\(sizes.string(fromByteCount: ReadAloudEngine.bytesOnDisk)))…",
                                  action: #selector(removeReadAloud(_:)), keyEquivalent: "")
        } else if let release = ReadAloudEngine.release {
            readAloudMenu.addItem(withTitle: "Download Read Aloud (\(sizes.string(fromByteCount: release.downloadBytes)))…",
                                  action: #selector(downloadReadAloud(_:)), keyEquivalent: "")
            readAloudMenu.addItem(withTitle: "Uses \(sizes.string(fromByteCount: release.installedBytes)) on disk, plus about 360 MB of voice model",
                                  action: nil, keyEquivalent: "").isEnabled = false
        }
    }

    @objc func downloadReadAloud(_ sender: Any?) {
        guard let release = ReadAloudEngine.release else { return }
        let sizes = ByteCountFormatter()
        let alert = NSAlert()
        alert.messageText = "Download Read Aloud?"
        alert.informativeText = """
        Read Aloud speaks selected text in a natural voice, entirely on this Mac. \
        The engine is a \(sizes.string(fromByteCount: release.downloadBytes)) download and takes \
        \(sizes.string(fromByteCount: release.installedBytes)) on disk. The first time you use it, it also \
        downloads its voice model, about 210 MB, which grows to about 360 MB once prepared.

        Remove it any time from Tools ▸ Read Aloud.
        """
        alert.addButton(withTitle: "Download")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        ReadAloudEngine.install { error in
            let done = NSAlert()
            if let error {
                done.alertStyle = .warning
                done.messageText = "Read Aloud couldn’t be installed"
                done.informativeText = error.localizedDescription
            } else {
                done.messageText = "Read Aloud is ready"
                done.informativeText = "Select text on a page, right-click it and choose Read Aloud."
            }
            done.runModal()
        }
    }

    @objc func cancelReadAloudDownload(_ sender: Any?) {
        ReadAloudEngine.cancel()
    }

    @objc func removeReadAloud(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "Remove Read Aloud?"
        alert.informativeText = """
        This deletes the engine and its voice model \
        (\(ByteCountFormatter().string(fromByteCount: ReadAloudEngine.bytesOnDisk))). \
        You can download it again from Tools ▸ Read Aloud.
        """
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        ReadAloudEngine.remove()
    }

    /// One row per comparison, cheapest value alongside. The page is where a comparison
    /// is actually read; this menu is how you get to it and how you add to it.
    private func rebuildCompareMenu() {
        compareMenu.removeAllItems()
        let add = compareMenu.addItem(withTitle: "Add This Value…",
                                      action: #selector(BrowserWindowController.compareSelectedValue(_:)),
                                      keyEquivalent: "")
        add.toolTip = "Select a price on the page first."
        compareMenu.addItem(withTitle: "Open Comparison Page",
                            action: #selector(openComparisonPage(_:)), keyEquivalent: "").target = self

        let groups = Comparison.groups(in: PageWatchStore.shared.watches)
        guard !groups.isEmpty else { return }
        compareMenu.addItem(.separator())
        let summaries = groups.map { [String($0.name.prefix(32)), $0.lowest.map { String($0.value.prefix(24)) } ?? "–"] }
        let groupColumns = MenuReadout.columns(for: summaries)
        for (group, cells) in zip(groups, summaries) {
            let parent = compareMenu.addItem(withTitle: cells[0],
                                             action: #selector(openComparisonPage(_:)), keyEquivalent: "")
            MenuReadout.apply(to: parent, label: cells[0], readouts: [cells[1]], columns: groupColumns,
                              spoken: "\(cells[0]), cheapest \(cells[1])")
            parent.target = self

            let submenu = NSMenu(title: group.name)
            let rows = group.items.map { [String($0.host.prefix(32)), String($0.value.prefix(24))] }
            let columns = MenuReadout.columns(for: rows)
            for (item, cells) in zip(group.items, rows) {
                let row = submenu.addItem(withTitle: cells[0], action: #selector(openWatch(_:)), keyEquivalent: "")
                MenuReadout.apply(to: row, label: cells[0], readouts: [cells[1]], columns: columns,
                                  spoken: "\(cells[0]), \(cells[1])")
                row.representedObject = item.id
                row.target = self
                row.state = group.lowest?.id == item.id ? .on : .off
            }
            submenu.addItem(.separator())
            for (title, action) in [("Check Now", #selector(checkComparison(_:))),
                                    ("Delete Comparison", #selector(deleteComparison(_:)))] {
                let item = submenu.addItem(withTitle: title, action: action, keyEquivalent: "")
                item.representedObject = group.name
                item.target = self
            }
            compareMenu.setSubmenu(submenu, for: parent)
        }
    }

    /// Opens the comparison page in a tab — reusing the one already showing it rather
    /// than stacking up copies of a page that renders the same store every time.
    @objc func openComparisonPage(_ sender: Any?) {
        if let existing = controllers.first(where: { Comparison.isComparisonURL($0.webView.url) }) {
            Comparison.open(in: existing.webView)
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        guard let front = frontNormalBrowserController else {
            // Not `openNewWindow(url: nil)`: that starts the start page loading, which
            // the page below would then have to race. Same reason as `openBlankTab`.
            let controller = BrowserWindowController(configuration: BrowserWindowController.makeConfiguration())
            register(controller)
            controller.showWindow(nil)
            Comparison.open(in: controller.webView)
            return
        }
        Comparison.open(in: front.openBlankTab().webView)
    }

    @objc func checkComparison(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String,
              let group = Comparison.group(named: name, in: PageWatchStore.shared.watches) else { return }
        PageWatchChecker.shared.check(ids: group.items.map(\.id))
    }

    @objc func deleteComparison(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String,
              let group = Comparison.group(named: name, in: PageWatchStore.shared.watches) else { return }
        for item in group.items { PageWatchStore.shared.remove(id: item.id) }
    }

    /// The comparison page is a rendering of the store, so every store change rewrites
    /// whichever tab is showing it. That is also what puts a removed row or a fresh
    /// price on screen without anyone reloading anything.
    private func reloadComparisonPages() {
        for controller in controllers where Comparison.isComparisonURL(controller.webView.url) {
            Comparison.open(in: controller.webView)
        }
    }

    /// Someone went below someone else while Rocket was running. The Dock badge already
    /// carries "something changed"; this says which way, in the window in front of you.
    private func announceLeaderChange(_ notification: Notification) {
        guard let name = notification.userInfo?["comparison"] as? String,
              let id = notification.userInfo?["watch"] as? UUID,
              let leader = PageWatchStore.shared.watch(id: id),
              let anchor = frontNormalBrowserController?.window?.contentView else { return }
        let row = notificationRow(marker: "▼", value: leader.value, name: leader.title,
                                  action: #selector(openComparisonFromNotification(_:)))
        let hint = NSTextField(labelWithString: "Opens the comparison")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor

        let popover = self.popover(heading: "New lowest price in \(name)", groups: [[row, hint]])
        popover.show(relativeTo: NSRect(x: anchor.bounds.maxX - 80, y: anchor.bounds.maxY - 1,
                                        width: 32, height: 1),
                     of: anchor, preferredEdge: .maxY)
        watchPopover = popover
    }

    @objc private func openComparisonFromNotification(_ sender: NSButton) {
        watchPopover?.performClose(nil)
        openComparisonPage(nil)
    }

    /// Every watched value, changed ones first. Opening this menu is what counts as
    /// having looked: the unread marks and the Dock badge clear on the way out.
    private func rebuildWatchesMenu() {
        watchesMenu.removeAllItems()
        let create = watchesMenu.addItem(withTitle: "Watch This Value…",
                                         action: #selector(BrowserWindowController.watchSelectedValue(_:)),
                                         keyEquivalent: "")
        create.toolTip = "Select a price or other value on the page first."
        let watches = PageWatchStore.shared.watches.sorted {
            ($0.unread ? 1 : 0, $0.changedAt ?? .distantPast) > ($1.unread ? 1 : 0, $1.changedAt ?? .distantPast)
        }
        guard !watches.isEmpty else { return }

        watchesMenu.addItem(.separator())
        let relative = RelativeDateTimeFormatter()
        let table = watches.map { watch -> [String] in
            let arrow = watch.previousValue.flatMap {
                WatchValue.marker(for: WatchValue.compare(old: $0, new: watch.value))
            }
            let name = watch.title.isEmpty ? watch.host : watch.title
            return [String(name.prefix(40)), (arrow.map { "\($0) " } ?? "") + watch.value.prefix(32)]
        }
        let columns = MenuReadout.columns(for: table)
        for (watch, cells) in zip(watches, table) {
            let name = watch.title.isEmpty ? watch.host : watch.title
            let parent = watchesMenu.addItem(withTitle: cells[0], action: nil, keyEquivalent: "")
            MenuReadout.apply(to: parent, label: cells[0], readouts: [cells[1]], columns: columns,
                              spoken: (watch.unread ? "Changed: " : "") + "\(cells[0]), \(cells[1])")
            // The unread mark sits in the state column, where the Window menu puts its
            // unsaved-document dot, so it never pushes the names out of line.
            parent.onStateImage = Self.unreadDot
            parent.state = watch.unread ? .on : .off

            let submenu = NSMenu(title: name)
            let detail: String
            if watch.missingSince != nil {
                detail = "Couldn’t find this value on the page"
            } else if let previous = watch.previousValue {
                detail = "Was \(previous.prefix(32))"
            } else {
                detail = "No change yet"
            }
            submenu.addItem(withTitle: detail, action: nil, keyEquivalent: "").isEnabled = false
            if let checked = watch.checkedAt {
                let when = relative.localizedString(for: checked, relativeTo: Date())
                submenu.addItem(withTitle: "Checked \(when)", action: nil, keyEquivalent: "").isEnabled = false
            }
            submenu.addItem(.separator())
            for (title, action) in [("Open Page", #selector(openWatch(_:))),
                                    ("Check Now", #selector(checkWatchNow(_:))),
                                    ("Stop Watching", #selector(stopWatching(_:)))] {
                let item = submenu.addItem(withTitle: title, action: action, keyEquivalent: "")
                item.representedObject = watch.id
                item.target = self
            }
            watchesMenu.setSubmenu(submenu, for: parent)
        }
        watchesMenu.addItem(.separator())
        watchesMenu.addItem(withTitle: "Check All Now",
                            action: #selector(checkAllWatches(_:)), keyEquivalent: "").target = self
        PageWatchStore.shared.markAllRead()
    }

    private static let unreadDot = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: "Changed")?
        .withSymbolConfiguration(.init(pointSize: 6, weight: .regular))

    @objc func openWatch(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        openWatch(id: id)
    }

    private func openWatch(id: UUID) {
        guard let watch = PageWatchStore.shared.watch(id: id),
              let url = URL(string: watch.url) else { return }
        if let front = frontNormalBrowserController {
            front.openInNewTab(url)
        } else {
            openNewWindow(url: url)
        }
    }

    /// The launch nudge: a popover in the front window when a watched value moved while
    /// Rocket was closed. The Dock badge is already there, but nobody inspects the Dock
    /// icon they have just clicked, which is exactly when the news is wanted.
    ///
    /// It deliberately does NOT mark anything read — dismissing a popover is not the same
    /// as having looked at the list, and the ● marks in Tools ▸ Watches are what carry the
    /// news the rest of the run. The announcement stamp is what keeps it from repeating.
    private func announceWatchChanges() {
        let announced = UserDefaults.standard.object(forKey: "WatchesAnnouncedAt") as? Date ?? .distantPast
        let changed = PageWatch.unannounced(in: PageWatchStore.shared.watches, since: announced)
        guard !changed.isEmpty, let anchor = frontNormalBrowserController?.window?.contentView else { return }
        UserDefaults.standard.set(Date(), forKey: "WatchesAnnouncedAt")

        let popover = watchNotificationPopover(for: changed)
        // Top-right of the page area, the same corner the save bubble falls back to.
        popover.show(relativeTo: NSRect(x: anchor.bounds.maxX - 80, y: anchor.bounds.maxY - 1,
                                        width: 32, height: 1),
                     of: anchor, preferredEdge: .maxY)
        watchPopover = popover
    }

    /// The notification itself: a heading, one clickable row per changed watch, and what
    /// the value used to be under each. Separate from the launch check above so it can be
    /// built and inspected without an app around it.
    func watchNotificationPopover(for changed: [PageWatch]) -> NSPopover {
        var groups: [[NSView]] = []
        for watch in changed.prefix(5) {
            let arrow = watch.previousValue.flatMap {
                WatchValue.marker(for: WatchValue.compare(old: $0, new: watch.value))
            } ?? "•"
            let name = watch.title.isEmpty ? watch.host : watch.title
            let row = notificationRow(marker: arrow, value: watch.value, name: name,
                                      action: #selector(openWatchFromNotification(_:)))
            row.cell?.representedObject = watch.id
            var group: [NSView] = [row]
            if let previous = watch.previousValue {
                let was = NSTextField(labelWithString: "")
                let text = NSMutableAttributedString(string: "Was ", attributes: [
                    .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
                text.append(NSAttributedString(string: String(previous.prefix(24)), attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
                    .foregroundColor: NSColor.secondaryLabelColor]))
                was.attributedStringValue = text
                group.append(was)
            }
            groups.append(group)
        }

        return popover(heading: changed.count == 1
            ? "A watched value changed" : "\(changed.count) watched values changed", groups: groups)
    }

    /// One clickable line: the change marker and value as a tabular readout, then
    /// what it belongs to.
    private func notificationRow(marker: String, value: String, name: String, action: Selector) -> NSButton {
        let row = NSButton(title: "", target: self, action: action)
        row.isBordered = false
        row.alignment = .left
        let title = NSMutableAttributedString(string: "\(marker) \(value.prefix(24))", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.linkColor])
        title.append(NSAttributedString(string: "  \(name.prefix(36))", attributes: [
            .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.linkColor]))
        row.attributedTitle = title
        row.setAccessibilityLabel("\(value.prefix(24)), \(name.prefix(36))")
        return row
    }

    /// The shell every one of these notifications shares: a heading, then groups of
    /// rows (a value and the line under it), spaced so each group reads as one unit.
    private func popover(heading: String, groups: [[NSView]]) -> NSPopover {
        let title = NSTextField(labelWithString: heading)
        title.font = .systemFont(ofSize: 13, weight: .semibold)

        let stack = NSStackView(views: [title] + groups.flatMap { $0 })
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.setCustomSpacing(12, after: title)
        for group in groups.dropLast() {
            if let last = group.last { stack.setCustomSpacing(12, after: last) }
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 0))
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -16),
        ])
        stack.layoutSubtreeIfNeeded()
        let content = NSViewController()
        content.view = container
        content.preferredContentSize = NSSize(width: 320, height: stack.fittingSize.height + 32)

        let popover = NSPopover()
        popover.contentViewController = content
        popover.behavior = .transient
        return popover
    }

    @objc private func openWatchFromNotification(_ sender: NSButton) {
        watchPopover?.performClose(nil)
        guard let id = sender.cell?.representedObject as? UUID else { return }
        openWatch(id: id)
    }

    @objc func checkWatchNow(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        PageWatchChecker.shared.check(ids: [id])
    }

    @objc func stopWatching(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        PageWatchStore.shared.remove(id: id)
    }

    @objc func checkAllWatches(_ sender: Any?) {
        PageWatchChecker.shared.check(ids: PageWatchStore.shared.watches.map(\.id))
    }

    /// One row per tab, worst offender first. Rebuilt on open from the sampler's last
    /// readings — nothing here touches the pages themselves, so opening this menu cannot
    /// wake the very background tabs it is reporting on.
    private func rebuildActivityMenu() {
        activityMenu.removeAllItems()
        let tabs = controllers.map { (controller: $0, pid: TabActivity.processID(of: $0.webView)) }
        guard !tabs.isEmpty else {
            activityMenu.addItem(withTitle: "No Open Tabs", action: nil, keyEquivalent: "").isEnabled = false
            return
        }
        var tabsPerProcess: [pid_t: Int] = [:]
        for pid in tabs.compactMap(\.pid) { tabsPerProcess[pid, default: 0] += 1 }

        let rows = tabs.map { tab in
            (controller: tab.controller,
             reading: tab.pid.flatMap { TabActivity.reading(for: $0) },
             shared: tab.pid.map { tabsPerProcess[$0, default: 0] > 1 } ?? false)
        }.sorted {
            ($0.reading?.cpuPercent ?? -1, $0.reading?.memoryBytes ?? 0)
                > ($1.reading?.cpuPercent ?? -1, $1.reading?.memoryBytes ?? 0)
        }

        let table = rows.map { row in
            // An incognito tab's page title has no business in a menu that lists it.
            let name = row.controller.isPrivate
                ? "Incognito"
                : (row.controller.webView.title ?? row.controller.webView.url?.host ?? "New Tab")
            let figures = TabActivity.figures(row.reading)
            return [String(name.prefix(48)) + (row.shared ? " (shared)" : ""), figures.cpu, figures.memory]
        }
        let columns = MenuReadout.columns(for: table)
        for (row, cells) in zip(rows, table) {
            let item = activityMenu.addItem(withTitle: cells[0], action: #selector(focusTab(_:)), keyEquivalent: "")
            MenuReadout.apply(to: item, label: cells[0], readouts: Array(cells.dropFirst()), columns: columns,
                              spoken: "\(cells[0]), \(TabActivity.describe(row.reading))")
            item.representedObject = row.controller
            item.target = self
        }
        if rows.contains(where: \.shared) {
            activityMenu.addItem(.separator())
            activityMenu.addItem(withTitle: "Tabs on the same site share one process and its figures",
                                 action: nil, keyEquivalent: "").isEnabled = false
        }
    }

    @objc func focusTab(_ sender: NSMenuItem) {
        guard let controller = sender.representedObject as? BrowserWindowController,
              controllers.contains(where: { $0 === controller }),
              let window = controller.window else { return }
        window.tabGroup?.selectedWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// Reapplies scripts the way the other script-backed toggles do: the hover half of
    /// this feature is a user script, so flipping it has to reach the open tabs.
    @objc func togglePreconnect(_ sender: Any?) {
        WaypointPreconnect.isEnabled.toggle()
        ContentBlocker.shared.applyToAllWebViews?()
    }

    /// Rebuilt on open because the last item flips between "Change Recovery Key" and
    /// "Restore from Recovery Key" depending on whether this Mac can open the vault.
    private func rebuildPasswordsMenu() {
        // `needsRestore` is a plain stored property, so it is only meaningful after the
        // store has tried to open the file. Without this the first open of the menu on
        // a Mac holding someone else's vault offers "Change Recovery Key…" instead of
        // the restore it actually needs.
        _ = PasswordStore.shared.isSetUp
        passwordsMenu.removeAllItems()
        let show = passwordsMenu.addItem(withTitle: "Show Passwords",
                                         action: #selector(showPasswordsWindow(_:)), keyEquivalent: "p")
        show.keyEquivalentModifierMask = [.command, .option]
        passwordsMenu.addItem(withTitle: "Lock Now",
                              action: #selector(lockPasswords(_:)), keyEquivalent: "")
        passwordsMenu.addItem(.separator())
        passwordsMenu.addItem(withTitle: "Autofill Passwords",
                              action: #selector(togglePasswordAutofill(_:)), keyEquivalent: "")
        passwordsMenu.addItem(withTitle: "Offer to Save Passwords",
                              action: #selector(togglePasswordSaving(_:)), keyEquivalent: "")
        passwordsMenu.addItem(withTitle: "Sign In After Filling",
                              action: #selector(togglePasswordSubmit(_:)), keyEquivalent: "")
        // Named like macOS's own screen-lock setting, so its choices ("Immediately",
        // "After 5 Minutes") read as a sentence under it.
        let lockMenu = NSMenu(title: "Require Authentication")
        for choice in PasswordFlows.lockAfterChoices {
            let item = lockMenu.addItem(withTitle: choice.title,
                                        action: #selector(setPasswordsLockAfter(_:)), keyEquivalent: "")
            item.tag = choice.seconds
            item.target = self
        }
        let lockParent = passwordsMenu.addItem(withTitle: "Require Authentication", action: nil, keyEquivalent: "")
        passwordsMenu.setSubmenu(lockMenu, for: lockParent)
        passwordsMenu.addItem(.separator())
        passwordsMenu.addItem(withTitle: "Import from Chrome…",
                              action: #selector(importChromePasswords(_:)), keyEquivalent: "")
        passwordsMenu.addItem(withTitle: "Import from CSV File…",
                              action: #selector(importPasswords(_:)), keyEquivalent: "")
            .toolTip = "A CSV exported from Apple Passwords, Chrome or Firefox"
        passwordsMenu.addItem(withTitle: "Export to CSV File…",
                              action: #selector(exportPasswords(_:)), keyEquivalent: "")
        passwordsMenu.addItem(.separator())
        if PasswordStore.shared.needsRestore {
            passwordsMenu.addItem(withTitle: "Restore from Recovery Key…",
                                  action: #selector(restorePasswords(_:)), keyEquivalent: "")
        } else {
            passwordsMenu.addItem(withTitle: "Change Recovery Key…",
                                  action: #selector(changeRecoveryKey(_:)), keyEquivalent: "")
        }
    }

    private func rebuildSecurityMenu() {
        securityMenu.removeAllItems()
        for (title, tag) in [("Don’t Scan Downloads", 0),
                             ("Scan Risky or Large Files", 1),
                             ("Scan Every Download", 2)] {
            let item = securityMenu.addItem(withTitle: title,
                                            action: #selector(setScanPolicy(_:)), keyEquivalent: "")
            item.tag = tag
            item.target = self
        }
        securityMenu.addItem(.separator())
        let keyItem = securityMenu.addItem(withTitle: VirusTotal.hasAPIKey
                                            ? "Change VirusTotal API Key…" : "Set VirusTotal API Key…",
                                           action: #selector(setVirusTotalKey(_:)), keyEquivalent: "")
        keyItem.target = self
        let importItem = securityMenu.addItem(withTitle: "Use API Key File…",
                                              action: #selector(importVirusTotalKeyFile(_:)), keyEquivalent: "")
        importItem.target = self
        if let path = VirusTotal.keyFilePath, !path.isEmpty {
            let note = securityMenu.addItem(withTitle: "Reading \((path as NSString).lastPathComponent)",
                                            action: nil, keyEquivalent: "")
            note.indentationLevel = 1
            note.isEnabled = false
        }
        securityMenu.addItem(.separator())
        let uploadItem = securityMenu.addItem(withTitle: "Upload Unknown Files for Analysis",
                                              action: #selector(toggleVirusTotalUploads(_:)), keyEquivalent: "")
        uploadItem.target = self
        Self.addDetail("Otherwise only a file’s hash is sent", to: uploadItem, in: securityMenu)
    }

    /// A second line under a menu item: a real subtitle where macOS has them (14.4),
    /// an indented disabled row before that.
    private static func addDetail(_ text: String, to item: NSMenuItem, in menu: NSMenu) {
        if #available(macOS 14.4, *) {
            item.subtitle = text
        } else {
            let detail = menu.addItem(withTitle: text, action: nil, keyEquivalent: "")
            detail.indentationLevel = 1
            detail.isEnabled = false
        }
    }

    private func rebuildSuggestionsMenu() {
        suggestionsMenu.removeAllItems()
        suggestionsMenu.addItem(withTitle: "Show Suggestions",
                                action: #selector(toggleSuggestions(_:)), keyEquivalent: "")
        suggestionsMenu.addItem(.separator())
        suggestionsMenu.addItem(withTitle: "Retrain Now",
                                action: #selector(retrainSuggestions(_:)), keyEquivalent: "")
        suggestionsMenu.addItem(withTitle: "Exclude Current Website",
                                action: #selector(excludeCurrentSite(_:)), keyEquivalent: "")

        let excludedMenu = NSMenu(title: "Excluded Websites")
        let excluded = SuggestionEngine.shared.excludedHosts
        if excluded.isEmpty {
            excludedMenu.addItem(withTitle: "No Excluded Websites", action: nil, keyEquivalent: "")
        } else {
            for host in excluded {
                let item = excludedMenu.addItem(withTitle: "Include \(host) Again",
                                                action: #selector(includeSite(_:)), keyEquivalent: "")
                item.representedObject = host
            }
        }
        // The chips themselves, listed so they can be dropped without visiting them —
        // "Exclude Current Website" is unavailable on the new tab page, which has no host.
        let currentMenu = NSMenu(title: "Stop Suggesting")
        let shown = SuggestionEngine.shared.suggestions()
        if shown.isEmpty {
            currentMenu.addItem(withTitle: "No Suggestions Right Now",
                                action: nil, keyEquivalent: "").isEnabled = false
        } else {
            for suggestion in shown {
                let item = currentMenu.addItem(withTitle: suggestion.host,
                                               action: #selector(stopSuggestingHost(_:)),
                                               keyEquivalent: "")
                item.representedObject = suggestion.host
                item.target = self
            }
        }
        let currentParent = suggestionsMenu.addItem(withTitle: "Stop Suggesting",
                                                    action: nil, keyEquivalent: "")
        suggestionsMenu.setSubmenu(currentMenu, for: currentParent)

        let excludedParent = suggestionsMenu.addItem(withTitle: "Excluded Websites",
                                                     action: nil, keyEquivalent: "")
        suggestionsMenu.setSubmenu(excludedMenu, for: excludedParent)

        // Hosts the browser worked out are sign-in hops or redirectors on its own.
        let autoMenu = NSMenu(title: "Excluded Automatically")
        let detected = SuggestionEngine.shared.autoExclusionReasons
        if detected.isEmpty {
            autoMenu.addItem(withTitle: "No Redirects Detected Yet", action: nil, keyEquivalent: "").isEnabled = false
        } else {
            for entry in detected {
                let item = autoMenu.addItem(withTitle: entry.host, action: nil, keyEquivalent: "")
                item.toolTip = entry.reason
                item.isEnabled = false
                Self.addDetail(entry.reason, to: item, in: autoMenu)
            }
        }
        let autoParent = suggestionsMenu.addItem(withTitle: "Excluded Automatically",
                                                 action: nil, keyEquivalent: "")
        suggestionsMenu.setSubmenu(autoMenu, for: autoParent)

        suggestionsMenu.addItem(.separator())
        suggestionsMenu.addItem(withTitle: "Reset Suggestions…",
                                action: #selector(resetSuggestions(_:)), keyEquivalent: "")
    }

    private func rebuildBookmarksMenu() {
        bookmarksMenu.removeAllItems()
        bookmarksMenu.addItem(withTitle: "Add Bookmark",
                              action: #selector(BrowserWindowController.toggleBookmark(_:)),
                              keyEquivalent: "d")
        bookmarksMenu.addItem(.separator())

        let items = BookmarkStore.shared.items
        guard !items.isEmpty else {
            bookmarksMenu.addItem(withTitle: "No Bookmarks", action: nil, keyEquivalent: "")
            return
        }

        for item in items {
            if item.isFolder {
                let folderItem = bookmarksMenu.addItem(withTitle: item.title, action: nil, keyEquivalent: "")
                folderItem.image = NSImage(systemSymbolName: "folder", accessibilityDescription: "Folder")
                let submenu = NSMenu(title: item.title)
                for child in item.children ?? [] where !child.isFolder {
                    let childItem = submenu.addItem(withTitle: child.title,
                                                    action: #selector(openBookmark(_:)),
                                                    keyEquivalent: "")
                    childItem.representedObject = child
                }
                if submenu.items.isEmpty {
                    let empty = submenu.addItem(withTitle: "Empty Folder", action: nil, keyEquivalent: "")
                    empty.isEnabled = false
                }
                bookmarksMenu.setSubmenu(submenu, for: folderItem)
            } else {
                let menuItem = bookmarksMenu.addItem(withTitle: item.title,
                                                     action: #selector(openBookmark(_:)),
                                                     keyEquivalent: "")
                menuItem.representedObject = item
            }
        }

        bookmarksMenu.addItem(.separator())
        let deleteMenu = NSMenu(title: "Delete Bookmark")
        addDeleteItems(items, to: deleteMenu, depth: 0)
        let deleteItem = bookmarksMenu.addItem(withTitle: "Delete Bookmark", action: nil, keyEquivalent: "")
        bookmarksMenu.setSubmenu(deleteMenu, for: deleteItem)
    }

    private func addDeleteItems(_ list: [Bookmark], to menu: NSMenu, depth: Int) {
        for item in list {
            let menuItem = menu.addItem(withTitle: item.title,
                                        action: #selector(deleteBookmark(_:)),
                                        keyEquivalent: "")
            menuItem.representedObject = item
            menuItem.indentationLevel = min(depth, 15)
            if let children = item.children {
                menuItem.image = NSImage(systemSymbolName: "folder", accessibilityDescription: "Folder")
                addDeleteItems(children, to: menu, depth: depth + 1)
            }
        }
    }

    private func addSubmenu(_ title: String, to parent: NSMenu) -> NSMenu {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        item.submenu = menu
        parent.addItem(item)
        return menu
    }

    private func buildMainMenu() -> NSMenu {
        let main = NSMenu()

        let appMenu = addSubmenu("Rocket", to: main)
        appMenu.addItem(withTitle: "About Rocket",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Set Rocket as Default Browser",
                        action: #selector(setAsDefaultBrowser(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Rocket", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others",
                                         action: #selector(NSApplication.hideOtherApplications(_:)),
                                         keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All",
                        action: #selector(NSApplication.unhideAllApplications(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Rocket", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let fileMenu = addSubmenu("File", to: main)
        fileMenu.addItem(withTitle: "New Tab",
                         action: #selector(NSResponder.newWindowForTab(_:)),
                         keyEquivalent: "t")
        fileMenu.addItem(withTitle: "New Window", action: #selector(newWindow(_:)), keyEquivalent: "n")
        fileMenu.addItem(withTitle: "New Incognito Window",
                         action: #selector(newIncognitoWindow(_:)),
                         keyEquivalent: "N")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Open Location…",
                         action: #selector(BrowserWindowController.focusAddressBar(_:)),
                         keyEquivalent: "l")
        fileMenu.addItem(withTitle: "Open File…",
                         action: #selector(BrowserWindowController.openFile(_:)),
                         keyEquivalent: "o")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close Tab", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        let editMenu = addSubmenu("Edit", to: main)
        editMenu.addItem(withTitle: "Undo", action: NSSelectorFromString("undo:"), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: NSSelectorFromString("redo:"), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: "")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        let findParent = editMenu.addItem(withTitle: "Find", action: nil, keyEquivalent: "")
        let findMenu = NSMenu(title: "Find")
        findMenu.addItem(withTitle: "Find…",
                         action: #selector(BrowserWindowController.showFindBar(_:)),
                         keyEquivalent: "f")
        findMenu.addItem(withTitle: "Find Next",
                         action: #selector(BrowserWindowController.findNext(_:)),
                         keyEquivalent: "g")
        let findPrevious = findMenu.addItem(withTitle: "Find Previous",
                                            action: #selector(BrowserWindowController.findPrevious(_:)),
                                            keyEquivalent: "G")
        findPrevious.keyEquivalentModifierMask = [.command, .shift]
        findMenu.addItem(withTitle: "Use Selection for Find",
                         action: #selector(BrowserWindowController.useSelectionForFind(_:)),
                         keyEquivalent: "e")
        findMenu.addItem(withTitle: "Hide Find Bar",
                         action: #selector(BrowserWindowController.hideFindBar(_:)),
                         keyEquivalent: "")
        editMenu.setSubmenu(findMenu, for: findParent)

        let viewMenu = addSubmenu("View", to: main)
        viewMenu.addItem(withTitle: "Reload Page",
                         action: #selector(BrowserWindowController.reloadPage(_:)),
                         keyEquivalent: "r")
        viewMenu.addItem(withTitle: "Stop Loading",
                         action: #selector(BrowserWindowController.stopLoadingPage(_:)),
                         keyEquivalent: ".")
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: "Actual Size",
                         action: #selector(BrowserWindowController.pageZoomActual(_:)),
                         keyEquivalent: "0")
        viewMenu.addItem(withTitle: "Zoom In",
                         action: #selector(BrowserWindowController.pageZoomIn(_:)),
                         keyEquivalent: "=")
        viewMenu.addItem(withTitle: "Zoom Out",
                         action: #selector(BrowserWindowController.pageZoomOut(_:)),
                         keyEquivalent: "-")
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: "Dark Mode for This Site",
                         action: #selector(BrowserWindowController.toggleSiteDarkMode(_:)),
                         keyEquivalent: "")
        viewMenu.addItem(withTitle: "Hide Bookmarks Bar",
                         action: #selector(toggleBookmarksBar(_:)),
                         keyEquivalent: "B")
        viewMenu.addItem(.separator())
        let fullScreen = viewMenu.addItem(withTitle: "Enter Full Screen",
                                          action: #selector(NSWindow.toggleFullScreen(_:)),
                                          keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.command, .control]

        let historyMenu = addSubmenu("History", to: main)
        historyMenu.addItem(withTitle: "Back",
                            action: #selector(BrowserWindowController.navigateBack(_:)),
                            keyEquivalent: "[")
        historyMenu.addItem(withTitle: "Forward",
                            action: #selector(BrowserWindowController.navigateForward(_:)),
                            keyEquivalent: "]")
        historyMenu.addItem(withTitle: "Home",
                            action: #selector(BrowserWindowController.goHome(_:)),
                            keyEquivalent: "H")
        historyMenu.addItem(.separator())
        let reopen = historyMenu.addItem(withTitle: "Reopen Last Closed Tab",
                                         action: #selector(reopenClosedTab(_:)),
                                         keyEquivalent: "T")
        reopen.keyEquivalentModifierMask = [.command, .shift]
        historyMenu.addItem(withTitle: "Reopen Last Session",
                            action: #selector(reopenLastSession(_:)),
                            keyEquivalent: "")
        historyMenu.addItem(.separator())
        historyMenu.addItem(withTitle: "Show History",
                            action: #selector(showHistoryWindow(_:)),
                            keyEquivalent: "y")

        let bookmarksItem = NSMenuItem(title: "Bookmarks", action: nil, keyEquivalent: "")
        bookmarksItem.submenu = bookmarksMenu
        bookmarksMenu.delegate = self
        main.addItem(bookmarksItem)
        rebuildBookmarksMenu()

        // Develop: commands for the page in front of you, kept out of View because a
        // browser's inspector lives in its own menu everywhere else.
        let developMenu = addSubmenu("Develop", to: main)
        let inspectorItem = developMenu.addItem(
            withTitle: "Show Web Inspector",
            action: #selector(BrowserWindowController.showWebInspector(_:)), keyEquivalent: "i")
        inspectorItem.keyEquivalentModifierMask = [.command, .option]
        let consoleItem = developMenu.addItem(
            withTitle: "Show JavaScript Console",
            action: #selector(BrowserWindowController.showJavaScriptConsole(_:)), keyEquivalent: "c")
        consoleItem.keyEquivalentModifierMask = [.command, .option]
        developMenu.addItem(.separator())
        let sourceItem = developMenu.addItem(
            withTitle: "View Page Source",
            action: #selector(BrowserWindowController.viewPageSource(_:)), keyEquivalent: "u")
        sourceItem.keyEquivalentModifierMask = [.command, .option]
        let hardReload = developMenu.addItem(
            withTitle: "Reload Ignoring Cache",
            action: #selector(BrowserWindowController.reloadIgnoringCache(_:)), keyEquivalent: "R")
        hardReload.keyEquivalentModifierMask = [.command, .shift]
        developMenu.addItem(.separator())
        let agentParent = developMenu.addItem(withTitle: "AI Agent Access", action: nil, keyEquivalent: "")
        let agentMenu = NSMenu(title: "AI Agent Access")
        agentMenu.addItem(withTitle: "Allow Agents to Control Rocket",
                          action: #selector(toggleAgentAccess(_:)),
                          keyEquivalent: "")
        agentMenu.addItem(.separator())
        agentMenu.addItem(withTitle: "Copy Setup for Claude Code",
                          action: #selector(copyClaudeCodeSetup(_:)),
                          keyEquivalent: "")
        agentMenu.addItem(withTitle: "Copy Setup for Codex",
                          action: #selector(copyCodexSetup(_:)),
                          keyEquivalent: "")
        developMenu.setSubmenu(agentMenu, for: agentParent)

        // Tools: everything that changes how Rocket behaves, as opposed to the View
        // menu's commands for the page currently on screen. Section headers rather than
        // submenus, so every toggle stays one click from the menu bar.
        let toolsMenu = addSubmenu("Tools", to: main)
        func section(_ title: String) {
            if !toolsMenu.items.isEmpty { toolsMenu.addItem(.separator()) }
            toolsMenu.addItem(.sectionHeader(title: title))
        }
        func add(_ title: String, _ action: Selector) {
            toolsMenu.addItem(withTitle: title, action: action, keyEquivalent: "")
        }
        func submenu(_ title: String, _ menu: NSMenu) {
            menu.delegate = self
            let parent = toolsMenu.addItem(withTitle: title, action: nil, keyEquivalent: "")
            toolsMenu.setSubmenu(menu, for: parent)
        }

        section("Privacy")
        add("Block Ads and Trackers", #selector(toggleAdBlocking(_:)))
        add("Hide Cookie Banners", #selector(toggleCookieBanners(_:)))
        add("Fingerprinting Protection", #selector(toggleFingerprintProtection(_:)))
        submenu("Passwords", passwordsMenu)
        rebuildPasswordsMenu()

        section("Browsing")
        add("Dark Mode for All Websites", #selector(toggleForceDarkMode(_:)))
        add("Hide Browser Install Prompts", #selector(togglePromoBlocking(_:)))
        add("Search Suggestions", #selector(toggleSearchSuggestions(_:)))
        add("Search Text in Images", #selector(toggleImageTextSearch(_:)))
        add("Speed Up Links and Redirects", #selector(togglePreconnect(_:)))
        add("Restore Tabs on Launch", #selector(toggleSessionRestore(_:)))
        if ReadAloudEngine.isOffered {
            submenu("Read Aloud", readAloudMenu)
        }

        section("Downloads")
        let downloadsItem = toolsMenu.addItem(withTitle: "Show Downloads",
                                              action: #selector(showDownloadsWindow(_:)),
                                              keyEquivalent: "l")
        downloadsItem.keyEquivalentModifierMask = [.command, .option]
        submenu("Download Scanning", securityMenu)
        rebuildSecurityMenu()
        add("Accelerate Large Downloads", #selector(toggleChunkedDownloads(_:)))

        section("Watching")
        submenu("Watches", watchesMenu)
        submenu("Compare", compareMenu)
        submenu("Tab Activity", activityMenu)

        section("New Tab")
        submenu("New Tab Suggestions", suggestionsMenu)
        rebuildSuggestionsMenu()
        add("Change Wallpaper…", #selector(chooseWallpaper(_:)))
        add("Remove Wallpaper", #selector(resetWallpaper(_:)))

        let windowMenu = addSubmenu("Window", to: main)
        windowMenu.addItem(withTitle: "Minimize",
                           action: #selector(NSWindow.performMiniaturize(_:)),
                           keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        let nextTab = windowMenu.addItem(withTitle: "Show Next Tab",
                                         action: #selector(NSWindow.selectNextTab(_:)),
                                         keyEquivalent: "\t")
        nextTab.keyEquivalentModifierMask = [.control]
        let previousTab = windowMenu.addItem(withTitle: "Show Previous Tab",
                                             action: #selector(NSWindow.selectPreviousTab(_:)),
                                             keyEquivalent: "\t")
        previousTab.keyEquivalentModifierMask = [.control, .shift]
        let switchMenu = NSMenu(title: "Switch to Tab")
        for number in 1...9 {
            let item = switchMenu.addItem(withTitle: "Tab \(number)",
                                          action: #selector(BrowserWindowController.selectTabByNumber(_:)),
                                          keyEquivalent: "\(number)")
            item.tag = number
        }
        let switchItem = windowMenu.addItem(withTitle: "Switch to Tab", action: nil, keyEquivalent: "")
        windowMenu.setSubmenu(switchMenu, for: switchItem)
        let allTabs = windowMenu.addItem(withTitle: "Show All Tabs",
                                         action: #selector(NSWindow.toggleTabOverview(_:)),
                                         keyEquivalent: "\\")
        allTabs.keyEquivalentModifierMask = [.command, .shift]
        windowMenu.addItem(withTitle: "Move Tab to New Window",
                           action: #selector(NSWindow.moveTabToNewWindow(_:)),
                           keyEquivalent: "")
        windowMenu.addItem(withTitle: "Merge All Windows",
                           action: #selector(NSWindow.mergeAllWindows(_:)),
                           keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Bring All to Front",
                           action: #selector(NSApplication.arrangeInFront(_:)),
                           keyEquivalent: "")
        NSApp.windowsMenu = windowMenu

        return main
    }

    // MARK: - Menu validation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(setAsDefaultBrowser(_:)):
            if isDefaultBrowser {
                menuItem.title = "Rocket Is Your Default Browser"
                return false
            }
            menuItem.title = "Set Rocket as Default Browser"
            return true
        case #selector(toggleBookmarksBar(_:)):
            let shown = UserDefaults.standard.object(forKey: "ShowBookmarksBar") as? Bool ?? true
            menuItem.title = shown ? "Hide Bookmarks Bar" : "Show Bookmarks Bar"
            return true
        case #selector(toggleAdBlocking(_:)):
            menuItem.state = ContentBlocker.shared.adsEnabled ? .on : .off
            return true
        case #selector(toggleCookieBanners(_:)):
            menuItem.state = ContentBlocker.shared.cookieBannersHidden ? .on : .off
            return true
        case #selector(toggleFingerprintProtection(_:)):
            menuItem.state = PrivacyShield.isEnabled ? .on : .off
            return true
        case #selector(togglePromoBlocking(_:)):
            menuItem.state = PromoBlocker.isEnabled ? .on : .off
            return true
        case #selector(toggleForceDarkMode(_:)):
            menuItem.state = DarkMode.isEnabled ? .on : .off
            return true
        case #selector(BrowserWindowController.toggleSiteDarkMode(_:)):
            menuItem.title = "Dark Mode for This Site"
            menuItem.state = .off
            return false
        case #selector(resetWallpaper(_:)):
            return NewTabPage.wallpaperURL != nil
        case #selector(reopenClosedTab(_:)):
            return !closedTabs.isEmpty
        case #selector(reopenLastSession(_:)):
            guard let previousSession, !previousSession.isEmpty else {
                menuItem.title = "Reopen Last Session"
                return false
            }
            let count = previousSession.tabCount
            menuItem.title = "Reopen Last Session (\(count) Tab\(count == 1 ? "" : "s"))"
            return true
        case #selector(toggleSessionRestore(_:)):
            menuItem.state = SessionStore.restoresOnLaunch ? .on : .off
            return true
        case #selector(toggleAgentAccess(_:)):
            menuItem.state = AgentServer.isEnabled ? .on : .off
            return true
        case #selector(toggleSearchSuggestions(_:)):
            menuItem.state = AddressSuggestionProvider.remoteEnabled ? .on : .off
            return true
        case #selector(toggleImageTextSearch(_:)):
            menuItem.state = ImageTextScanner.isEnabled ? .on : .off
            return true
        case #selector(toggleChunkedDownloads(_:)):
            menuItem.state = ChunkedDownload.isEnabled ? .on : .off
            return true
        case #selector(togglePreconnect(_:)):
            menuItem.state = WaypointPreconnect.isEnabled ? .on : .off
            return true
        case #selector(setReadAloudVoice(_:)):
            menuItem.state = menuItem.representedObject as? String == ReadAloud.voice.rawValue ? .on : .off
            return true
        case #selector(setScanPolicy(_:)):
            let policies: [Int: ScanPolicy] = [0: .off, 1: .riskyOrLarge, 2: .everything]
            menuItem.state = policies[menuItem.tag] == VirusTotal.policy ? .on : .off
            return true
        case #selector(toggleVirusTotalUploads(_:)):
            menuItem.state = VirusTotal.uploadsUnknownFiles ? .on : .off
            return VirusTotal.hasAPIKey
        case #selector(showDownloadsWindow(_:)):
            return frontBrowserController != nil
        case #selector(toggleSuggestions(_:)):
            menuItem.state = SuggestionEngine.shared.isEnabled ? .on : .off
            return true
        case #selector(retrainSuggestions(_:)):
            return SuggestionEngine.shared.isEnabled
        case #selector(excludeCurrentSite(_:)):
            return SuggestionEngine.shared.isEnabled
                && frontBrowserController?.webView.url?.host != nil
        case #selector(lockPasswords(_:)):
            return PasswordStore.shared.isUnlocked
        case #selector(togglePasswordAutofill(_:)):
            menuItem.state = PasswordFlows.autofillEnabled ? .on : .off
            return true
        case #selector(togglePasswordSaving(_:)):
            menuItem.state = PasswordFlows.offersToSave ? .on : .off
            return true
        case #selector(togglePasswordSubmit(_:)):
            menuItem.state = PasswordFlows.submitsAfterFill ? .on : .off
            return PasswordFlows.autofillEnabled
        case #selector(setPasswordsLockAfter(_:)):
            menuItem.state = menuItem.tag == PasswordFlows.lockAfterSeconds ? .on : .off
            return true
        case #selector(changeRecoveryKey(_:)), #selector(exportPasswords(_:)):
            return PasswordStore.shared.isSetUp
        case #selector(restorePasswords(_:)):
            return PasswordStore.shared.needsRestore
        default:
            return true
        }
    }

}

/// Menu rows that read as a table: a label on the left, then one or more readouts in
/// monospaced digits, each right-aligned on a tab stop shared by every row of the menu
/// so the figures line up in columns.
enum MenuReadout {
    static let labelFont = NSFont.menuFont(ofSize: 0)
    static let readoutFont = NSFont.monospacedDigitSystemFont(ofSize: labelFont.pointSize, weight: .regular)
    static let gutter: CGFloat = 24

    /// Each element of `rows` is a label followed by its readouts. Returns the right
    /// edge of each readout column.
    static func columns(for rows: [[String]]) -> [CGFloat] {
        func width(_ text: String, _ font: NSFont) -> CGFloat {
            ceil((text as NSString).size(withAttributes: [.font: font]).width)
        }
        var edge = rows.map { width($0.first ?? "", labelFont) }.max() ?? 0
        let count = rows.map { $0.count - 1 }.max() ?? 0
        return (0..<max(count, 0)).map { column in
            edge += gutter + (rows.map { column + 1 < $0.count ? width($0[column + 1], readoutFont) : 0 }.max() ?? 0)
            return edge
        }
    }

    /// `title` stays plain text for VoiceOver and type-to-select; only the drawn title
    /// carries the columns. The attributed title must be set first: setting it
    /// overwrites `title`, while setting `title` afterwards leaves it alone.
    static func apply(to item: NSMenuItem, label: String, readouts: [String],
                      columns: [CGFloat], spoken: String) {
        let style = NSMutableParagraphStyle()
        style.tabStops = columns.map { NSTextTab(textAlignment: .right, location: $0) }
        let title = NSMutableAttributedString(string: label,
                                              attributes: [.font: labelFont, .paragraphStyle: style])
        for readout in readouts {
            title.append(NSAttributedString(string: "\t" + readout,
                                            attributes: [.font: readoutFont, .paragraphStyle: style]))
        }
        item.attributedTitle = title
        item.title = spoken
    }
}
