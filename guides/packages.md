# First-Party Packages

Mob is fully featured — but since 0.7.0 the capabilities live in focused
packages rather than one monolithic core. Core ships the kernel every app
needs (screens, navigation, rendering, state, storage, permissions,
distribution, the test harness, and the neutral light/dark/adaptive
themes); everything else is one dep + one config line away.

Activating a capability plugin takes a dep and a config line:

```elixir
# mix.exs
{:mob_camera, "~> 0.1"}

# mob.exs
config :mob, :plugins, [:mob_camera]
```

Every plugin with a manifest (`priv/mob_plugin.exs`) is checked at build time:
first-party ones are signed in release CI (mob_webrtc with its own key, the
rest with the shared first-party key), and the build refuses an activated
plugin that isn't trusted in `config :mob, :trusted_plugins`. Apps generated
by `mix mob.new` from mob_new 0.6.24 on pre-trust every signed first-party
plugin in that map (mob_deliver with `--deliver`). In an app generated
earlier, and for any third-party plugin, run `mix mob.plugin.trust <name>`
once.

A plugin's native code reaches the device only through a native build
(`mix mob.deploy --native` in development); a plain `mix mob.deploy` pushes
BEAMs only. A few packages activate differently; their Notes say how.

Style packages use the styles lane instead:

```elixir
config :mob, :styles, [:mob_themes]
config :mob, :default_style, :mob_themes
```

## Capability plugins

The core loop — screens, navigation, state, storage, the neutral theme,
distribution — is in mob itself. Everything below is opt-in.

### Device I/O

| Package | Gives you | Notes |
|---|---|---|
| [mob_camera](https://hexdocs.pm/mob_camera) | Photo/video capture, headless stills (`MobCamera.snap/1`), a hardware-encoded H264 video stream, live preview and frame streaming | The `<CameraPreview>` view node is in core: on iOS pair it with `MobCamera.start_preview/2`; on Android it binds CameraX itself. Frame streaming delivers on iOS only for now (on Android `start_frame_stream/2` succeeds but no frame arrives). `MobCamera.PreviewView` with `start_video_stream/1` shows the camera on both |
| [mob_photos](https://hexdocs.pm/mob_photos) | The system photo/video picker (`MobPhotos.pick/2`), library listing with metadata (`list_media/2`), thumbnails (`thumbnail/2`), and saving into the library (`save/3`) | The picker runs out of process and needs no runtime permission; listing and thumbnails of library items need `:media`, saving needs `:media_save` |
| [mob_video](https://hexdocs.pm/mob_video) | On-device video clip / probe / thumbnail / extract-audio | No ffmpeg; uses AVFoundation on iOS and MediaCodec on Android |
| [mob_media](https://hexdocs.pm/mob_media) | Media file helpers through the platform decoders: `MobMedia.info/2`, the audio track as 16 kHz mono PCM (`audio_pcm/2`, the format `MobWhisper.transcribe/2` takes), and one video frame as a JPEG (`frame/3`) | Android `MediaExtractor` / `MediaCodec`, iOS AVFoundation. No ffmpeg and no runtime permission; takes a local file path |
| [mob_location](https://hexdocs.pm/mob_location) | GPS/network location — one-shot + continuous | |
| [mob_sensors](https://hexdocs.pm/mob_sensors) | Every phone sensor: `MobSensors.list/0`, one-shot `read/2`, streaming `start/2` / `stop/1`, step history `steps/2`. Includes barometer, proximity, light, humidity, temperature, step counter and vendor sensors | Android lists every `SensorManager` sensor. iOS covers CoreMotion, `CMAltimeter`, `CMPedometer` and proximity, with no ambient light. Step sensors need `:activity_recognition`. For accelerometer/gyro/heading in core, see `Mob.Motion` |
| [mob_biometric](https://hexdocs.pm/mob_biometric) | Face ID / Touch ID / fingerprint auth | iOS + Android both green (Android now via platform BiometricPrompt on ComponentActivity) |
| [mob_scanner](https://hexdocs.pm/mob_scanner) | QR / barcode scanning (full-screen scanner) | Also activate `mob_camera` (it owns the `:camera` permission) |
| [mob_bluetooth](https://hexdocs.pm/mob_bluetooth) | Bluetooth Classic discovery, pairing, HFP and SPP (Android only); a BLE GATT peripheral (`MobBluetooth.Le`: advertise, notify, receive writes) on both platforms | Classic calls return `{:error, :unsupported}` on iOS (Apple gates Classic behind MFi). BLE scanning (`MobBluetooth.ble_scan/2`) is iOS-only, and there is no BLE central connect yet. Verified on both Moto G Power + iPhone |
| [mob_midi](https://hexdocs.pm/mob_midi) | MIDI in + out (over USB, Bluetooth LE MIDI, and app-to-app) | |
| [mob_audio_io](https://hexdocs.pm/mob_audio_io) | Low-latency audio output, input and duplex streams (AAudio on Android, RemoteIO / VoiceProcessingIO on iOS) that call your own C DSP on the audio thread, plus audio device lists and file decoding | For your own DSP, also register its NIF with `config :mob_dev, static_nifs: [%{module: :my_dsp, archs: [:all]}]`; the C interface is `priv/include/mob_audio_io.h`. Needs mob 0.9.31+. Input needs the `:microphone` permission |
| [mob_touch](https://hexdocs.pm/mob_touch) | Raw touch stream, observe-without-consume | Useful for gesture prototyping / analytics without owning the UI event flow |
| [mob_screencast](https://hexdocs.pm/mob_screencast) | The device's own screen as an on-device-encoded H264 stream | For remote viewing / WebRTC; `max_size` is Android-only today |
| [mob_speech](https://hexdocs.pm/mob_speech) | Speech-to-text: `MobSpeech.listen/2`, `stop/1`, `cancel/1`, with `{:speech, :state \| :partial \| :final \| :error, …}` events and a pluggable engine | The default engine is the platform recognizer (Android `SpeechRecognizer`, iOS `SFSpeechRecognizer`); pair with `mob_whisper` for offline recognition. Text-to-speech stays in core (`Mob.Speech`). |
| [mob_whisper](https://hexdocs.pm/mob_whisper) | Offline speech-to-text on the device: whisper.cpp as a `mob_speech` engine (`engine: MobWhisper`) | No Google/Apple speech service needed. The model (`base_en` default, `tiny_en` option, ~60 MB) downloads once with a SHA-256 check; `MobWhisper.prefetch/0` fetches it ahead of time. Verified on a Moto G 2021; iOS builds but hasn't run on a device. |
| [mob_nfc](https://hexdocs.pm/mob_nfc) | NFC: read and write NDEF tags, read raw tag UIDs, emulate a tag (Android HCE) | iOS via CoreNFC, Android via `NfcAdapter`. Tag emulation is Android-only. Device-verified on iPhone SE 3rd gen and Moto G Power 5G 2024. |
| [mob_audio_capture](https://hexdocs.pm/mob_audio_capture) | Global device-audio capture: meters audio that other apps or native players produce (Android `MediaProjection` / `AudioPlaybackCapture`) | A test-environment probe for audio the in-app `Mob.Audio` probes can't reach. Android only; iOS has no API for this and returns `{:error, :unsupported_on_platform}`. |

### Messaging + wake

| Package | Gives you | Notes |
|---|---|---|
| [mob_sms](https://hexdocs.pm/mob_sms) | System SMS composer pre-filled with recipient + body | `MobSms.compose/2` on both platforms. iOS observes send / cancel via the MessageUI delegate; Android hands off to the user's SMS app (outcome unobservable — see the plugin's per-platform-delivery docs). No permissions on either platform. |
| [mob_notify](https://hexdocs.pm/mob_notify) | Local notification scheduling + push token registration (device-side) | Two ends of the same wire as [mob_push](https://hexdocs.pm/mob_push) (server-side); delivery into `handle_info` is core behaviour. See [Push notifications](push_notifications.md). |
| [mob_wake](https://hexdocs.pm/mob_wake) | OS-triggered background execution (device-side) — iOS `BGTaskScheduler` + silent APNs, Android `WorkManager` + FCM data messages | For episodic work fired by the OS or a silent push (server-side push via [mob_push](https://hexdocs.pm/mob_push) using `MobWake.wake_payload/2`). Foreground + backgrounded verified end-to-end on Moto G Power 5G 2024 + iPhone SE 3rd-gen (MOB-268 / MOB-271); force-quit drop is intentional platform behaviour on both OSes. |
| [mob_background](https://hexdocs.pm/mob_background) | Keep-alive execution while backgrounded — iOS silent-audio session, Android foreground service | For continuous work (music, upload, walk tracker) that the user has explicitly kicked off. **Not the same as `mob_wake`** — mob_background keeps a process *alive* while backgrounded; mob_wake *wakes* a specific handler on an OS event. They stack. See [Background execution](background_execution.md). |

### Connectivity

| Package | Gives you | Notes |
|---|---|---|
| [mob_webrtc](https://hexdocs.pm/mob_webrtc) | WebRTC calls: peer connections (`ex_webrtc` on the device's BEAM), Opus audio, H264 video decoded into `MobWebrtc.video_view/1`, and data channels | Activate it with `mob_audio_io` (`config :mob, :plugins, [:mob_webrtc, :mob_audio_io]`) and register ex_sctp's NIF: `config :mob_dev, static_nifs: [%{module: :ex_sctp, init: "nif_init", archs: [:all]}]`. Needs mob_dev 0.7.33+ and Rust with the mobile targets. Outgoing video is RTP you supply, e.g. `mob_screencast`'s H264 |
| [mob_pair](https://github.com/GenericJam/mob_pair) (not on Hex yet) | Pairing and Erlang distribution between sibling Mob apps, on one phone or across Wi-Fi: QR link or typed code (SRP-6a), pinned mutual TLS 1.3, per-peer cookies, mDNS | A pure Elixir library, not a plugin: no mob dependency and nothing to activate; depend on a GitHub commit |

### System services

| Package | Gives you | Notes |
|---|---|---|
| [mob_secure_store](https://hexdocs.pm/mob_secure_store) | Small secrets (tokens, API keys): `MobSecureStore.put/2`, `get/1`, `delete/1`, kept in the iOS Keychain or in Android EncryptedSharedPreferences under a Keystore master key | On the host each value is a 0600 file. On a phone built without the NIF it stores nothing and answers `{:error, :secure_store_unavailable}` rather than fall back to files. The iOS simulator needs a Keychain entitlement in the app (see its README) |
| [mob_print](https://hexdocs.pm/mob_print) | The system print dialog for a PDF file: `MobPrint.pdf/2` (Android `PrintManager`, iOS `UIPrintInteractionController`) | `:ok` means the dialog was requested; there is no completion callback. PDF only, foreground only, no permissions |

### ML

| Package | Gives you | Notes |
|---|---|---|
| [mob_nx_eigen](https://hexdocs.pm/mob_nx_eigen) | On-device [Nx](https://github.com/elixir-nx/nx) backend backed by [Eigen](https://eigen.tuxfamily.org/) — the header-only C++ linear-algebra library, NEON-vectorised on ARM. Always-available CPU baseline for on-device numerics — needs no GPU, runs anywhere mob runs. | Makes `NxEigen.Backend` the global Nx backend at boot, falling back to `Nx.BinaryBackend` when the NIF can't load (as on an x86_64 Android emulator). Its self-test passes on an iOS simulator and an arm64 Android emulator. |
| [mob_vision](https://hexdocs.pm/mob_vision) | On-device OCR: recognize text in a still image file | iOS `Vision` (`VNRecognizeTextRequest`), Android ML Kit text recognition (bundled Latin model). No network and no runtime permission. Pairs with `mob_camera` / `mob_photos` for the image. Face and pose detection are planned. |
| mob_translate (not public yet, not on Hex) | On-device text translation: `MobTranslate.translate/3`, language detection (`detect/2`), the language list and model downloads (`languages/1`, `download/3` with `to:` and `wifi_only:`) | iOS Translation framework (iOS 18+), Android ML Kit translate + language-id. The text never leaves the device; the only network use is the model download on first use (~30–45 MB per language on Android, any network unless `wifi_only: true`; iOS asks the user). No runtime permission. Until it's released it is unsigned, so a git dependency must also be listed in `config :mob, :acknowledge_unsafe_plugins`. |
| [nx_tflite_mob](https://hexdocs.pm/nx_tflite_mob) | TensorFlow Lite from the BEAM with vendor accelerators: Apple Neural Engine on iOS, MediaTek/Qualcomm GPU and NPU HALs on Android | Install with `mix mob.enable tflite` (mob_dev), not `config :mob, :plugins`: it adds the dep and registers the static NIF. Runs pre-compiled `.tflite` models; it is not an Nx backend. |

### 3D + physics

| Package | Gives you | Notes |
|---|---|---|
| [mob_scene3d](https://hexdocs.pm/mob_scene3d) | Declarative 3D scenes: one scene IR, diffed and patched over a NIF wire, rendered by Filament | Working on both platforms (Metal on iOS, Vulkan/GLES on Android). |
| [mob_rapier](https://hexdocs.pm/mob_rapier) | 3D rigid-body physics: [Rapier](https://rapier.rs) as a Rustler NIF, with a named-world registry and face-up decode rules for dice | Not activated via `config :mob, :plugins`: register the NIF in `mob.exs` with `config :mob_dev, static_nifs: [%{module: :lab_physics, archs: [:all]}]` and set `config :mob_rapier, :otp_app, :my_app` (see its README). Physics only; render with `mob_scene3d` or your own view. |

### Delivery

| Package | Gives you | Notes |
|---|---|---|
| [mob_deliver](https://hexdocs.pm/mob_deliver) | Content-addressed BEAM delivery: signed over-the-air updates and just-in-time screen delivery | Signature-verified, hot-loaded module by module. Server side is `mob_deliver_server` (below). |

## Style packages

| Package | Gives you |
|---|---|
| [mob_themes](https://hexdocs.pm/mob_themes) | Five preset looks — Obsidian (default), ObsidianGlass, Citrus, Birch, Material3. Switch live with `Mob.Theme.set(MobThemes.Citrus)` |

## Component kits

| Package | Gives you | Notes |
|---|---|---|
| [mob_mishka](https://hexdocs.pm/mob_mishka) | Mishka Chelekom composites for Mob apps — dialogs, tabs, accordions, hue / alpha / range / angle sliders, semi-circle progress, JSON input, and more | Shipped as a proper Hex plugin (replaces the pre-`mob_new` 0.6 vendoring pattern). Reads Mob's theme tokens (see [Theming](theming.md)), so switching `Mob.Theme.set/1` re-skins every composite at once, identically on both platforms. `mix mob_mishka.gen <name>` ejects a specific composite into your `lib/<app>/components/` for editing with `config :mob_mishka, :override_namespace, MyApp.Components`. `mix mob_mishka.migrate` converts pre-plugin vendored apps in one pass. Design system upstream: [mishka-group/mishka_chelekom](https://github.com/mishka-group/mishka_chelekom) (Shahryar Tavakkoli / [@shahryarjb](https://github.com/shahryarjb)). |
| [mob_markdown](https://github.com/GenericJam/mob_markdown) (not on Hex yet) | Native Markdown views: `MobMarkdown.view/3` draws CommonMark plus GitHub tables and strikethrough in the platform's selectable text view (Markwon on Android, Foundation's Markdown parser on iOS) | Depend on a GitHub commit. Until it's released it is unsigned, so also list it in `config :mob, :acknowledge_unsafe_plugins`. Needs mob_dev 0.7.29+ |

## Framework integrations

| Package | Gives you |
|---|---|
| [mob_ash](https://hexdocs.pm/mob_ash) | Declare [Ash](https://hexdocs.pm/ash) resources, get generated list/detail/create screens per resource — Ash runs on-device |

## Server-side companions

| Package | Gives you |
|---|---|
| [mob_push](https://hexdocs.pm/mob_push) | APNs + FCM push sending from your Elixir server (no mob dependency — works for any app) |
| [mob_deliver_server](https://hexdocs.pm/mob_deliver_server) | Reference server for `mob_deliver`: compiles a Phoenix project's `mobile/` tree into content-addressed BEAMs, signs the manifest, and serves it from a Plug |

## Choosing plugins for an app

The catalog is deliberately un-monolithic — you pay for what you activate.
Some pairing hints:

- **Verification / OTP flow.** `mob_sms` + the built-in text-field
  `text_content_type: :one_time_code` prop (mob 0.9.1+) covers iOS
  QuickType autofill; `mob_sms`'s `MobSms.OneTimeCode.arm/2` covers
  Android via Google Play Services' SMS Retriever. Same shape on both
  platforms, no `READ_SMS` permission on Android.
- **Camera-centric app.** `mob_camera` for capture + preview,
  `mob_scanner` if you want QR/barcode as its own screen (activate
  `mob_camera` alongside it; it owns `:camera`), `mob_photos` for picking existing images
  from the library. `mob_video` for on-device editing.
- **Sensor / peripheral app.** `mob_bluetooth` for BLE + BR/EDR,
  `mob_midi` for musical instruments, `mob_location` for GPS,
  `mob_sensors` for barometer, proximity, light, steps and every other
  phone sensor, `mob_touch` if you need the raw touch stream.
- **Background sync.** `mob_notify` for local reminders, `mob_wake`
  for OS-triggered handlers (scheduler firings + silent-push receive),
  `mob_background` for continuous keep-alive while the app is
  backgrounded. Three distinct concerns — see each plugin's moduledoc
  for the "which one do I want" table.
- **Design system.** `mob_mishka` gives you the Mishka composites; `mob_themes`
  gives you five preset visual looks that all composites read from.
- **Push notifications end-to-end.** `mob_notify` on the client
  (register for pushes, receive them) + `mob_push` on your server
  (send APNs / FCM).

## Building your own

- Pure-Elixir UI kits: function composites work with a plain Hex dep, and
  tag-name composites via [`Mob.Composite`](Mob.Composite.html) — see the
  [Components guide](components.md).
- Anything deeper: `mix mob.new_plugin --tier 0|1|2|3|4` scaffolds a plugin
  with tests; the [Plugins guide](plugins.md) and the
  [manifest reference](MOB_PLUGINS.md) cover the rest.
- If your plugin will fill an obvious gap in the first-party catalog above,
  reach out — happy to review, credit, and potentially adopt it into
  first-party status once it stabilises.
