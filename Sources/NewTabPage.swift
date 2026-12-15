import Foundation
import WebKit

/// The local start page shown in new tabs and windows, with a user-chosen wallpaper.
/// Lives in ~/Library/Application Support/Rocket/ as a generated HTML file; the
/// wallpaper is a copied image file whose name changes on every change (cache busting).
enum NewTabPage {

    static let directory: URL = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let directory = support.appendingPathComponent("Rocket", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }()

    static var pageFileURL: URL {
        directory.appendingPathComponent("newtab.html")
    }

    static var wallpaperURL: URL? {
        let contents = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return contents.first { $0.lastPathComponent.hasPrefix("wallpaper-") }
    }

    static func isNewTabURL(_ url: URL?) -> Bool {
        guard let url, url.isFileURL else { return false }
        return url.standardizedFileURL.path == pageFileURL.standardizedFileURL.path
    }

    /// True for anything Rocket shows in place of a real site: the on-disk start
    /// page, and the incognito start page, which is loaded as a string and so sits
    /// at about:blank. There is no real URL behind these, which is why the address
    /// bar must stay empty even while it is focused for editing.
    static func isInternalURL(_ url: URL?) -> Bool {
        guard let url else { return true }
        let raw = url.absoluteString
        if raw.isEmpty || raw == "about:blank" { return true }
        return isNewTabURL(url)
    }

    static func setWallpaper(from source: URL) throws {
        removeWallpaperFiles()
        let ext = source.pathExtension.isEmpty ? "img" : source.pathExtension
        let name = "wallpaper-\(Int(Date().timeIntervalSince1970)).\(ext)"
        try FileManager.default.copyItem(at: source, to: directory.appendingPathComponent(name))
    }

    static func clearWallpaper() {
        removeWallpaperFiles()
    }

    private static func removeWallpaperFiles() {
        let contents = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in contents where file.lastPathComponent.hasPrefix("wallpaper-") {
            try? FileManager.default.removeItem(at: file)
        }
    }

    static func open(in webView: WKWebView) {
        try? generateHTML().data(using: .utf8)?.write(to: pageFileURL, options: .atomic)
        webView.loadFileURL(pageFileURL, allowingReadAccessTo: directory)
    }

    /// Incognito start page: loaded as a string (URL stays about:blank, so the
    /// URL-field/bookmark/history gates behave), never written to disk, and free
    /// of the suggestion chips learned from normal-browsing history.
    static func openIncognito(in webView: WKWebView) {
        webView.loadHTMLString(incognitoHTML, baseURL: nil)
    }

    static let incognitoHTML = """
    <!doctype html>
    <html>
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1, user-scalable=no">
    <meta name="theme-color" content="#141415">
    <title>Incognito</title>
    <style>
        html, body { height: 100%; margin: 0; overflow: hidden; overscroll-behavior: none; }
        body {
            background: #141415; color: #ededed;
            display: flex; align-items: center; justify-content: center;
            font-family: -apple-system, sans-serif;
            -webkit-user-select: none; cursor: default;
        }
        main { width: 100%; max-width: 440px; padding: 0 24px; }
        h1 { font-size: 28px; font-weight: 500; letter-spacing: -0.01em; margin: 0 0 8px; }
        p { color: #a1a1a6; font-size: 15px; line-height: 1.5; margin: 0 0 24px; }
        ul { list-style: none; padding: 0; margin: 0; border-top: 1px solid rgba(237,237,237,.08); }
        li {
            display: flex; align-items: center; gap: 12px; min-height: 36px; padding: 4px 0;
            box-sizing: border-box; font-size: 13px; line-height: 1.4;
            border-bottom: 1px solid rgba(237,237,237,.08);
        }
        li::before {
            content: ""; flex: none; width: 16px; height: 16px;
            background: url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 16 16' fill='none' stroke='%2385858b' stroke-width='1.5' stroke-linecap='round' stroke-linejoin='round'%3E%3Cpath d='M3.5 8.5l3 3 6-7'/%3E%3C/svg%3E") center / 16px no-repeat;
        }
    </style>
    </head>
    <body>
    <main>
        <h1>Incognito</h1>
        <p>Pages you view here leave no trace in Rocket. Cookies and site data live
           in a private store that is permanently deleted the moment you leave
           incognito, and nothing here can touch your normal browsing.</p>
        <ul>
            <li>Ads and trackers blocked, always</li>
            <li>Fingerprinting defenses on: screen, hardware and storage hidden</li>
            <li>Global Privacy Control tells sites not to sell your data</li>
            <li>Searches go to DuckDuckGo</li>
            <li>No history, no suggestions, nothing saved</li>
        </ul>
    </main>
    </body>
    </html>
    """

    private static func generateHTML() -> String {
        let background: String
        if let wallpaper = wallpaperURL {
            // A neutral scrim under the clock keeps it legible on any image without a text glow.
            background = "background: radial-gradient(ellipse at center, rgba(0,0,0,.36), rgba(0,0,0,.16) 72%) fixed, "
                + "#141415 url('\(wallpaper.lastPathComponent)') center / cover no-repeat fixed;"
        } else {
            background = "background: #141415;"
        }
        let suggestions = SuggestionEngine.shared.suggestions()
        var suggestionsHTML = ""
        if !suggestions.isEmpty {
            let chips = suggestions.map { suggestion in
                "<a class=\"chip\" href=\"\(htmlEscaped(suggestion.url))\" "
                    + "data-host=\"\(htmlEscaped(suggestion.host))\" "
                    + "title=\"Right-click to stop suggesting this site\">"
                    + "\(htmlEscaped(suggestion.host))</a>"
            }.joined()
            suggestionsHTML = "<div class=\"chips\">\(chips)</div>"
        }
        // The retrain control sits under the chips and talks back to Swift through the
        // "rocket" script message handler that BrowserWindowController installs.
        var retrainHTML = ""
        if SuggestionEngine.shared.isEnabled {
            let caption = suggestions.isEmpty ? "Train suggestions" : "Retrain suggestions"
            retrainHTML = """
            <div class="retrain-row">
              <button class="retrain" id="retrain" onclick="retrain()">\(caption)</button>
            </div>
            """
        }
        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, user-scalable=no">
        <meta name="theme-color" content="#141415">
        <title>New Tab</title>
        <style>
            html, body { height: 100%; margin: 0; overflow: hidden; overscroll-behavior: none; }
            body {
                \(background)
                display: flex; align-items: center; justify-content: center;
                font-family: -apple-system, sans-serif;
                -webkit-user-select: none; cursor: default;
            }
            .clock { text-align: center; color: #ededed; padding: 0 24px; }
            .time, .date { animation: rise 400ms cubic-bezier(0.22, 1, 0.36, 1) both; }
            .time { font-family: ui-monospace, "SF Mono", Menlo, monospace; font-variant-numeric: tabular-nums;
                    font-size: 96px; font-weight: 300; letter-spacing: -0.03em; line-height: 1; }
            .period { font-family: -apple-system, sans-serif; font-size: 20px; font-weight: 400; letter-spacing: 0;
                      color: rgba(237,237,237,.56); margin-left: 8px; }
            .date { font-size: 20px; font-weight: 400; color: rgba(237,237,237,.72); margin-top: 12px; }
            @keyframes rise { from { opacity: 0; transform: translateY(8px); } }
            @media (prefers-reduced-motion: reduce) { .time, .date { animation: none; } }
            .chips { margin-top: 32px; display: flex; gap: 8px; justify-content: center; flex-wrap: wrap; }
            .chip { display: inline-flex; align-items: center; height: 32px; padding: 0 12px; box-sizing: border-box;
                    border-radius: 8px; border: 1px solid rgba(237,237,237,.08); background: rgba(35,35,37,.86);
                    color: #ededed; text-decoration: none; font-size: 13px; font-weight: 500; cursor: pointer;
                    transition: background-color 150ms cubic-bezier(0.22, 1, 0.36, 1); }
            .chip:hover { background: rgba(48,48,51,.94); }
            .retrain-row { margin-top: 16px; }
            .retrain { padding: 4px 8px; border: 0; border-radius: 6px; background: none;
                       color: rgba(237,237,237,.56); font-size: 12px; font-family: inherit; cursor: pointer;
                       transition: color 150ms cubic-bezier(0.22, 1, 0.36, 1); }
            .retrain:hover:not(:disabled) { color: #ededed; }
            .retrain:disabled { cursor: default; }
            /* Phones: the Mac-sized clock is wider than the screen. */
            @media (max-width: 500px) {
                .time { font-size: 64px; }
                .period { font-size: 15px; }
                .date { font-size: 15px; margin-top: 8px; }
            }
        </style>
        </head>
        <body>
        <div class="clock"><div class="time" id="time"></div><div class="date" id="date"></div>\(suggestionsHTML)\(retrainHTML)</div>
        <script>
            function tick() {
                const now = new Date();
                const parts = new Intl.DateTimeFormat([], { hour: 'numeric', minute: '2-digit' }).formatToParts(now);
                const digits = parts.filter(p => p.type !== 'dayPeriod').map(p => p.value).join('').trim();
                const period = parts.find(p => p.type === 'dayPeriod');
                const time = document.getElementById('time');
                time.textContent = digits;
                if (period) {
                    const suffix = document.createElement('span');
                    suffix.className = 'period';
                    suffix.textContent = period.value;
                    time.appendChild(suffix);
                }
                document.getElementById('date').textContent =
                    now.toLocaleDateString([], { weekday: 'long', month: 'long', day: 'numeric' });
            }
            tick();
            setInterval(tick, 10000);
            // Right-clicking a chip asks Swift to drop that site from the model.
            document.addEventListener('contextmenu', function (event) {
                const chip = event.target.closest('.chip');
                if (!chip) { return; }
                event.preventDefault();
                window.webkit.messageHandlers.rocket.postMessage({
                    action: 'excludeSuggestion', host: chip.dataset.host
                });
            });
            function retrain() {
                const button = document.getElementById('retrain');
                button.disabled = true;
                button.textContent = 'Retraining…';
                // Swift reloads this page when training finishes, so there is no
                // success state to render here.
                try {
                    window.webkit.messageHandlers.rocket.postMessage({ action: 'retrain' });
                } catch (e) {
                    restoreRetrainButton();
                    return;
                }
                // Swift reloads this page when training finishes. If that somehow does
                // not happen, put the control back rather than leaving it spinning.
                setTimeout(restoreRetrainButton, 8000);
            }
            function restoreRetrainButton() {
                const button = document.getElementById('retrain');
                if (button && button.disabled) {
                    button.disabled = false;
                    button.textContent = 'Retrain suggestions';
                }
            }
        </script>
        </body>
        </html>
        """
    }
}
