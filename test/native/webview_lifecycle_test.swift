import Foundation

var failures = 0

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        print("FAIL: \(message)")
        failures += 1
    }
}

func expectAction(_ actual: MobWebViewAction, _ expected: MobWebViewAction, _ message: String) {
    expect(actual == expected, "\(message): got \(actual), expected \(expected)")
}

@main
enum WebViewLifecycleTest {
    static func main() {
        let url = "https://allowed.example/start"
        let unrestricted = MobWebViewRequest(url: url, allow: nil)
        let unrestrictedEmpty = MobWebViewRequest(url: url, allow: "")
        expect(unrestricted == unrestrictedEmpty, "nil and empty allow share unrestricted identity")
        expectAction(unrestricted.initialAction, .load(URL(string: url)!), "unrestricted initial URL loads")

        let idle = MobWebViewRequest(url: "", allow: "\0")
        expectAction(idle.initialAction, .idle, "empty URL stays idle")

        let blocked = MobWebViewRequest(url: url, allow: "\0")
        expectAction(blocked.initialAction, .block(url), "escaped-NUL policy blocks the initial URL")

        let allowed = MobWebViewRequest(url: url, allow: "https://allowed.example")
        let narrowed = MobWebViewRequest(url: url, allow: "https://other.example")
        expect(allowed != narrowed, "same URL with a narrowed policy gets a new identity")
        expectAction(narrowed.initialAction, .block(url), "same URL is blocked after policy narrowing")

        let changedURL = MobWebViewRequest(
            url: "https://blocked.example/next",
            allow: "https://allowed.example"
        )
        expect(allowed != changedURL, "a changed URL gets a new identity")
        expectAction(
            changedURL.initialAction,
            .block("https://blocked.example/next"),
            "a changed disallowed URL is not loaded"
        )

        let redirected = "https://allowed.example/redirected"
        let redirectNarrowed = MobWebViewRequest(url: url, allow: url)
        expect(allowed.allows(redirected), "broad policy permits the active redirected URL")
        expect(allowed != redirectNarrowed, "tightening policy gets a new identity")
        expect(!redirectNarrowed.allows(redirected),
               "tightened policy rejects the active redirected URL")
        expectAction(redirectNarrowed.initialAction, .load(URL(string: url)!),
                     "tightened policy still loads the permitted requested URL")

        let loosened = MobWebViewRequest(url: url, allow: nil)
        expect(narrowed != loosened, "loosening policy gets a new identity")
        expectAction(loosened.initialAction, .load(URL(string: url)!), "loosening permits a fresh load")
        expect(allowed == MobWebViewRequest(url: url, allow: "https://allowed.example"),
               "an ordinary rerender retains identity")

        expect(MobWebViewScriptMessage(name: "mob", body: "{\"a\":1}", isMainFrame: true)
                   == .deliver("{\"a\":1}"),
               "the main frame's message is delivered")
        expect(MobWebViewScriptMessage(name: "mob", body: "{\"a\":1}", isMainFrame: false)
                   == .dropFromIframe,
               "an iframe's message is dropped")
        expect(MobWebViewScriptMessage(name: "mob", body: 1, isMainFrame: false) == .dropFromIframe,
               "an iframe's message is dropped whatever its body")
        expect(MobWebViewScriptMessage(name: "mob", body: 1, isMainFrame: true) == .ignore,
               "a non-string body is ignored")
        expect(MobWebViewScriptMessage(name: "other", body: "{}", isMainFrame: true) == .ignore,
               "another handler's message is ignored")

        let lifecycle = MobWebViewLifecycle(request: blocked)
        var effects: [MobWebViewAction] = []
        lifecycle.apply { effects.append($0) }
        lifecycle.apply { effects.append($0) }
        expect(effects == [.block(url)], "repeated blocked renders emit one callback")

        var releases = 0
        lifecycle.release { releases += 1 }
        lifecycle.release { releases += 1 }
        expect(releases == 1, "native teardown runs once")
        lifecycle.apply { effects.append($0) }
        expect(effects == [.block(url)], "a released lifecycle cannot load again")

        if failures > 0 {
            print("webview_lifecycle_test: \(failures) failure(s)")
            exit(1)
        }
        print("webview_lifecycle_test: ok")
    }
}
