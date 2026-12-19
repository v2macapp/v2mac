import Network
import SwiftUI
import WebKit

/// Spec 9.11: the network's own sign-in page, the one thing that goes around the connection.
struct SignInWindow: View {
    static let windowID = "signin"
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var loadFailed = false
    /// Changes with every Try Again, which starts over with a new web view.
    @State private var attempt = 0

    var body: some View {
        let service = model.signIn
        VStack(spacing: 0) {
            if service.page != nil, loadFailed {
                ContentUnavailableView {
                    Label("The sign-in page could not be opened.", systemImage: "wifi.exclamationmark")
                } actions: {
                    Button("Try Again") {
                        attempt += 1
                        loadFailed = false
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let page = service.page {
                SignInPage(page: page, address: $address, failed: $loadFailed) { await service.prepare($0) }
                    .id(attempt)
            } else if service.failed {
                ContentUnavailableView("The sign-in page could not be opened.", systemImage: "wifi.exclamationmark")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            VStack(alignment: .leading, spacing: 2) {
                // The page is the network's: its address is always in sight.
                if !address.isEmpty { Text(verbatim: address).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle) }
                Text("Only this window goes around the connection. It closes when you are online.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
        .frame(minWidth: 420, minHeight: 480)
        .onAppear {
            service.open()
            // Opened with nothing to sign in to, such as a window macOS restored.
            if service.state != .open { dismiss() }
        }
        .onDisappear { service.close() }
        .onChange(of: service.state) { _, state in if state != .open { dismiss() } }
    }
}

private struct SignInPage: NSViewRepresentable {
    let page: SignInService.Page
    @Binding var address: String
    @Binding var failed: Bool
    let prepare: (String) async -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // Nothing from the page is kept, and nothing of the user's is shown to it.
        configuration.websiteDataStore = .nonPersistent()
        if let port = NWEndpoint.Port(rawValue: UInt16(clamping: page.port)) {
            let proxy = ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: port))
            proxy.applyCredential(username: page.username, password: page.password)
            configuration.websiteDataStore.proxyConfigurations = [proxy]
        }
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.load(URLRequest(url: page.url))
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private let parent: SignInPage
        init(_ parent: SignInPage) { self.parent = parent }

        /// Web pages only: a network's page must not open other apps on this Mac.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url, ["http", "https", "about", "blob", "data"].contains(url.scheme?.lowercased()) else { return .cancel }
            if let host = url.host() { await parent.prepare(host) }
            return .allow
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            parent.address = webView.url?.absoluteString ?? ""
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            // Not when another page took its place, or it turned into a download or was refused above.
            let error = error as NSError
            if error.domain == NSURLErrorDomain, error.code != NSURLErrorCancelled { parent.failed = true }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { parent.failed = true }

        /// A link to a new window opens in this one.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            webView.load(action.request)
            return nil
        }
    }
}

/// Shown where the connection's state is, while the network waits for a sign-in.
/// Takes the model explicitly, as `RoutingModeMenu` does: glass content gets no environment objects.
struct SignInNotice: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if model.signIn.state == .needed {
            HStack(spacing: 8) {
                Label("This network needs you to sign in", systemImage: "wifi.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                Button("Sign In…") { model.openSignIn(openWindow) }
                    .controlSize(.small)
            }
        }
    }
}
