# WebRTC calls: one Elixir API, swappable engines, native media plane
- Date: 2026-11-27
- Status: accepted
- Tracking: `mob_webrtc` beads epic `webrtc-a9t` (`~/code/mob_webrtc`)

## Context

Apps want peer-to-peer audio and video calls, and `mob_screencast` wants to
publish its H264 from the phone straight to a browser (its PLAN option B).
WebRTC is the protocol: ICE/STUN/TURN for NAT traversal, DTLS-SRTP for media,
RTP/RTCP, SCTP data channels, SDP negotiation. Only the JavaScript API is a
browser thing; native call apps run the same protocol without a browser.
Speaking it means a browser or LiveView client can join a call too.

What differs between implementations is how much of the *media engine* they
carry, and where their state lives:

| | Protocol stack | Media engine (capture, codecs, AEC/NS/AGC, adaptive jitter buffer / NetEq, playout) | Bandwidth estimation | TURN client | Native build |
|--|--|--|--|--|--|
| `libwebrtc` (Google; prebuilt `WebRTC.xcframework`, Android AAR) | yes | yes | yes | yes | large binary; state in native |
| `ex_webrtc` (Elixir WebRTC) | yes, in Elixir | no | no sender-side BWE; TWCC recorder, NACK, reordering jitter buffer | yes (`ex_ice`) | `ex_dtls` (OpenSSL) and `ex_libsrtp` (libsrtp2) NIFs; optional `ex_sctp` (Rust) |
| `str0m` (Rust, sans-IO) | yes | no | yes | no | one Rustler NIF; still builds `aws-lc-sys` (C) for certificates, even with the `rust-crypto` backend (see Spike results) |
| Membrane | via `ex_webrtc` | via ffmpeg/libopus NIFs | as `ex_webrtc` | as `ex_webrtc` | heavy; conflicts with mob's no-ffmpeg stance |

Mob's existing native media follows one rule: frames don't cross the BEAM.
`mob_screencast` encodes in MediaCodec/VideoToolbox and hands the BEAM Annex-B
NALs; `mob_audio_io` keeps samples on the audio thread.

## Decision

- **The plugin is `mob_webrtc`, one Elixir API with an engine behaviour and a
  fake**, per `guides/upstream_first.md`. Events reach the owner as
  `{:mob_webrtc, peer, event}` in engine-neutral terms, and descriptions and
  candidates are JSON-shaped maps, so app code doesn't change between engines.
- **The BEAM is the control plane**: signaling, call state, permissions, a
  `status/0` readback. **Native code is the media plane**: capture, encode,
  decode, echo cancellation, rendering. Only encoded frames (if anything)
  cross the NIF boundary.
- **Two-way calls want a full media engine** (`libwebrtc`). Echo
  cancellation, adaptive playout and bandwidth estimation decide whether a
  call is usable, and neither `ex_webrtc` nor `str0m` has the first two. A
  `libwebrtc` engine is spiked when an app needs calls (`webrtc-a9t.11`).
- **One-way streaming** (`mob_screencast` → browser, camera → viewer) runs on
  `ex_webrtc` on the device, with `ex_dtls`/`ex_libsrtp` as static NIFs. It
  keeps the whole protocol state in Elixir where agents can read it, and the
  spike proved it on both platforms. `str0m` is parked (`webrtc-a9t.2`): it
  only adds sender-side bandwidth estimation, at the cost of a second crypto
  stack.
- Membrane stays server-side (SFU, recording), not on the device.

## Consequences

- P2P still needs servers: signaling (Phoenix, or `mob_pair` on a LAN), STUN,
  and TURN, which mobile carrier NAT makes mandatory for a call product.
  Groups beyond 3–4 need an SFU.
- Background calling needs CallKit/PushKit on iOS and a `phoneCall` or
  `camera|microphone` foreground service on Android. The plugin manifest
  can't contribute a `<service>` yet (the gap `mob_screencast` documents).
- A `libwebrtc` engine keeps its state in native code, so its readback has to
  come from `getStats()` mapped into Elixir.
- Remote video renders through `Mob.UI.native_view`; Android native views get
  no element frames yet (MOB-534).

## Spike results

### `webrtc-a9t.1`: `ex_dtls` + `ex_libsrtp` as static NIFs

Works. The spike linked hand-built archives into the `webrtc_spike` app in
`~/code/mob_webrtc` (its script is gone; the plugin below replaced it).
Verified at rung 3, the iOS simulator (iPhone 17) and an arm64 Android
emulator (API 35), over dist with a probe module:

- both NIF modules load from the static table;
- a DTLS-SRTP handshake between two `ExDTLS` peers agrees on profile 0x01
  and matching keying material;
- `ExLibSRTP` protects an RTP packet with those keys and the other side
  unprotects it byte-for-byte;
- two `ExWebRTC.PeerConnection`s connect over real UDP on the device's
  interfaces and RTP arrives intact (connected in 1.3 s on the emulator,
  2.8 s on the simulator).

Not reached: rung 4. The Moto G had 584 MB free (`INSTALL_FAILED_INSUFFICIENT_STORAGE`)
and was claimed by another agent session; the Moto E is armv7, which the spike
didn't build; the iPhone needs an `ios_device` build.

What the port needed, each of which a real plugin has to carry:

1. **libssl.** The OTP tarballs ship `libcrypto.a` (OpenSSL 3.5.9) without
   `libssl.a` or headers. libssl has to come from the same tree and
   Configure flags (`mob_dev/scripts/release/openssl`) so it links against
   the tarball's libcrypto.
2. **libsrtp 2.7.0** cross-compiled with the OpenSSL backend, so AES-GCM
   profiles work.
3. **unifex's C runtime** plus a stub for shmex (its shared-memory payloads):
   bionic has no `shm_open`, and neither NIF uses shm payloads.
4. **Symbol isolation.** Both NIFs' unifex-generated code defines the same
   globals, so each NIF is prelinked (`ld -r`) into one object that exports
   only `<name>_nif_init`. The plugin gets this from mob_dev's `cpp_archive`
   `isolate_symbols: true` (`webrtc-a9t.6`), compiling with `-fno-common` so
   unifex's tentative `STATE_RESOURCE_TYPE` is a real, hideable definition.
   (The spike renamed it per NIF instead; left common, Apple's `ld -r` keeps
   it global and both NIFs would share one resource type.)
5. **Bundlex's loader.** It builds the NIF path from `:code.priv_dir/1` and
   falls back to `Mix.Project.build_path/0`. Mob's flat beams directory makes
   `priv_dir` answer `{:error, :bad_name}`, Mix isn't on the device, and
   `on_load` fails. An empty `lib/<app>/ebin` on the code path is enough,
   because the BEAM finds a static NIF by module name and never opens the
   path. The plugin does this at application start (`MobWebrtc.Native`), so
   apps don't. A mob/mob_dev fix waits for a second Bundlex NIF
   (`webrtc-a9t.3`).

Cost found on the way: `ex_dtls` only generates RSA-2048 certificates, and
`ex_webrtc` makes one per PeerConnection. That took 150–1,100 ms per key on
both targets, the same as OTP's `:crypto` on the same libcrypto. ECDSA P-256
took about 1 ms. The plugin makes one key and certificate at start and hands
it to every peer (`ex_webrtc`'s `key_cert` option).

Part of the simulator's cost is mob_dev's OpenSSL build for it:
`scripts/release/openssl/ios_sim.sh` configures `iossimulator-xcrun`, the
generic target, which means no assembly and 32-bit bignum words. The OTP
runtime's libcrypto is built the same way, so the plugin's libssl matches it.

### `webrtc-a9t.2`: `str0m`

Compile-only so far. `str0m` 0.26 with `default-features = false,
features = ["rust-crypto"]` builds as a static library for
`aarch64-apple-ios-sim` and `aarch64-linux-android`. **It is not pure Rust**:
`str0m-rust-crypto` turns on `dimpl`'s `rcgen` feature, and `rcgen` pulls in
`aws-lc-sys`, a C/assembly build that needs `ANDROID_NDK_HOME` and the NDK
compilers set for Android. Not yet linked into an app or run on a device.

## Plugin results

`mob_webrtc` (`~/code/mob_webrtc`, epic `webrtc-a9t`) ships the two NIFs as
`cpp_archive` entries built from the `ex_dtls` / `ex_libsrtp` dep sources,
against a prebuilt bundle (libssl and libsrtp2 for all five ABIs, one header
tree) pinned by sha256. `MobWebrtc.SelfTest` (NIFs loaded, DTLS-SRTP
handshake, SRTP round trip, two-peer loopback over the device's UDP) passed
through `mix mob.selftest` on:

| Device | Rung | Self-test |
|--|--|--|
| iPhone 17 simulator | 3 | 111 ms |
| arm64 emulator, API 35 | 3 | 96 ms |
| Moto E, armv7, Android 10 | 4 | 826 ms |
| iPhone, iOS 27.2.1 | 4 | 187 ms |

The emulator's peers went from `new` to `connected` in about 60 ms (device
log), against 1.3 s in the spike, which made two RSA keys per handshake.

First consumer, on the emulator: `mob_screencast`'s H264 through
`MobWebrtc.send_h264/4` to desktop Chrome, signaled over dist by the spike
app's viewer. Chrome's own `getStats()` counted 200 decoded H264 frames at
576×1280, and its video element showed the device's screen.

Not reached: rung 5 (release build) and rung 6 (the bundle isn't published,
so builds read it through `MOB_PLUGIN_PREBUILT_DIR`). The screencast example
wasn't run on a physical device: both platforms put a consent prompt on the
device that an agent can't answer.
