import SwiftUI
import WebKit

/// For link-enabled clips, present Suno's own playback controls. The page
/// receives no MCP credentials, and opening it never requests a download.
struct SunoEmbeddedPlayer: NSViewRepresentable {
    let url: URL
    @Binding var failed: Bool

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let player = WKWebView(frame: .zero, configuration: configuration)
        player.navigationDelegate = context.coordinator
        player.underPageBackgroundColor = .black
        player.load(URLRequest(url: url, timeoutInterval: 35))
        return player
    }

    func updateNSView(_ view: WKWebView, context: Context) {}

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.navigationDelegate = nil
        view.pauseAllMediaPlayback(completionHandler: nil)
        view.stopLoading()
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        let parent: SunoEmbeddedPlayer
        init(parent: SunoEmbeddedPlayer) { self.parent = parent }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.request.url == parent.url && action.targetFrame?.isMainFrame == true ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            if let http = response.response as? HTTPURLResponse, http.statusCode >= 400 {
                parent.failed = true
                decisionHandler(.cancel)
            } else { decisionHandler(.allow) }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            parent.failed = true
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.failed = true
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { parent.failed = true }
    }
}
