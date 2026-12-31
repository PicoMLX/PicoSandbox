import AppKit
import SandboxCore
import SwiftUI
import WebKit

/// Only opening this window creates a pairing request. A tool call cannot raise a
/// window on somebody else's Mac, and closing the window also retires the relay.
struct FilWindow: View {
    static let id = "fil"
    let pairing: FilPairing

    var body: some View {
        VStack {
            if let session = pairing.session {
                FilWorkspace(session: session, retry: pairing.begin)
                    .id(session.id)
            } else if let code = pairing.code {
                FilInstructions(code: code)
                    .id(code)
            } else if let message = pairing.message {
                ContentUnavailableView {
                    Label("Fil disconnected", systemImage: "link.badge.plus")
                } description: {
                    Text(message)
                } actions: {
                    Button("Pair Again", action: pairing.begin)
                }
            } else {
                ProgressView("Opening Fil…")
            }
        }
        .frame(minWidth: 740, maxWidth: .infinity, minHeight: 520, maxHeight: .infinity)
        .onAppear { pairing.begin() }
        .onDisappear { pairing.close() }
    }
}

private struct FilInstructions: View {
    let code: String
    @State private var copied = false

    var body: some View {
        let prompt = "Use the Pico Sandbox fil_open tool with code \(code) to show my Fil workspace on this Mac."
        VStack(alignment: .leading, spacing: 18) {
            Label("Open Fil on this Mac", systemImage: "rectangle.on.rectangle.angled")
                .font(.title.bold())
            Text("Paste this request into your own Pico chat with Pico Sandbox connected. Approve the tool call within two minutes.")
            Text(prompt)
                .font(.body.monospaced())
                .textSelection(.enabled)
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: .rect(cornerRadius: 8))
            Button(copied ? "Copied" : "Copy Request", systemImage: copied ? "checkmark" : "doc.on.doc") {
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(prompt, forType: .string)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            Label("Anyone using this Mac can see and edit all your Fil canvases while the window is open. Close it when you’re done.", systemImage: "eye")
                .foregroundStyle(.secondary)
            Label("Keep provider keys out of this workspace. Sandbox commands and file tools can read Fil’s saved data.", systemImage: "key")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: 440)
        .padding()
    }
}

private struct FilWorkspace: View {
    let session: FilSession
    let retry: () -> Void
    @State private var page: FilPage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if failed {
                ContentUnavailableView {
                    Label("Fil couldn’t open", systemImage: "exclamationmark.triangle")
                } actions: {
                    Button("Pair Again", action: retry)
                }
            } else if let page {
                FilBrowser(page: page) { failed = true }
            } else {
                ProgressView("Opening Fil…")
            }
        }
        .task {
            do {
                let prepared = try await FilPage(session: session)
                if !Task.isCancelled { page = prepared }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

/// Each pairing gets a separate cookie jar. Cookies span ports, so block all
/// network requests except the one loopback origin, including subresources.
@MainActor
private struct FilPage {
    let origin: URL
    let configuration: WKWebViewConfiguration

    init(session: FilSession) async throws {
        guard let origin = URL(string: "http://127.0.0.1:\(session.port)/"),
              let cookie = HTTPCookie.cookies(withResponseHeaderFields: [
                  "Set-Cookie": "PicoFil=\(session.token); Path=/; HttpOnly; SameSite=Strict",
              ], for: origin).first,
              cookie.isHTTPOnly, cookie.sameSitePolicy?.rawValue == "strict" else {
            throw URLError(.userAuthenticationRequired)
        }
        self.origin = origin
        let rules = #"""
            [
                {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
                {"trigger":{"url-filter":"^http://127[.]0[.]0[.]1:\#(session.port)/"},"action":{"type":"ignore-previous-rules"}},
                {"trigger":{"url-filter":"^ws://127[.]0[.]0[.]1:\#(session.port)/"},"action":{"type":"ignore-previous-rules"}},
                {"trigger":{"url-filter":"^blob:"},"action":{"type":"ignore-previous-rules"}},
                {"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}},
                {"trigger":{"url-filter":"^about:"},"action":{"type":"ignore-previous-rules"}}
            ]
            """#
        guard let store = WKContentRuleListStore.default(),
              let filter = try await store.compileContentRuleList(forIdentifier: "Fil", encodedContentRuleList: rules)
        else { throw URLError(.cannotLoadFromNetwork) }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(filter)
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.allowsAirPlayForMediaPlayback = false
        await config.websiteDataStore.httpCookieStore.setCookie(cookie)
        configuration = config
    }
}

private struct FilBrowser: NSViewRepresentable {
    let page: FilPage
    let onFailure: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(origin: page.origin, onFailure: onFailure) }

    func makeNSView(context: Context) -> WKWebView {
        let webView = WKWebView(frame: .zero, configuration: page.configuration)
        webView.allowsLinkPreview = false
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.load(URLRequest(url: page.origin))
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let origin: URL
        let onFailure: () -> Void

        init(origin: URL, onFailure: @escaping () -> Void) {
            self.origin = origin
            self.onFailure = onFailure
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let target = action.targetFrame, let url = action.request.url, !action.shouldPerformDownload else { return .cancel }
            // Fil renders local previews in sandboxed frames.
            if !target.isMainFrame && ["about:blank", "about:srcdoc"].contains(url.absoluteString) { return .allow }
            guard url.scheme == origin.scheme, url.host() == origin.host(), url.port == origin.port,
                  url.user == nil, url.password == nil else { return .cancel }
            return .allow
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            if response.isForMainFrame, let http = response.response as? HTTPURLResponse, http.statusCode >= 400 {
                onFailure()
                return .cancel
            }
            return response.canShowMIMEType ? .allow : .cancel
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as? URLError)?.code != .cancelled { onFailure() }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if (error as? URLError)?.code != .cancelled { onFailure() }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { onFailure() }

        func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                     initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision { .deny }

        @available(macOS 27.0, *)
        func webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
                     initiatedBy frame: WKFrameInfo) async -> WKPermissionDecision { .deny }
    }
}
