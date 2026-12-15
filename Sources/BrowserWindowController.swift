import Cocoa
import WebKit

private var nextAgentTabID = 0

/// One browser tab. Tabs are native macOS window tabs (Safari-style): each tab is a
/// window managed by one of these controllers, grouped by tabbingIdentifier.
final class BrowserWindowController: NSWindowController {

    let webView: WKWebView
    /// Non-nil marks this tab as incognito; the session owns the ephemeral data store
    /// shared by every tab spawned from the same incognito window.
    let incognitoSession: IncognitoSession?
    var isPrivate: Bool { incognitoSession != nil }
    /// Stable handle an AI agent uses to name this tab over the MCP server
    /// (`AgentServer`). Monotonic so a closed tab's number is never reused.
    let agentTabID: Int = {
        nextAgentTabID += 1
        return nextAgentTabID
    }()

    private let urlField = URLField()
    private let progressBar = ProgressBar(frame: .zero)
    private let bookmarksBar = BookmarksBarView()
    private var bookmarksBarHeight: NSLayoutConstraint!
    private let findBar = FindBarView()
    private var findBarHeight: NSLayoutConstraint!
    private lazy var findController = FindController(webView: webView)
    private var isFindBarVisible: Bool { findBarHeight.constant > 0 }
    private var reloadToolbarItem: NSToolbarItem?
    private var bookmarkToolbarItem: NSToolbarItem?
    private var observations: [NSKeyValueObservation] = []
    private var bookmarkObserver: NSObjectProtocol?
    private var downloads = Set<WKDownload>()
    private var suppressHistoryOnce = false

    private let suggestionsDropdown = SuggestionsDropdown()
    private lazy var completer = AddressCompleter(
        privateSearch: isPrivate,
        editingText: { [weak self] in
            guard let self, let editor = self.urlField.currentEditor(),
                  self.window?.firstResponder === editor else { return nil }
            return editor.string
        },
        render: { [weak self] suggestions in
            guard let self else { return }
            self.suggestionsDropdown.show(suggestions, below: self.urlField)
        })
    private var downloadsToolbarItem: NSToolbarItem?
    private weak var downloadsButton: NSButton?
    private let downloadsPopover = NSPopover()
    /// The key button anchors both the account menu and the save bubble, so like the
    /// downloads item it has to be a real view rather than a plain image toolbar item.
    private weak var passwordsButton: NSButton?
    private let saveBubblePopover = NSPopover()
    private(set) lazy var passwordAutofill = PasswordAutofillController(owner: self)
    private(set) lazy var passkeys = PasskeyController(owner: self)
    private var downloadsObserver: NSObjectProtocol?
    /// Open history visit for the page on screen, closed when the tab navigates away.
    private var currentVisitID: UUID?
    /// Set when the pending navigation was NOT started by the user (a redirect).
    private var pendingNavigationViaRedirect = false
    private var nextNavigationIsUserInitiated = false
    /// What the user actually typed, kept while arrow keys preview suggestions.
    private var typedTextBeforeSelection: String?
    /// Attention accounting for the page on screen: seconds accumulated while this tab
    /// was front-most and Rocket was the active app, plus the open interval's start.
    private var activeAccumulated: TimeInterval = 0
    private var activeSince: Date?
    private var focusObservers: [NSObjectProtocol] = []

    private enum ItemID {
        static let back = NSToolbarItem.Identifier("rocket.back")
        static let forward = NSToolbarItem.Identifier("rocket.forward")
        static let urlField = NSToolbarItem.Identifier("rocket.urlField")
        static let reload = NSToolbarItem.Identifier("rocket.reload")
        static let bookmark = NSToolbarItem.Identifier("rocket.bookmark")
        static let passwords = NSToolbarItem.Identifier("rocket.passwords")
        static let downloads = NSToolbarItem.Identifier("rocket.downloads")
    }

    static func makeConfiguration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        // Match Safari's user agent exactly; some sites (notably Google sign-in)
        // degrade or block the bare WKWebView agent.
        configuration.applicationNameForUserAgent = "Version/26.0 Safari/605.1.15"
        configuration.upgradeKnownHostsToHTTPS = true
        configuration.preferences.isElementFullscreenEnabled = true
        return configuration
    }

    init(configuration: WKWebViewConfiguration = BrowserWindowController.makeConfiguration(),
         incognitoSession: IncognitoSession? = nil) {
        // WebKit maps the Delete key to "go back" by default in WKWebView; Safari
        // disables that via this WebKit preference. Applied to every configuration,
        // including ones WebKit hands us for popups. Backspace still works in forms.
        let preferences = configuration.preferences
        if preferences.responds(to: NSSelectorFromString("_setBackspaceKeyNavigationEnabled:")) {
            preferences.setValue(false, forKey: "backspaceKeyNavigationEnabled")
        }
        // What actually turns the Web Inspector on. `isInspectable` alone only publishes
        // the view to Safari's Develop menu — measured: without this, `_WKInspector`
        // reports isConnected 0 and `show()` silently does nothing. Applied to every
        // configuration, popups included, so Develop works in whatever tab you are in.
        if preferences.responds(to: NSSelectorFromString("_setDeveloperExtrasEnabled:")) {
            preferences.setValue(true, forKey: "developerExtrasEnabled")
        }
        // And where it opens, which is the difference between a Web Inspector and a
        // flickering blank window. WebKit's default is *attached*: it inserts a
        // `WKInspectorWKWebView` into this window's content view and then resizes the
        // inspected view by hand — but the web view below is pinned to all four edges with
        // constraints, so Auto Layout puts it straight back over the top. Measured on a
        // clean profile: the inspector lands at 1100×500 underneath a page view still at
        // the full 1100×752, with no window of its own to close. WebKit reads this
        // preference when it builds the inspector, so setting it here is what makes even
        // WebKit's own right-click Inspect Element open in a window of its own.
        BrowserWindowController.forceDetachedInspector()
        // RocketWebView only exists to guarantee the right-click Inspect Element item;
        // popups come through this initializer too, so they get it as well.
        self.webView = RocketWebView(frame: .zero, configuration: configuration)
        self.incognitoSession = incognitoSession
        incognitoSession?.attach()
        let isPrivate = incognitoSession != nil

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 780),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false)
        super.init(window: window)

        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.title = isPrivate ? "Incognito" : "New Tab"
        window.tabbingIdentifier = isPrivate ? "rocket.private" : "rocket.browser"
        // Incognito is always dark, regardless of the system appearance. This also
        // flips the web view's prefers-color-scheme to dark for sites.
        if isPrivate { window.appearance = NSAppearance(named: .darkAqua) }
        window.toolbarStyle = .unified
        window.delegate = self
        if !window.setFrameUsingName("RocketBrowserWindow") { window.center() }
        window.setFrameAutosaveName("RocketBrowserWindow")

        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        webView.isInspectable = true

        ContentBlocker.shared.apply(to: webView, isIncognito: isPrivate)

        let content = NSView()
        // The web view is NOT pinned with constraints, on purpose. Element fullscreen
        // (a video's ⛶ button) makes WebKit re-parent the web view into its own
        // WebCoreFullScreenWindow, where it is sized by setFrame: alone. A view with
        // translatesAutoresizingMaskIntoConstraints = false and no constraints has no
        // size as far as Auto Layout is concerned, so the first layout pass in that
        // window solved it to (0, 0, 0, 0) — measured: the pass runs from the
        // makeKeyAndOrderFront: inside WebKit's own enter path. A fresh window has no
        // layout engine yet, which is why the first fullscreen worked and only the
        // second one showed a blank page (a real bug, reported as "the video goes
        // black the second time"). So the constraints go on a plain host view and the
        // web view autoresizes inside it, which is the shape WebKit expects to host.
        let webViewHost = NSView()
        webView.autoresizingMask = [.width, .height]
        webViewHost.addSubview(webView)
        bookmarksBar.translatesAutoresizingMaskIntoConstraints = false
        webViewHost.translatesAutoresizingMaskIntoConstraints = false
        progressBar.translatesAutoresizingMaskIntoConstraints = false
        findBar.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(bookmarksBar)
        content.addSubview(findBar)
        content.addSubview(webViewHost)
        content.addSubview(progressBar)
        bookmarksBarHeight = bookmarksBar.heightAnchor.constraint(equalToConstant: 28)
        // Zero-height while hidden, matching how the bookmarks bar collapses.
        findBarHeight = findBar.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            bookmarksBar.topAnchor.constraint(equalTo: content.topAnchor),
            bookmarksBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bookmarksBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bookmarksBarHeight,
            findBar.topAnchor.constraint(equalTo: bookmarksBar.bottomAnchor),
            findBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            findBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            findBarHeight,
            webViewHost.topAnchor.constraint(equalTo: findBar.bottomAnchor),
            webViewHost.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            webViewHost.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            webViewHost.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            progressBar.topAnchor.constraint(equalTo: webViewHost.topAnchor),
            progressBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            progressBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            progressBar.heightAnchor.constraint(equalToConstant: 2),
        ])
        window.contentView = content
        // Give the host its first size now so the web view starts at full size instead
        // of autoresizing up from zero.
        content.layoutSubtreeIfNeeded()
        webView.frame = webViewHost.bounds

        bookmarksBar.onOpen = { [weak self] bookmark, inNewTab in
            guard let self, let urlString = bookmark.url, let url = URL(string: urlString) else { return }
            if inNewTab {
                self.openInNewTab(url)
            } else {
                self.load(url)
            }
        }
        bookmarksBar.currentPage = { [weak self] in
            guard let self,
                  let urlString = self.webView.url?.absoluteString,
                  !urlString.isEmpty, urlString != "about:blank",
                  !NewTabPage.isNewTabURL(self.webView.url) else { return nil }
            let title = self.webView.title ?? ""
            return (title.isEmpty ? urlString : title, urlString)
        }
        updateBookmarksBarVisibility()

        bookmarkObserver = NotificationCenter.default.addObserver(
            forName: .bookmarksDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            self?.updateBookmarkItem()
        }

        // The new tab page posts here. One shared bridge handles every tab: popups
        // inherit the opener's userContentController, so a per-controller handler got
        // torn out from under the opener whenever a popup registered or closed.
        let userContent = webView.configuration.userContentController
        userContent.removeScriptMessageHandler(forName: "rocket")
        userContent.add(NewTabPageBridge.shared, name: "rocket")

        // Autofill talks on its own isolated world, which is what keeps pages from
        // seeing or calling it. Same singleton-bridge rule as above.
        userContent.removeScriptMessageHandler(forName: PasswordAutofill.handlerName,
                                               contentWorld: PasswordAutofill.world)
        userContent.add(PasswordAutofillBridge.shared,
                        contentWorld: PasswordAutofill.world,
                        name: PasswordAutofill.handlerName)
        // Passkeys answer `navigator.credentials` in the page's own world, with a reply.
        userContent.removeScriptMessageHandler(forName: Passkeys.handlerName, contentWorld: .page)
        userContent.addScriptMessageHandler(PasskeyBridge.shared, contentWorld: .page, name: Passkeys.handlerName)

        // Attention is only counted while Rocket itself is frontmost.
        let center = NotificationCenter.default
        focusObservers = [
            center.addObserver(forName: NSApplication.didBecomeActiveNotification,
                               object: nil, queue: .main) { [weak self] _ in
                self?.resumeActiveTiming()
            },
            center.addObserver(forName: NSApplication.willResignActiveNotification,
                               object: nil, queue: .main) { [weak self] _ in
                self?.pauseActiveTiming()
            },
        ]

        configureURLField()
        configureFindBar()
        configureToolbar()
        startObservations()
    }

    // MARK: - Attention timing

    private var isFrontmostTab: Bool {
        NSApp.isActive && (window?.isKeyWindow ?? false)
    }

    private func resumeActiveTiming() {
        guard activeSince == nil, isFrontmostTab else { return }
        activeSince = Date()
    }

    private func pauseActiveTiming() {
        guard let since = activeSince else { return }
        activeAccumulated += Date().timeIntervalSince(since)
        activeSince = nil
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: - Setup

    private func configureURLField() {
        urlField.placeholderString = isPrivate
            ? "Search DuckDuckGo or enter address" : "Search or enter address"
        urlField.bezelStyle = .roundedBezel
        urlField.font = .systemFont(ofSize: 13)
        urlField.usesSingleLineMode = true
        urlField.lineBreakMode = .byTruncatingTail
        urlField.cell?.sendsActionOnEndEditing = false
        urlField.delegate = self
        urlField.target = self
        urlField.action = #selector(urlFieldSubmitted(_:))

        // Editing always works against the real URL, never the shortened display form.
        urlField.onFocus = { [weak self] in
            guard let self, let url = self.webView.url, !NewTabPage.isInternalURL(url) else { return }
            self.urlField.stringValue = url.absoluteString
        }
        suggestionsDropdown.onAccept = { [weak self] suggestion in
            guard let self else { return }
            self.urlField.stringValue = suggestion.url.absoluteString
            self.load(suggestion.url)
            self.window?.makeFirstResponder(self.webView)
        }

        downloadsPopover.behavior = .transient
        downloadsPopover.contentViewController = DownloadsViewController()
        downloadsObserver = NotificationCenter.default.addObserver(
            forName: .downloadsDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            self?.updateDownloadsItem()
        }
    }

    // MARK: - Downloads

    @objc func showDownloads(_ sender: Any?) {
        // Fall back to the window's content view if the toolbar item is off-screen
        // (overflow menu, very narrow window) so the list is always reachable.
        let anchor: NSView? = downloadsButton ?? window?.contentView
        guard let anchor else { return }
        if downloadsPopover.isShown {
            downloadsPopover.performClose(nil)
            return
        }
        let rect = anchor === downloadsButton
            ? anchor.bounds
            : NSRect(x: anchor.bounds.maxX - 40, y: anchor.bounds.maxY - 1, width: 32, height: 1)
        downloadsPopover.show(relativeTo: rect, of: anchor, preferredEdge: .maxY)
    }

    /// Pops the list open the first time a download starts, the way Safari does.
    private func showDownloadsPopoverIfHidden() {
        guard !downloadsPopover.isShown, window?.isKeyWindow == true else { return }
        showDownloads(nil)
    }

    private func updateDownloadsItem() {
        let active = DownloadsManager.shared.hasActiveDownloads
        downloadsButton?.image = Self.toolbarImage(
            active ? "arrow.down.circle.fill" : "arrow.down.circle", label: "Downloads")
    }

    // MARK: - Passwords

    /// The key button's menu: the accounts saved for this site, and a way into the
    /// manager. This is the fallback for pages where field detection finds nothing,
    /// so it fills whatever login form the page does have.
    @objc func showPasswordsMenu(_ sender: Any?) {
        let menu = NSMenu()
        let store = PasswordStore.shared
        if let url = webView.url, !NewTabPage.isInternalURL(url), let host = SiteMatcher.host(from: url) {
            // Same rule as the in-page panel: no password crosses an unencrypted
            // connection, whichever way the user reached for it.
            let accounts = (store.needsRestore || !PasswordAutofillController.allowsFilling(on: url, host: host))
                ? [] : store.entries(for: host)
            if accounts.isEmpty {
                let empty = menu.addItem(withTitle: "No Saved Passwords for \(SiteMatcher.displayHost(host))",
                                         action: nil, keyEquivalent: "")
                empty.isEnabled = false
            }
            for entry in accounts {
                // A parent-domain match says which site it was actually saved under.
                let suffix = SiteMatcher.isExact(entryHost: entry.host, pageHost: host)
                    ? "" : " (\(SiteMatcher.displayHost(entry.host)))"
                let name = entry.username.isEmpty ? "password" : entry.username
                let item = menu.addItem(withTitle: "Fill \(name)\(suffix)",
                                        action: #selector(fillFromToolbar(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = entry.id
            }
            menu.addItem(.separator())
        }
        let manage = menu.addItem(withTitle: "Manage Passwords…",
                                  action: #selector(AppDelegate.showPasswordsWindow(_:)), keyEquivalent: "")
        manage.target = AppDelegate.shared
        guard let button = passwordsButton else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY + 4), in: button)
    }

    @objc private func fillFromToolbar(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        passwordAutofill.fillFromToolbar(entryID: id)
    }

    /// Where the account list and the save bubble hang when the page cannot say where
    /// its field is (a cross-origin frame): the key button, in screen coordinates.
    func passwordsAnchorScreenRect() -> NSRect? {
        guard let button = passwordsButton, let window = button.window else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    func presentSaveBubble(decision: SavePolicy.Decision, credential: PendingCredential) {
        guard window?.isVisible == true, let anchor = passwordsButton ?? window?.contentView else {
            credential.password.wipe()
            return
        }
        let bubble = PasswordSaveBubbleController(decision: decision, credential: credential)
        bubble.onSave = { [weak self] username in
            self?.saveBubblePopover.performClose(nil)
            self?.saveFromBubble(decision: decision, credential: credential, username: username)
        }
        bubble.onNever = { [weak self] in
            PasswordFlows.addNeverSave(host: credential.host)
            credential.password.wipe()
            self?.saveBubblePopover.performClose(nil)
        }
        bubble.onDismiss = { [weak self] in
            credential.password.wipe()
            self?.saveBubblePopover.performClose(nil)
        }
        saveBubblePopover.contentViewController = bubble
        saveBubblePopover.behavior = .semitransient
        // Dismissing by clicking away runs none of the callbacks above, and a popover
        // holds its content controller — and so the captured password — until it is
        // replaced. The delegate drops it the moment the bubble closes, whichever way
        // the user closed it.
        saveBubblePopover.delegate = self
        let rect = anchor === passwordsButton
            ? anchor.bounds
            : NSRect(x: anchor.bounds.maxX - 80, y: anchor.bounds.maxY - 1, width: 32, height: 1)
        saveBubblePopover.show(relativeTo: rect, of: anchor, preferredEdge: .maxY)
    }

    private func saveFromBubble(decision: SavePolicy.Decision, credential: PendingCredential, username: String) {
        PasswordFlows.ensureSetUp(from: window) { [weak self] ready in
            guard ready else { credential.password.wipe(); return }
            let store = PasswordStore.shared
            let site = SiteMatcher.displayHost(credential.host)
            let finish: (Result<Void, VaultError>) -> Void = { result in
                credential.password.wipe()
                if case .failure(let error) = result { PasswordFlows.present(error, in: self?.window) }
            }
            switch decision {
            case .offerUpdate(let entry):
                // Rocket could not tell whether the password actually changed without
                // unlocking first, so an identical one just refreshes "last used".
                let typed = credential.password.withString { $0 }
                store.mutate(reason: "update your password for \(site)", { index, secrets in
                    guard let position = index.entries.firstIndex(where: { $0.id == entry.id }),
                          var secret = secrets[entry.id] else { throw VaultError.corrupt }
                    if secret.password != typed {
                        secret.password = typed
                        secrets[entry.id] = secret
                        index.entries[position].modified = Date()
                    }
                    index.entries[position].username = username
                    index.entries[position].lastUsed = Date()
                }, completion: finish)
            default:
                let entry = PasswordEntry(host: credential.host, url: credential.url,
                                          username: username, lastUsed: Date())
                let secret = credential.password.withString {
                    PasswordSecret(password: $0, notes: nil, otpAuth: nil)
                }
                store.add(entry, secret: secret, reason: "save your password for \(site)", completion: finish)
            }
        }
    }

    // MARK: - Find in page

    private func configureFindBar() {
        findBar.isHidden = true
        findBar.onQueryChanged = { [weak self] text in
            self?.findController.search(text)
        }
        findBar.onNext = { [weak self] in self?.findController.step(1) }
        findBar.onPrevious = { [weak self] in self?.findController.step(-1) }
        findBar.onClose = { [weak self] in self?.hideFindBar(nil) }
        findController.onResults = { [weak self] total, index, scanning in
            self?.findBar.showResults(total: total, index: index, scanning: scanning)
        }
    }

    private func setFindBarVisible(_ visible: Bool) {
        guard visible != isFindBarVisible else { return }
        if visible { findBar.isHidden = false }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            findBarHeight.animator().constant = visible ? FindBarView.barHeight : 0
        } completionHandler: { [weak self] in
            guard let self else { return }
            if !self.isFindBarVisible { self.findBar.isHidden = true }
        }
    }

    // MARK: - Address bar suggestions

    private func refreshSuggestions() {
        // Read the field editor, not stringValue: it is the authority mid-edit.
        completer.update(for: urlField.currentEditor()?.string ?? urlField.stringValue)
    }

    private func configureToolbar() {
        let toolbar = NSToolbar(identifier: "RocketToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.centeredItemIdentifiers = [ItemID.urlField]
        window?.toolbar = toolbar
    }

    private func startObservations() {
        observations = [
            webView.observe(\.url) { [weak self] _, _ in
                self?.syncURLField()
                self?.updateBookmarkItem()
            },
            webView.observe(\.title) { [weak self] webView, _ in
                self?.updateWindowTitle()
                // The title lands after the visit is recorded, and can change again
                // while the page is open, so the history row is stamped from here.
                if let visitID = self?.currentVisitID {
                    HistoryStore.shared.setTitle(id: visitID, webView.title)
                }
            },
            webView.observe(\.estimatedProgress) { [weak self] webView, _ in
                self?.progressBar.progress = webView.estimatedProgress
            },
            webView.observe(\.isLoading) { [weak self] webView, _ in
                self?.progressBar.isLoading = webView.isLoading
                self?.updateReloadItem()
                self?.window?.toolbar?.validateVisibleItems()
            },
            webView.observe(\.canGoBack) { [weak self] _, _ in
                self?.window?.toolbar?.validateVisibleItems()
            },
            webView.observe(\.canGoForward) { [weak self] _, _ in
                self?.window?.toolbar?.validateVisibleItems()
            },
        ]
    }

    // MARK: - State updates

    private func updateWindowTitle() {
        let pageTitle = webView.title ?? ""
        let fallback = webView.url?.host ?? "New Tab"
        let title = pageTitle.isEmpty ? fallback : pageTitle
        // No marker in the title: an incognito window is always dark and never merges
        // with normal tabs, so its chrome already says private on every tab.
        window?.title = title
    }

    private func syncURLField(force: Bool = false) {
        if !force, let editor = urlField.currentEditor(), window?.firstResponder === editor {
            return
        }
        // Unfocused, the field shows the simplified form ("google.com — hello").
        // Focusing it swaps in the real URL so editing and copying are unaffected.
        urlField.stringValue = NewTabPage.isInternalURL(webView.url)
            ? "" : URLDisplay.displayString(for: webView.url)
    }

    func updateBookmarksBarVisibility() {
        let show = UserDefaults.standard.object(forKey: "ShowBookmarksBar") as? Bool ?? true
        bookmarksBar.isHidden = !show
        bookmarksBarHeight.constant = show ? 28 : 0
    }

    private func updateReloadItem() {
        let symbol = webView.isLoading ? "xmark" : "arrow.clockwise"
        let label = webView.isLoading ? "Stop" : "Reload"
        reloadToolbarItem?.image = Self.toolbarImage(symbol, label: label)
        reloadToolbarItem?.label = label
        reloadToolbarItem?.toolTip = label
    }

    private func updateBookmarkItem() {
        let bookmarked = webView.url.map { BookmarkStore.shared.containsBookmark(url: $0.absoluteString) } ?? false
        bookmarkToolbarItem?.image = Self.toolbarImage(bookmarked ? "star.fill" : "star",
                                                       label: "Bookmark")
    }

    // MARK: - Loading

    func load(_ url: URL) {
        // Marks this navigation as deliberate, so the history recorder does not
        // mistake a typed URL or a bookmark for a redirect hop.
        nextNavigationIsUserInitiated = true
        webView.load(URLRequest(url: url))
    }

    @discardableResult
    func openInNewTab(_ url: URL?) -> BrowserWindowController {
        let configuration = webView.configuration.copy() as! WKWebViewConfiguration
        let controller = BrowserWindowController(configuration: configuration, incognitoSession: incognitoSession)
        AppDelegate.shared.register(controller)
        attachAsTab(controller)
        if let url {
            controller.load(url)
        } else {
            controller.openNewTabPage()
        }
        return controller
    }

    func openNewTabPage() {
        if isPrivate {
            // The normal start page is a shared on-disk file rendering suggestion
            // chips learned from normal-browsing history — neither belongs here.
            NewTabPage.openIncognito(in: webView)
        } else {
            NewTabPage.open(in: webView)
        }
        focusAddressBar(nil)
    }

    private func attachAsTab(_ controller: BrowserWindowController) {
        if let hostWindow = window, let newWindow = controller.window {
            hostWindow.addTabbedWindow(newWindow, ordered: .above)
            newWindow.makeKeyAndOrderFront(nil)
        } else {
            controller.showWindow(nil)
        }
    }

    // MARK: - Actions

    @objc func navigateBack(_ sender: Any?) {
        webView.goBack()
    }

    @objc func navigateForward(_ sender: Any?) {
        webView.goForward()
    }

    @objc func reloadPage(_ sender: Any?) {
        webView.reload()
    }

    /// Adds or removes this tab's site from the always-dark list. Removing works on
    /// whichever listed site covers the page, so a subdomain can turn its parent off.
    @objc func toggleSiteDarkMode(_ sender: Any?) {
        if let listed = DarkMode.listedSite(for: webView.url) {
            DarkMode.sites.remove(listed)
            AppDelegate.shared.reapplyDarkMode(reloading: listed)
        } else if let key = DarkMode.siteKey(for: webView.url) {
            DarkMode.sites.insert(key)
            AppDelegate.shared.reapplyDarkMode(reloading: key)
        }
    }

    @objc func showFindBar(_ sender: Any?) {
        ImageTextScanner.warmUp()
        let wasVisible = isFindBarVisible
        setFindBarVisible(true)
        // Opening on a fresh selection searches for it, the way Safari does. An already
        // open bar just takes focus back so ⌘F never destroys what is being typed.
        guard !wasVisible else {
            findBar.focusField()
            return
        }
        findController.currentSelection { [weak self] selection in
            guard let self else { return }
            if !selection.isEmpty {
                self.findBar.field.stringValue = selection
                self.findController.search(selection, immediately: true)
            } else if !self.findBar.field.stringValue.isEmpty {
                self.findController.search(self.findBar.field.stringValue, immediately: true)
            }
            self.findBar.focusField()
        }
    }

    @objc func hideFindBar(_ sender: Any?) {
        setFindBarVisible(false)
        findController.clear()
        findBar.showResults(total: 0, index: -1, scanning: false)
        window?.makeFirstResponder(webView)
    }

    @objc func findNext(_ sender: Any?) {
        guard isFindBarVisible else { showFindBar(sender); return }
        findController.step(1)
    }

    @objc func findPrevious(_ sender: Any?) {
        guard isFindBarVisible else { showFindBar(sender); return }
        findController.step(-1)
    }

    @objc func useSelectionForFind(_ sender: Any?) {
        findController.currentSelection { [weak self] selection in
            guard let self, !selection.isEmpty else { return }
            self.setFindBarVisible(true)
            self.findBar.field.stringValue = selection
            self.findController.search(selection, immediately: true)
        }
    }

    @objc func stopLoadingPage(_ sender: Any?) {
        webView.stopLoading()
    }

    @objc func reloadOrStop(_ sender: Any?) {
        if webView.isLoading {
            webView.stopLoading()
        } else {
            webView.reload()
        }
    }

    @objc func focusAddressBar(_ sender: Any?) {
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(urlField)
    }

    @objc func goHome(_ sender: Any?) {
        load(AppDelegate.homepage)
    }

    @objc func pageZoomIn(_ sender: Any?) {
        webView.pageZoom = min(webView.pageZoom + 0.1, 3.0)
        resetMagnification()
    }

    @objc func pageZoomOut(_ sender: Any?) {
        webView.pageZoom = max(webView.pageZoom - 0.1, 0.5)
        resetMagnification()
    }

    @objc func pageZoomActual(_ sender: Any?) {
        webView.pageZoom = 1.0
        resetMagnification()
    }

    /// `magnification` (trackpad pinch) is a separate property from `pageZoom`, and a
    /// stray pinch otherwise sticks forever: the whole rendered surface stays larger
    /// than the viewport, so the page pans in both directions and even position:fixed
    /// chrome like a sidebar drifts. Keyboard zoom is authoritative, so it clears it.
    private func resetMagnification() {
        if webView.magnification != 1.0 {
            webView.setMagnification(1.0, centeredAt: .zero)
        }
    }

    override func newWindowForTab(_ sender: Any?) {
        openInNewTab(nil)
    }

    /// ⌘1–⌘9: switch to the Nth tab in this window's tab group (⌘9 clamps to the last).
    @objc func selectTabByNumber(_ sender: NSMenuItem) {
        guard let group = window?.tabGroup, !group.windows.isEmpty else { return }
        let index = min(sender.tag, group.windows.count) - 1
        guard index >= 0 else { return }
        group.selectedWindow = group.windows[index]
    }

    @objc func openFile(_ sender: Any?) {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
    }

    @objc func toggleBookmark(_ sender: Any?) {
        guard let urlString = webView.url?.absoluteString,
              !urlString.isEmpty, urlString != "about:blank",
              !NewTabPage.isNewTabURL(webView.url) else { return }
        let store = BookmarkStore.shared
        if store.containsBookmark(url: urlString) {
            store.removeBookmark(url: urlString)
        } else {
            let pageTitle = webView.title ?? ""
            store.addBookmark(Bookmark(title: pageTitle.isEmpty ? urlString : pageTitle, url: urlString))
        }
        updateBookmarkItem()
    }

    @objc private func urlFieldSubmitted(_ sender: Any?) {
        guard let url = URLResolver.resolve(urlField.stringValue, privateSearch: isPrivate) else { return }
        load(url)
        window?.makeFirstResponder(webView)
    }

    // MARK: - Error page

    private func showErrorPage(_ error: Error) {
        let nsError = error as NSError
        if nsError.code == NSURLErrorCancelled { return }
        // 102: frame load interrupted (e.g. a navigation became a download); 204: plugin handled.
        if nsError.domain == "WebKitErrorDomain", [102, 204].contains(nsError.code) { return }

        let failingURL = nsError.userInfo[NSURLErrorFailingURLErrorKey] as? URL
        suppressHistoryOnce = true
        let html = """
        <!doctype html>
        <meta charset="utf-8">
        <meta name="color-scheme" content="light dark">
        <style>
            :root { --bg: #fafafa; --text: #171717; --muted: #525252; --faint: #737373; }
            @media (prefers-color-scheme: dark) {
                :root { --bg: #141415; --text: #ededed; --muted: #a1a1a6; --faint: #85858b; }
            }
            html { background: var(--bg); }
            body { margin: 0; min-height: 100vh; display: flex; align-items: center;
                   justify-content: center; color: var(--text);
                   font: 13px/20px -apple-system, BlinkMacSystemFont, sans-serif; }
            main { max-width: 480px; padding: 32px; }
            h1 { margin: 0 0 8px; font-size: 20px; line-height: 28px; font-weight: 500; }
            p { margin: 0; color: var(--muted); }
            .url { margin-top: 16px; color: var(--faint); word-break: break-all;
                   font: 12px/16px ui-monospace, "SF Mono", Menlo, monospace; }
        </style>
        <main>
            <h1>Rocket can’t open this page</h1>
            <p>\(htmlEscaped(nsError.localizedDescription))</p>
            <p class="url">\(htmlEscaped(failingURL?.absoluteString ?? ""))</p>
        </main>
        """
        webView.loadHTMLString(html, baseURL: failingURL)
    }
}

// MARK: - NSPopoverDelegate

extension BrowserWindowController: NSPopoverDelegate {
    /// Releases the save bubble, and with it the captured password, as soon as the
    /// popover goes away — including the click-outside dismissal that runs no callback.
    func popoverDidClose(_ notification: Notification) {
        guard notification.object as? NSPopover === saveBubblePopover else { return }
        saveBubblePopover.contentViewController = nil
    }
}

// MARK: - NSWindowDelegate

extension BrowserWindowController: NSWindowDelegate {
    func windowDidBecomeKey(_ notification: Notification) {
        resumeActiveTiming()
    }

    func windowDidResignKey(_ notification: Notification) {
        pauseActiveTiming()
        // The panel is a child window that would otherwise float over whatever the
        // user switched to.
        passwordAutofill.hideDropdown()
    }

    func windowWillClose(_ notification: Notification) {
        // Stamp the dwell time for the page on screen, then offer the tab to ⇧⌘T.
        pauseActiveTiming()
        closeCurrentVisit()
        for observer in focusObservers { NotificationCenter.default.removeObserver(observer) }
        focusObservers.removeAll()
        suggestionsDropdown.hide()
        findController.teardown()
        // Drops any captured password on the floor rather than carrying it past the
        // tab that produced it. The script message handler is NOT removed: the bridge
        // is a shared singleton, exactly like NewTabPageBridge.
        passwordAutofill.teardown()
        if !isPrivate, let url = webView.url, !NewTabPage.isNewTabURL(url) {
            AppDelegate.shared.recordClosedTab(url: url, title: webView.title)
        }
        if let downloadsObserver {
            NotificationCenter.default.removeObserver(downloadsObserver)
            self.downloadsObserver = nil
        }
        observations.removeAll()
        if let bookmarkObserver {
            NotificationCenter.default.removeObserver(bookmarkObserver)
            self.bookmarkObserver = nil
        }
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        // Last window out destroys the session's data store — the on-disk files
        // are deleted as soon as the web view releases them.
        incognitoSession?.detach()
        AppDelegate.shared.unregister(self)
        // After unregister, so the debounced snapshot sees this tab already gone.
        // Quitting fires this for every window; the store coalesces those into one
        // write, and applicationWillTerminate flushes whatever is still pending.
        AppDelegate.shared.scheduleSessionSave()
    }
}

// MARK: - Toolbar

extension BrowserWindowController: NSToolbarDelegate {

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [ItemID.back, ItemID.forward, .flexibleSpace,
         ItemID.urlField, .flexibleSpace, ItemID.reload, ItemID.bookmark,
         ItemID.passwords, ItemID.downloads]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar,
                 itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch itemIdentifier {
        case ItemID.back:
            let item = makeButton(itemIdentifier, symbol: "chevron.backward", label: "Back",
                                  action: #selector(navigateBack(_:)))
            item.isNavigational = true
            return item
        case ItemID.forward:
            let item = makeButton(itemIdentifier, symbol: "chevron.forward", label: "Forward",
                                  action: #selector(navigateForward(_:)))
            item.isNavigational = true
            return item
        case ItemID.reload:
            let item = makeButton(itemIdentifier, symbol: "arrow.clockwise", label: "Reload",
                                  action: #selector(reloadOrStop(_:)))
            reloadToolbarItem = item
            return item
        case ItemID.bookmark:
            let item = makeButton(itemIdentifier, symbol: "star", label: "Bookmark",
                                  action: #selector(toggleBookmark(_:)))
            bookmarkToolbarItem = item
            return item
        case ItemID.passwords:
            // A custom view for the same reason as downloads below: the account menu
            // and the save bubble both need a concrete anchor.
            let button = NSButton(image: Self.toolbarImage("key", label: "Passwords")!,
                                  target: self, action: #selector(showPasswordsMenu(_:)))
            button.bezelStyle = .texturedRounded
            button.setButtonType(.momentaryPushIn)
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.view = button
            item.label = "Passwords"
            item.toolTip = "Passwords"
            passwordsButton = button
            return item
        case ItemID.downloads:
            // A custom view (not a plain image item) so the popover always has a
            // concrete anchor to attach to.
            let button = NSButton(image: Self.toolbarImage("arrow.down.circle", label: "Downloads")!,
                                  target: self, action: #selector(showDownloads(_:)))
            button.bezelStyle = .texturedRounded
            button.setButtonType(.momentaryPushIn)
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.view = button
            item.label = "Downloads"
            item.toolTip = "Downloads"
            downloadsButton = button
            downloadsToolbarItem = item
            return item
        case ItemID.urlField:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "Address"
            item.view = urlField
            urlField.translatesAutoresizingMaskIntoConstraints = false
            urlField.widthAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
            urlField.widthAnchor.constraint(lessThanOrEqualToConstant: 720).isActive = true
            let preferred = urlField.widthAnchor.constraint(equalToConstant: 640)
            preferred.priority = .defaultLow
            preferred.isActive = true
            return item
        default:
            return nil
        }
    }

    /// One configuration for every toolbar symbol, so the custom-view buttons (key,
    /// downloads) draw at the same size and weight as the plain image items. Filled
    /// variants mean an active state only: bookmarked, downloading.
    static func toolbarImage(_ symbol: String, label: String) -> NSImage? {
        NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(textStyle: .body, scale: .large))
    }

    private func makeButton(_ identifier: NSToolbarItem.Identifier,
                            symbol: String, label: String, action: Selector) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.image = Self.toolbarImage(symbol, label: label)
        item.label = label
        item.toolTip = label
        item.isBordered = true
        item.target = self
        item.action = action
        return item
    }
}

// MARK: - Validation

extension BrowserWindowController: NSToolbarItemValidation {
    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        switch item.itemIdentifier {
        case ItemID.back: return webView.canGoBack
        case ItemID.forward: return webView.canGoForward
        default: return true
        }
    }
}

extension BrowserWindowController: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(navigateBack(_:)):
            return webView.canGoBack
        case #selector(navigateForward(_:)):
            return webView.canGoForward
        case #selector(stopLoadingPage(_:)):
            return webView.isLoading
        case #selector(toggleSiteDarkMode(_:)):
            let key = DarkMode.siteKey(for: webView.url)
            menuItem.title = key.map { "Dark Mode for \($0)" } ?? "Dark Mode for This Site"
            menuItem.state = DarkMode.applies(to: webView.url) && key != nil ? .on : .off
            // With every site already dark, there is nothing per-site to switch.
            return key != nil && !DarkMode.isEnabled
        case #selector(findNext(_:)), #selector(findPrevious(_:)):
            return isFindBarVisible || !findBar.field.stringValue.isEmpty
        case #selector(hideFindBar(_:)):
            return isFindBarVisible
        case #selector(showWebInspector(_:)):
            menuItem.title = inspectorIsVisible ? "Close Web Inspector" : "Show Web Inspector"
            return inspector != nil
        case #selector(showJavaScriptConsole(_:)), #selector(inspectElement(_:)):
            return inspector != nil
        case #selector(viewPageSource(_:)):
            return webView.url != nil && !NewTabPage.isInternalURL(webView.url)
        case #selector(watchSelectedValue(_:)), #selector(compareSelectedValue(_:)):
            // Never in incognito: a watch is a URL written to disk and reloaded for days.
            return !isPrivate && webView.url != nil && !NewTabPage.isInternalURL(webView.url)
        case #selector(toggleBookmark(_:)):
            guard let urlString = webView.url?.absoluteString,
                  !urlString.isEmpty, urlString != "about:blank",
                  !NewTabPage.isNewTabURL(webView.url) else {
                menuItem.title = "Add Bookmark"
                return false
            }
            menuItem.title = BookmarkStore.shared.containsBookmark(url: urlString) ? "Remove Bookmark" : "Add Bookmark"
            return true
        default:
            return true
        }
    }
}

// MARK: - URL field delegate

extension BrowserWindowController: NSTextFieldDelegate {

    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSTextField === urlField else { return }
        typedTextBeforeSelection = nil
        refreshSuggestions()
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard notification.object as? NSTextField === urlField else { return }
        suggestionsDropdown.hide()
        typedTextBeforeSelection = nil
        // Deferred deliberately. AppKit order is doCommandBy → this → the field's
        // action, so resetting the text here synchronously blanked the very string a
        // submission was about to read, and Return silently did nothing.
        DispatchQueue.main.async { [weak self] in
            self?.syncURLField(force: true)
        }
    }

    /// Arrow keys preview the highlighted suggestion in the field, and stepping off
    /// the list puts the user's own text back rather than stranding a suggestion.
    private func previewSelection(moving delta: Int, in textView: NSTextView) {
        if typedTextBeforeSelection == nil { typedTextBeforeSelection = textView.string }
        if let suggestion = suggestionsDropdown.moveSelection(by: delta) {
            urlField.stringValue = suggestion.title
        } else {
            urlField.stringValue = typedTextBeforeSelection ?? ""
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === urlField else { return false }

        switch commandSelector {
        case #selector(NSResponder.cancelOperation(_:)):
            suggestionsDropdown.hide()
            syncURLField(force: true)
            window?.makeFirstResponder(webView)
            return true

        case #selector(NSResponder.moveDown(_:)) where suggestionsDropdown.isVisible:
            previewSelection(moving: 1, in: textView)
            return true

        case #selector(NSResponder.moveUp(_:)) where suggestionsDropdown.isVisible:
            previewSelection(moving: -1, in: textView)
            return true

        case #selector(NSResponder.insertNewline(_:)):
            // Read the typed text HERE. This runs before the field ends editing, so it
            // is the last point at which the field still holds what the user typed.
            let typed = textView.string
            let selected = suggestionsDropdown.selectedSuggestion
            suggestionsDropdown.hide()
            typedTextBeforeSelection = nil
            // Handling it fully (returning true) also stops the default action from
            // firing, so the outcome no longer depends on AppKit's callback order.
            if let target = selected?.url ?? URLResolver.resolve(typed, privateSearch: isPrivate) {
                load(target)
                window?.makeFirstResponder(webView)
            }
            return true

        default:
            return false
        }
    }
}

// MARK: - WKNavigationDelegate

extension BrowserWindowController: WKNavigationDelegate {

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        let webSchemes = ["http", "https", "about", "file", "blob", "data", "javascript"]
        if !scheme.isEmpty, !webSchemes.contains(scheme) {
            // mailto:, facetime:, app deep links, etc. — hand off to the system.
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        if navigationAction.targetFrame?.isMainFrame ?? false {
            // .other covers scripted and meta-refresh navigation; anything the user
            // actually triggered arrives as a link, a form, a reload or back/forward.
            pendingNavigationViaRedirect = !nextNavigationIsUserInitiated
                && navigationAction.navigationType == .other
            nextNavigationIsUserInitiated = false
        }
        if navigationAction.navigationType == .linkActivated,
           navigationAction.modifierFlags.contains(.command) {
            openInNewTab(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        // `Content-Disposition: attachment` is the server saying "save this", and it
        // arrives on types WebKit can perfectly well display — Canva's PNG exports, a
        // PDF, a CSV. Showing those inline is how a download turned into a page, or,
        // in the hidden iframe sites use to trigger downloads, into nothing at all.
        // The `download` attribute does not cover this: WebKit ignores it cross-origin,
        // as the spec says, so the response header is the only signal left.
        let disposition = (navigationResponse.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")?
            .trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        let isAttachment = disposition.hasPrefix("attachment")
        decisionHandler(navigationResponse.canShowMIMEType && !isAttachment ? .allow : .download)
    }

    /// WebKit's own right-click items — Download Image, Download Linked File, Download
    /// Video — hand their WKDownload to the navigation delegate through this private
    /// call and nothing else. Left unimplemented, the download has no delegate to name
    /// a destination and WebKit cancels it without a word, which is what "Download
    /// Image does nothing" was. Verified against this macOS's WebKit: the selector is
    /// in the shared cache, and no public equivalent exists.
    @objc(_webView:contextMenuDidCreateDownload:)
    func webView(_ webView: WKWebView, contextMenuDidCreateDownload download: WKDownload) {
        began(download, suggestedName: download.originalRequest?.url?.lastPathComponent ?? "Download")
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        began(download, suggestedName: navigationAction.request.url?.lastPathComponent ?? "Download")
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        began(download, suggestedName: navigationResponse.response.suggestedFilename ?? "Download")
    }

    private func began(_ download: WKDownload, suggestedName: String) {
        DownloadsManager.shared.begin(download, suggestedName: suggestedName)
        // A tab opened only to carry a download (window.open / target=_blank to an
        // attachment) has nothing to show once WebKit takes the response away from it.
        // Safari closes that window; so does this. The download lives in
        // DownloadsManager and outlives the tab, and the last window is never closed.
        if webView.backForwardList.currentItem == nil, (window?.tabbedWindows?.count ?? 0) > 1 {
            window?.close()
            return
        }
        showDownloadsPopoverIfHidden()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // A login submitted on the previous page is offered here: reaching a new page
        // is the closest thing to evidence that the sign-in worked.
        passwordAutofill.pageFinished()
        // A find bar left open should describe the page now on screen.
        if isFindBarVisible, !findBar.field.stringValue.isEmpty {
            findController.search(findBar.field.stringValue, immediately: true)
        }
        let viaRedirect = pendingNavigationViaRedirect
        pendingNavigationViaRedirect = false
        // Outside the history guards below: the session is what the tabs are showing,
        // which is worth saving even for a page that is never recorded in history.
        if !isPrivate {
            AppDelegate.shared.scheduleSessionSave()
        }
        if suppressHistoryOnce {
            suppressHistoryOnce = false
            return
        }
        guard !isPrivate, SuggestionEngine.shared.isEnabled,
              let url = webView.url,
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return }
        currentVisitID = HistoryStore.shared.record(url: url, viaRedirect: viaRedirect)
        // A sign-in hop is the one place where the next host is both predictable and
        // worth connecting to early; everywhere else this is a no-op.
        if let host = url.host { WaypointPreconnect.preconnect(from: webView, on: host) }
    }

    /// A server 3xx always means this page was a hop, never a destination the user chose.
    func webView(_ webView: WKWebView,
                 didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        pendingNavigationViaRedirect = true
    }

    /// Closes the previous visit the moment the tab starts going somewhere else — the
    /// dwell time this produces is what separates waypoints from real destinations.
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        DarkMode.updateAppearance(of: webView)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        closeCurrentVisit()
        // The engine was injected into the outgoing document; it leaves with it.
        findController.pageChanged()
        passwordAutofill.pageChanged()
    }

    func closeCurrentVisit() {
        pauseActiveTiming()
        if let currentVisitID {
            HistoryStore.shared.closeVisit(id: currentVisitID, activeTime: activeAccumulated)
            self.currentVisitID = nil
        }
        activeAccumulated = 0
        // The tab is still in front, so attention on the next page starts immediately.
        resumeActiveTiming()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        showErrorPage(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        showErrorPage(error)
    }

    func webView(_ webView: WKWebView,
                 didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let method = challenge.protectionSpace.authenticationMethod
        guard method == NSURLAuthenticationMethodHTTPBasic || method == NSURLAuthenticationMethodHTTPDigest,
              challenge.previousFailureCount < 3,
              let window else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        let alert = NSAlert()
        alert.messageText = "Sign in to \(challenge.protectionSpace.host)"
        alert.informativeText = "This site requires a username and password."
        alert.addButton(withTitle: "Sign In")
        alert.addButton(withTitle: "Cancel")

        let userField = NSTextField(frame: NSRect(x: 0, y: 32, width: 260, height: 24))
        userField.placeholderString = "Username"
        let passwordField = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        passwordField.placeholderString = "Password"
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 56))
        container.addSubview(userField)
        container.addSubview(passwordField)
        alert.accessoryView = container
        alert.window.initialFirstResponder = userField

        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn {
                let credential = URLCredential(user: userField.stringValue,
                                               password: passwordField.stringValue,
                                               persistence: .forSession)
                completionHandler(.useCredential, credential)
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }
    }
}

// MARK: - WKUIDelegate

extension BrowserWindowController: WKUIDelegate {

    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        // target=_blank / window.open — must use the provided configuration as-is.
        let controller = BrowserWindowController(configuration: configuration, incognitoSession: incognitoSession)
        AppDelegate.shared.register(controller)
        attachAsTab(controller)
        return controller.webView
    }

    func webViewDidClose(_ webView: WKWebView) {
        window?.close()
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        guard let window else { completionHandler(); return }
        let alert = NSAlert()
        alert.messageText = frame.securityOrigin.host.isEmpty
            ? "This page says" : "\(frame.securityOrigin.host) says"
        alert.informativeText = message
        alert.beginSheetModal(for: window) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        guard let window else { completionHandler(false); return }
        let alert = NSAlert()
        alert.messageText = frame.securityOrigin.host.isEmpty
            ? "This page says" : "\(frame.securityOrigin.host) says"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            completionHandler(response == .alertFirstButtonReturn)
        }
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        guard let window else { completionHandler(nil); return }
        let alert = NSAlert()
        alert.messageText = frame.securityOrigin.host.isEmpty
            ? "This page says" : "\(frame.securityOrigin.host) says"
        alert.informativeText = prompt
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = defaultText ?? ""
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { response in
            completionHandler(response == .alertFirstButtonReturn ? field.stringValue : nil)
        }
    }

    func webView(_ webView: WKWebView,
                 runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping ([URL]?) -> Void) {
        guard let window else { completionHandler(nil); return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        panel.beginSheetModal(for: window) { response in
            completionHandler(response == .OK ? panel.urls : nil)
        }
    }

    func webView(_ webView: WKWebView,
                 requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.prompt)
    }
}

extension BrowserWindowController {
    /// Confirms, then drops a host from the suggestion model and redraws the page.
    func confirmExcludeSuggestion(host: String) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Stop suggesting \(host)?"
        alert.informativeText = """
        \(host) will no longer appear as a new tab suggestion. Your history is not \
        changed, and you can undo this from Tools ▸ New Tab Suggestions ▸ Excluded Websites.
        """
        alert.addButton(withTitle: "Stop Suggesting")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            SuggestionEngine.shared.excludeHost(host)
            if NewTabPage.isNewTabURL(self.webView.url) {
                NewTabPage.open(in: self.webView)
            }
        }
    }
}

// MARK: - Develop

extension BrowserWindowController {

    /// WebKit ships no public way to open the inspector — only the context menu item
    /// does — so the Develop menu goes through `_WKInspector`, guarded the same way as
    /// the backspace preference. Losing the private class costs the menu, not the tab.
    private var inspector: NSObject? {
        guard webView.responds(to: NSSelectorFromString("_inspector")) else { return nil }
        return webView.value(forKey: "_inspector") as? NSObject
    }

    private var inspectorIsVisible: Bool {
        guard let inspector, inspector.responds(to: NSSelectorFromString("isVisible")) else { return false }
        return (inspector.value(forKey: "isVisible") as? Bool) ?? false
    }

    private func callInspector(_ name: String) {
        // WebKit rewrites the preference whenever the inspector is docked or undocked, so
        // reassert it here too: docking it by hand would otherwise bring back the blank
        // flickering panel for the rest of the session.
        Self.forceDetachedInspector()
        let selector = NSSelectorFromString(name)
        guard let inspector, inspector.responds(to: selector) else { return }
        inspector.perform(selector)
    }

    /// Detached is the only mode that works in a window that lays its web view out with
    /// constraints — the reasoning is beside the call in `init`.
    ///
    /// ponytail: this overrides docking the inspector by hand. Making attached work means
    /// laying the web view out by frame instead of by constraints.
    static func forceDetachedInspector() {
        UserDefaults.standard.set(
            false, forKey: "__WebInspectorPageGroupLevel1__.WebKit2InspectorStartsAttached")
    }

    /// Toggles, the way ⌥⌘I does in Safari.
    @objc func showWebInspector(_ sender: Any?) {
        callInspector(inspectorIsVisible ? "close" : "show")
    }

    /// The right-click item. Separate from the toggle above on purpose: menu validation
    /// renames that one to "Close Web Inspector" while the inspector is open, which is
    /// right for ⌥⌘I and wrong for a context menu that says Inspect Element.
    @objc func inspectElement(_ sender: Any?) {
        callInspector("show")
    }

    /// Right-click ▸ Read Aloud. Reads the top frame's selection; text selected inside
    /// an iframe comes back empty and nothing happens.
    @objc func readAloud(_ sender: Any?) {
        // ponytail: main frame only; evaluate in every frame if iframe text matters.
        webView.evaluateJavaScript("String(window.getSelection())") { [weak self] value, _ in
            guard let self, let text = value as? String else { return }
            ReadAloud.shared.speak(text, in: self.webView.superview ?? self.webView)
        }
    }

    @objc func stopReadingAloud(_ sender: Any?) {
        ReadAloud.shared.stop()
    }

    @objc func showJavaScriptConsole(_ sender: Any?) {
        callInspector("showConsole")
    }

    @objc func reloadIgnoringCache(_ sender: Any?) {
        webView.reloadFromOrigin()
    }

    /// Opens the page's markup in a new tab. This is the live DOM, not the bytes the
    /// server sent — which is the useful answer when a script wrote half the page, and
    /// worth knowing when it isn't, so the header says so.
    @objc func viewPageSource(_ sender: Any?) {
        guard let url = webView.url, !NewTabPage.isInternalURL(url) else { return }
        webView.callAsyncJavaScript("return document.documentElement.outerHTML;",
                                    in: nil, in: .defaultClient) { [weak self] result in
            guard let self, case .success(let raw) = result, let html = raw as? String else { return }
            self.openBlankTab().showSource(html, of: url)
        }
    }

    /// `openInNewTab(nil)` cannot be used for a tab whose content Rocket supplies
    /// itself: it starts the new tab page loading, and what follows loses the race
    /// against it — the tab ends up showing the start page. This opens the same tab
    /// without giving it anything to load first.
    func openBlankTab() -> BrowserWindowController {
        let configuration = webView.configuration.copy() as! WKWebViewConfiguration
        let controller = BrowserWindowController(configuration: configuration,
                                                 incognitoSession: incognitoSession)
        AppDelegate.shared.register(controller)
        attachAsTab(controller)
        return controller
    }

    func showSource(_ html: String, of url: URL) {
        let page = """
        <!doctype html>
        <meta charset="utf-8">
        <meta name="color-scheme" content="light dark">
        <title>Source of \(htmlEscaped(url.absoluteString))</title>
        <style>
            :root { --bg: #fafafa; --text: #171717; --muted: #525252; --faint: #737373;
                    --hairline: rgba(23, 23, 23, .08); }
            @media (prefers-color-scheme: dark) {
                :root { --bg: #141415; --text: #ededed; --muted: #a1a1a6; --faint: #85858b;
                        --hairline: rgba(237, 237, 237, .08); }
            }
            body { margin: 0; background: var(--bg); color: var(--text); }
            header { position: sticky; top: 0; padding: 8px 16px; background: var(--bg);
                     border-bottom: 1px solid var(--hairline); color: var(--muted);
                     font: 12px/16px -apple-system, BlinkMacSystemFont, sans-serif;
                     word-break: break-all; }
            header .url { color: var(--faint);
                          font-family: ui-monospace, "SF Mono", Menlo, monospace; }
            pre { margin: 0; padding: 16px; white-space: pre-wrap; word-break: break-word;
                  font: 12px/18px ui-monospace, "SF Mono", Menlo, monospace; }
        </style>
        <header>Live DOM of <span class="url">\(htmlEscaped(url.absoluteString))</span>, \
        not the bytes the server sent</header>
        <pre>\(htmlEscaped(html))</pre>
        """
        suppressHistoryOnce = true
        webView.loadHTMLString(page, baseURL: nil)
        window?.makeFirstResponder(webView)
    }
}

// MARK: - Watched values

extension BrowserWindowController {

    /// Turns the current selection into a watched value. What gets watched is the whole
    /// element's text rather than the characters that happened to be highlighted — the
    /// later checks read the element — so the confirmation shows what Rocket will
    /// actually be reading, not what the mouse dragged over.
    @objc func watchSelectedValue(_ sender: Any?) {
        captureSelectedValue { url, title, selector, value, window in
            self.confirmWatch(url: url, title: title, selector: selector, value: value, in: window)
        }
    }

    /// Same capture, same refusal, one extra question: which comparison this value
    /// joins. Everything after that is the watch machinery — a comparison is a name
    /// shared by several watches, not a second kind of thing.
    @objc func compareSelectedValue(_ sender: Any?) {
        captureSelectedValue { url, title, selector, value, window in
            self.confirmComparison(url: url, title: title, selector: selector, value: value, in: window)
        }
    }

    private func captureSelectedValue(
        _ body: @escaping (_ url: URL, _ title: String, _ selector: String,
                           _ value: String, _ window: NSWindow) -> Void) {
        guard let window, !isPrivate, let url = webView.url, !NewTabPage.isInternalURL(url) else { return }
        webView.callAsyncJavaScript(PageWatchChecker.captureScript,
                                    in: nil, in: .defaultClient) { [weak self] result in
            guard let self else { return }
            guard case .success(let raw) = result, let captured = raw as? [String: Any],
                  captured["ok"] as? Bool == true,
                  let selector = captured["selector"] as? String, !selector.isEmpty,
                  let value = captured["value"] as? String, !value.isEmpty else {
                self.presentWatchRefusal(in: window)
                return
            }
            body(url, (captured["title"] as? String) ?? "", selector, value, window)
        }
    }

    private func confirmWatch(url: URL, title: String, selector: String,
                              value: String, in window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = "Watch this value?"
        alert.informativeText = """
        Rocket reloads \(url.host ?? url.absoluteString) in the background and tells you \
        when this changes:

        \(value.prefix(140))
        """
        alert.addButton(withTitle: "Watch")
        alert.addButton(withTitle: "Cancel")
        let interval = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 25))
        interval.addItems(withTitles: PageWatch.intervals.map(\.title))
        interval.selectItem(at: 1)
        alert.accessoryView = interval
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
            PageWatchStore.shared.add(PageWatch(
                url: url.absoluteString,
                host: url.host ?? "",
                title: name.isEmpty ? (url.host ?? url.absoluteString) : name,
                selector: selector,
                value: value,
                interval: PageWatch.intervals[interval.indexOfSelectedItem].seconds,
                // Stamped as just-checked: the value on screen *is* this check.
                checkedAt: Date()))
        }
    }

    private func confirmComparison(url: URL, title: String, selector: String,
                                   value: String, in window: NSWindow) {
        let existing = Comparison.names(in: PageWatchStore.shared.watches)
        let alert = NSAlert()
        alert.messageText = "Add to a comparison"
        alert.informativeText = """
        Rocket rechecks this on \(url.host ?? url.absoluteString) and ranks it against the \
        rest of the comparison, cheapest first:

        \(value.prefix(140))
        """
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")

        // Editable: an existing comparison is picked from the list, a new one is typed.
        let name = NSComboBox(frame: NSRect(x: 0, y: 0, width: 260, height: 25))
        name.addItems(withObjectValues: existing)
        name.completes = true
        name.stringValue = existing.first ?? "Prices"
        let interval = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 25))
        interval.addItems(withTitles: PageWatch.intervals.map(\.title))
        interval.selectItem(at: 1)
        let fields = NSStackView(views: [label("Comparison"), name, label("Check"), interval])
        fields.orientation = .vertical
        fields.alignment = .leading
        fields.spacing = 4
        fields.setCustomSpacing(12, after: name)
        fields.frame = NSRect(x: 0, y: 0, width: 260, height: fields.fittingSize.height)
        alert.accessoryView = fields
        alert.window.initialFirstResponder = name

        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            let comparison = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !comparison.isEmpty else { return }
            let pageTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            PageWatchStore.shared.add(PageWatch(
                url: url.absoluteString,
                host: url.host ?? "",
                title: pageTitle.isEmpty ? (url.host ?? url.absoluteString) : pageTitle,
                selector: selector,
                value: value,
                interval: PageWatch.intervals[interval.indexOfSelectedItem].seconds,
                checkedAt: Date(),
                comparison: comparison))
            AppDelegate.shared.openComparisonPage(nil)
        }
    }

    private func label(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: 11)
        field.textColor = .secondaryLabelColor
        return field
    }

    private func presentWatchRefusal(in window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = "Nothing to watch here"
        alert.informativeText = """
        Select the value you want watched, such as a price or a stock count, and try \
        again. Rocket has to find that exact spot on the page days from now, and it \
        could not pin down this selection.
        """
        alert.beginSheetModal(for: window)
    }
}

// MARK: - New tab page messages

/// Single handler for every tab's new tab page. It routes on `message.webView` rather
/// than on a captured controller, because popups share their opener's content
/// controller — a per-tab handler ended up reloading the wrong tab, and vanished
/// entirely when the popup closed, leaving the opener's button spinning forever.
final class NewTabPageBridge: NSObject, WKScriptMessageHandler {

    static let shared = NewTabPageBridge()

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == "rocket",
              let body = message.body as? [String: Any],
              let action = body["action"] as? String,
              let sender = message.webView else { return }
        let controller = AppDelegate.shared.controller(for: sender)

        switch action {
        case "excludeSuggestion":
            guard let host = body["host"] as? String, !host.isEmpty else { return }
            controller?.confirmExcludeSuggestion(host: host)

        // The two comparison-page controls. Both are ignored unless the page asking is
        // the comparison page itself: any site can post to this handler, and neither of
        // these should be reachable from one.
        case "checkComparisons":
            guard Comparison.isComparisonURL(sender.url) else { return }
            PageWatchChecker.shared.check(ids: PageWatchStore.shared.watches
                .filter { $0.comparison != nil }.map(\.id))

        case "removeComparisonItem":
            guard Comparison.isComparisonURL(sender.url),
                  let id = (body["id"] as? String).flatMap(UUID.init(uuidString:)) else { return }
            PageWatchStore.shared.remove(id: id)

        case "retrain":
            SuggestionEngine.shared.retrain { _ in
                // Always redraw the page that asked, so its button cannot stay stuck.
                guard NewTabPage.isNewTabURL(sender.url) else { return }
                NewTabPage.open(in: sender)
            }

        default:
            break
        }
    }
}

// MARK: - Downloads

extension BrowserWindowController: WKDownloadDelegate {

    func download(_ download: WKDownload,
                  decideDestinationUsing response: URLResponse,
                  suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        let downloadsDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let base = (suggestedFilename as NSString).deletingPathExtension
        let ext = (suggestedFilename as NSString).pathExtension
        var destination = downloadsDir.appendingPathComponent(suggestedFilename)
        var counter = 2
        while FileManager.default.fileExists(atPath: destination.path) {
            let name = ext.isEmpty ? "\(base)-\(counter)" : "\(base)-\(counter).\(ext)"
            destination = downloadsDir.appendingPathComponent(name)
            counter += 1
        }
        completionHandler(destination)
    }

    func downloadDidFinish(_ download: WKDownload) {
        downloads.remove(download)
        NSApp.requestUserAttention(.informationalRequest)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        downloads.remove(download)
        NSLog("Download failed: \(error.localizedDescription)")
    }
}
