import SwiftUI
import WebKit

/// Takes the tab's web view from whichever container held it, so a reopened sheet can't double-bind it.
private struct BrowserWebView: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        webView.removeFromSuperview()
        webView.frame = container.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(webView)
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {}
}

/// In-app Google Images browser that imports the full-size image of the open preview.
struct BrowserView: View {
    let browser: BrowserModel
    /// Returns why the image could not be queued.
    let onPick: (Data) -> String?

    @Environment(\.dismiss) private var dismiss
    @State private var isImporting = false
    @State private var isHistoryOpen = false
    @State private var message: String?

    // ponytail: depends on Google's preview markup, picks the largest visible non-thumbnail image.
    private static let findImageJS = """
    if (document.contentType.startsWith('image/')) return location.href;
    const linked = new URL(location.href).searchParams.get('imgurl');
    if (linked) return linked;
    let best = null, bestArea = 0;
    for (const img of document.images) {
        const r = img.getBoundingClientRect();
        const visible = img.checkVisibility() && r.bottom > 0 && r.right > 0 && r.top < innerHeight && r.left < innerWidth;
        const src = img.currentSrc;
        if (!visible || !src.startsWith('https:') || new URL(src).hostname.endsWith('gstatic.com')) continue;
        if (Math.min(img.naturalWidth, img.naturalHeight) < 300) continue;
        const area = img.naturalWidth * img.naturalHeight;
        if (area > bestArea) { best = src; bestArea = area; }
    }
    return best;
    """

    private var tab: BrowserTab { browser.selected }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                tabBar
                BrowserWebView(webView: tab.webView)
                    .id(browser.selectedID)
                    .overlay(alignment: .bottom) {
                        if let message {
                            Text(message).padding().glassBackgroundEffect().padding()
                        }
                    }
            }
            .navigationTitle("Google画像検索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") { dismiss() }
                }
                ToolbarItemGroup(placement: .navigation) {
                    Button("戻る", systemImage: "chevron.backward") { tab.webView.goBack() }
                        .disabled(!tab.canGoBack)
                    Button("進む", systemImage: "chevron.forward") { tab.webView.goForward() }
                        .disabled(!tab.canGoForward)
                    Button("履歴", systemImage: "clock.arrow.circlepath") { isHistoryOpen = true }
                        .popover(isPresented: $isHistoryOpen) { historyList }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("この画像を取り込む") { Task { await importImage() } }
                        .disabled(isImporting)
                }
            }
        }
        .frame(minWidth: 900, minHeight: 700)
        .task { browser.selected.loadIfNeeded() }
        .task(id: message) {
            guard message != nil, (try? await Task.sleep(for: .seconds(4))) != nil else { return }
            message = nil
        }
    }

    private var tabBar: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(browser.tabs) { tab in
                    HStack(spacing: 2) {
                        Button(tab.title) { browser.select(tab) }
                            .lineLimit(1)
                            .frame(maxWidth: 180)
                        Button("タブを閉じる", systemImage: "xmark") { browser.close(tab) }
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .padding(.horizontal, 6)
                    .background(tab.id == browser.selectedID ? AnyShapeStyle(.selection) : AnyShapeStyle(.clear), in: Capsule())
                }
                Button("新しいタブ", systemImage: "plus") { browser.openTab() }
                    .labelStyle(.iconOnly)
            }
            .padding(8)
        }
        .scrollIndicators(.hidden)
    }

    private var historyList: some View {
        NavigationStack {
            List(browser.history) { entry in
                Button {
                    browser.selected.load(entry.url)
                    isHistoryOpen = false
                } label: {
                    VStack(alignment: .leading) {
                        Text(entry.title).lineLimit(1)
                        Text(entry.url.host() ?? "").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .overlay {
                if browser.history.isEmpty { ContentUnavailableView("履歴はありません", systemImage: "clock") }
            }
            .navigationTitle("履歴")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("消去", role: .destructive) { browser.clearHistory() }
                    .disabled(browser.history.isEmpty)
            }
        }
        .frame(width: 440, height: 520)
    }

    private func importImage() async {
        let tab = tab
        isImporting = true
        defer { isImporting = false }
        message = nil
        do {
            guard let src = try await tab.webView.callAsyncJavaScript(Self.findImageJS, contentWorld: .page) as? String,
                  let url = URL(string: src), url.scheme == "https" else {
                message = "原寸画像が見つかりません。画像をタップしてプレビューを開くか、別の画像を選んでください"
                return
            }
            let data = try await ImageLink.download(url, referer: tab.url)
            message = onPick(data) ?? "生成待ちに追加しました。続けて選べます"
        } catch {
            message = "取り込みに失敗: \(error.localizedDescription)"
        }
    }
}
