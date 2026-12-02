# Empty WebView allow lists and platform enforcement
- Date: 2026-12-01
- Status: accepted

## Context

The native WebView implementations accept `allow` as one comma-separated
string. iOS ignores a value that is not a string (`ios/mob_nif.m`) and treats a
missing or empty string as allow-all (`ios/MobRootView.swift`). A list from a
`~MOB` tag or raw node therefore reached native as the wrong JSON type and
silently removed the requested restriction.

Joining a non-empty list fixes that mismatch, but joining an empty list produces
`""`, whose native meaning is allow-all. That is the opposite of the empty set
the developer supplied.

## Decision

`Mob.Renderer` normalizes `allow` for every `:web_view` node after platform props
are merged and before JSON encoding. Valid strings pass through. Lists of
strings are joined with commas. Empty, comma-containing, and non-string list
entries raise `ArgumentError`; so does any non-empty string with an empty
comma-separated segment. Otherwise a segment could remove or broaden a
restriction when native splits the string. Omitted, `nil`, and `""` keep their
existing allow-all meaning.

An empty list is encoded as a single NUL prefix. JSON escapes it as the six
ASCII bytes `\u0000`, so no raw NUL crosses the NIF boundary. After JSON
decoding, a platform URL cannot begin with that prefix.

On iOS, the `WKNavigationDelegate` checks the prefix for later navigation,
including subframe navigation. The initial request is checked before `WKWebView.load`. The
representable is keyed by the requested URL and effective policy, so changing
either tears down the old view and creates a replacement with its policy
installed before loading. Dismantling stops in-flight navigation, removes the
script message handler and injected scripts, clears the navigation delegate,
and detaches the view.

Android enforcement also lives in the generated app bridge. Apps need the
regenerated `MobBridge.kt` and the new `MobWebViewLifecycle.kt` from mob_new
0.6.25 to check the initial `url` and to use updated `allow` values after a
re-render. In apps generated
before that fix, `MobWebView` calls `loadUrl(url)` without consulting `allow`,
and its `WebViewClient` captures the allow list at mount. Such apps therefore
load the initial page even for `allow: []`; the captured empty list blocks later
page-initiated navigation and redirects, but changing `allow` after mount has
no effect.

Correction after release review: `LocalSlotEpoch` alone does not replace an
Android WebView on a default `transition: :none` tab switch, because that epoch
advances only for animated navigation. The generated bridge instead keys the
WebView by the requested URL and effective allow policy. A URL or policy change
therefore releases the prior native view independently of animation; an
identical permitted rerender retains it. iOS uses the same request identity.

## Consequences

Every node-building path now has the same normalization and validation.
Invalid values fail while rendering instead of failing open on the device. The
NUL value remains a wire detail, while public documentation states the distinct
iOS, regenerated-Android, and older-generated-Android enforcement behavior.
The allow list filters navigation; it is not a network sandbox and does not
filter subresources fetched by an allowed document. On iOS the navigation
delegate sees main-frame and subframe navigations, including form POSTs. On
Android, `shouldOverrideUrlLoading` is not called for POST requests, and
Android WebView routes only top-level HTTP(S) navigations to it, so form POSTs
and HTTP(S) iframe navigations from an allowed page are not blocked there.
Enforcing those would need request interception, which cannot reliably see or
replay request bodies; we document the gap instead.
