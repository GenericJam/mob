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

On iOS, the `WKNavigationDelegate` checks the prefix for the initial load and
all later navigation. The coordinator also receives the latest node on every
render, so changing `allow` takes effect.

Android enforcement also lives in the generated app bridge. Apps need the
regenerated `MobBridge.kt` from the next mob_new release to check the initial
`url` and to use updated `allow` values after a re-render. In apps generated
before that fix, `MobWebView` calls `loadUrl(url)` without consulting `allow`,
and its `WebViewClient` captures the allow list at mount. Such apps therefore
load the initial page even for `allow: []`; the captured empty list blocks later
page-initiated navigation and redirects, but changing `allow` after mount has
no effect.

## Consequences

Every node-building path now has the same normalization and validation.
Invalid values fail while rendering instead of failing open on the device. The
NUL value remains a wire detail, while public documentation states the distinct
iOS, regenerated-Android, and older-generated-Android enforcement behavior.
