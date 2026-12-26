import Foundation

enum MobWebViewAction: Equatable {
    case idle
    case load(URL)
    case block(String)
}

struct MobWebViewRequest: Hashable {
    let requestedURL: String
    let allowedPrefixes: [String]?

    init(url: String?, allow: String?) {
        requestedURL = url ?? ""
        allowedPrefixes = allow.flatMap { value in
            value.isEmpty
                ? nil
                : value.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        }
    }

    var isIdle: Bool { requestedURL.isEmpty }

    func allows(_ url: String) -> Bool {
        guard let allowedPrefixes else { return true }
        return allowedPrefixes.contains { url.hasPrefix($0) }
    }

    var initialAction: MobWebViewAction {
        guard !isIdle, let url = URL(string: requestedURL) else { return .idle }
        return allows(requestedURL) ? .load(url) : .block(requestedURL)
    }
}

// What the WebView does with a script message posted to its "mob" handler.
// WebKit exposes window.webkit.messageHandlers.mob in every frame; only the
// main frame's page may message the screen (MOB-634), as on Android.
enum MobWebViewScriptMessage: Equatable {
    case deliver(String)
    case dropFromIframe
    case ignore

    init(name: String, body: Any, isMainFrame: Bool) {
        guard name == "mob" else { self = .ignore; return }
        guard isMainFrame else { self = .dropFromIframe; return }
        guard let json = body as? String else { self = .ignore; return }
        self = .deliver(json)
    }
}

final class MobWebViewLifecycle {
    let request: MobWebViewRequest
    private(set) var didApply = false
    private(set) var didRelease = false

    init(request: MobWebViewRequest) {
        self.request = request
    }

    func apply(_ effect: (MobWebViewAction) -> Void) {
        guard !didApply, !didRelease else { return }
        didApply = true
        effect(request.initialAction)
    }

    func release(_ cleanup: () -> Void) {
        guard !didRelease else { return }
        didRelease = true
        cleanup()
    }
}
