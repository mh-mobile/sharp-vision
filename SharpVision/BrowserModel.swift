import Foundation
import Observation
import WebKit

/// Uses WKWebView rather than SwiftUI's WebPage: WebKit traps if a WebPage gets a new WebView while the old one
/// is still alive, which happens when the browser sheet is reopened during its dismissal.
@MainActor @Observable
final class BrowserTab: NSObject, Identifiable, WKUIDelegate {
    let id = UUID()
    @ObservationIgnored let webView: WKWebView
    private(set) var pageTitle = ""
    private(set) var url: URL?
    private(set) var isLoading = false
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    /// Restored tabs load on first display so relaunching doesn't fetch every page.
    private(set) var pendingURL: URL?
    private let savedTitle: String
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private let onChange: (BrowserTab) -> Void
    @ObservationIgnored private let onOpen: (URL) -> Void

    fileprivate init(url: URL, title: String, userAgent: String,
                     onChange: @escaping (BrowserTab) -> Void, onOpen: @escaping (URL) -> Void) {
        webView = WKWebView(frame: .zero)
        pendingURL = url
        savedTitle = title
        self.onChange = onChange
        self.onOpen = onOpen
        super.init()
        webView.customUserAgent = userAgent
        webView.uiDelegate = self
        let sync: @Sendable (WKWebView) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.sync() }
        }
        observations = [
            webView.observe(\.title) { view, _ in sync(view) },
            webView.observe(\.url) { view, _ in sync(view) },
            webView.observe(\.isLoading) { view, _ in sync(view) },
            webView.observe(\.canGoBack) { view, _ in sync(view) },
            webView.observe(\.canGoForward) { view, _ in sync(view) },
        ]
    }

    var title: String {
        if !pageTitle.isEmpty { return pageTitle }
        return savedTitle.isEmpty ? "新しいタブ" : savedTitle
    }

    var currentURL: URL? { url ?? pendingURL }

    func loadIfNeeded() {
        if let pendingURL { load(pendingURL) }
    }

    func load(_ url: URL) {
        pendingURL = nil
        webView.load(URLRequest(url: url))
    }

    /// Opens links that target a new window in a new tab.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.navigationType == .linkActivated, let url = action.request.url,
           ["http", "https"].contains(url.scheme) {
            onOpen(url)
        }
        return nil
    }

    private func sync() {
        pageTitle = webView.title ?? ""
        url = webView.url
        isLoading = webView.isLoading
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        onChange(self)
    }
}

/// Tabs and history outlive the browser sheet and are saved across launches.
@MainActor @Observable
final class BrowserModel {
    struct HistoryEntry: Codable, Identifiable {
        var url: URL
        var title: String
        var id: String { BrowserModel.historyKey(url) }
    }

    private struct SavedTab: Codable {
        var url: URL
        var title: String
    }

    private struct Saved: Codable {
        var tabs: [SavedTab]
        var selected: Int
        var history: [HistoryEntry]
    }

    static let home = URL(string: "https://www.google.com/imghp?hl=ja")!
    private static let storageKey = "browserState"
    private static let maxHistory = 200
    // Without a Safari UA, Google serves its basic page, where thumbnails link away instead of opening a preview.
    private static let safariUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"

    private(set) var tabs: [BrowserTab] = []
    private(set) var selectedID = UUID()
    private(set) var history: [HistoryEntry] = []

    var selected: BrowserTab { tabs.first { $0.id == selectedID } ?? tabs[0] }

    init() {
        let saved = UserDefaults.standard.data(forKey: Self.storageKey)
            .flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        history = saved?.history ?? []
        tabs = (saved?.tabs ?? []).map { makeTab(url: $0.url, title: $0.title) }
        if tabs.isEmpty { tabs = [makeTab()] }
        let index = saved?.selected ?? 0
        selectedID = tabs[tabs.indices.contains(index) ? index : 0].id
    }

    func select(_ tab: BrowserTab) {
        selectedID = tab.id
        tab.loadIfNeeded()
        save()
    }

    func openTab(_ url: URL = BrowserModel.home) {
        let tab = makeTab(url: url)
        tabs.append(tab)
        select(tab)
    }

    func close(_ tab: BrowserTab) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        let wasSelected = tab.id == selectedID
        tab.webView.stopLoading()
        tabs.remove(at: index)
        if tabs.isEmpty { tabs = [makeTab()] }
        select(wasSelected ? tabs[min(index, tabs.count - 1)] : selected)
    }

    func clearHistory() {
        history = []
        save()
    }

    /// One entry per search or page: Google adds tracking parameters and preview fragments to the same search.
    nonisolated static func historyKey(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        parts.fragment = nil
        if parts.path == "/search", let query = parts.queryItems?.first(where: { $0.name == "q" }) {
            parts.queryItems = [query]
        }
        return parts.string ?? url.absoluteString
    }

    private func makeTab(url: URL = BrowserModel.home, title: String = "") -> BrowserTab {
        BrowserTab(url: url, title: title, userAgent: Self.safariUA,
                   onChange: { [weak self] in self?.pageChanged($0) },
                   onOpen: { [weak self] in self?.openTab($0) })
    }

    private func pageChanged(_ tab: BrowserTab) {
        if !tab.isLoading, let url = tab.url, ["http", "https"].contains(url.scheme), url.path != Self.home.path {
            var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
            parts?.fragment = nil
            let entry = HistoryEntry(url: parts?.url ?? url, title: tab.pageTitle.isEmpty ? url.host() ?? url.absoluteString : tab.pageTitle)
            history.removeAll { $0.id == entry.id }
            history.insert(entry, at: 0)
            history.removeLast(max(0, history.count - Self.maxHistory))
        }
        save()
    }

    private func save() {
        let saved = Saved(tabs: tabs.compactMap { tab in tab.currentURL.map { SavedTab(url: $0, title: tab.title) } },
                          selected: tabs.firstIndex { $0.id == selectedID } ?? 0,
                          history: history)
        UserDefaults.standard.set(try? JSONEncoder().encode(saved), forKey: Self.storageKey)
    }
}
