# mob_webrtc carries its own media plane: Opus over mob_audio_io, platform H264 decoders
- Date: 2026-11-27
- Status: accepted
- Tracking: `mob_webrtc` beads `webrtc-a9t.22`
- Builds on: `2026-11-27-webrtc-engine-split.md`

## Context

`mob_webrtc` moved RTP between two phones, but nothing decoded, rendered or
played it. Proving a call needs both directions of the media plane on both
platforms, while keeping the engine-split rule that frames don't cross the
BEAM as raw pixels or PCM.

## Decision

- **Audio**: one C NIF for both platforms (`mob_webrtc_audio_nif`), libopus
  1.5.2 from the plugin's prebuilt bundle (0.2.0). It is a processor of
  `mob_audio_io` (`mai_register`), not a second audio stack: the microphone
  path opens a `:duplex` stream with `preset: :voice` (VoiceProcessingIO on
  iOS, VOICE_COMMUNICATION on Android, so the platform's echo cancellation);
  a test tone or receive-only opens `:output`, which needs no permission.
  Only Opus packets cross into the BEAM.
- **Video**: the platform decoders, behind one NIF contract
  (`mob_webrtc_video_nif`): VideoToolbox into an `AVSampleBufferDisplayLayer`
  on iOS, MediaCodec into a `SurfaceView` on Android, shown by
  `MobWebrtc.VideoView`. The BEAM hands over whole Annex-B access units.
- **H264 depayloading is ours** (`MobWebrtc.H264.depayload/3`): ex_webrtc
  0.18's depayloader drops the header byte of single-NAL-unit packets, so an
  SPS arrives as a type 2 NAL and no decoder ever starts.
- Readbacks are the proof surface: decoded frames and size per view, received
  audio's dominant frequency, level, played frames and underruns.

## Consequences

- Verified Moto G (Android 11) ↔ iPhone (iOS 27.2.1), both directions, over
  Wi‑Fi: Moto G → iPhone 399 frames decoded at 636×1280, 0 dropped, tone
  440.0 Hz; iPhone → Moto G 750×1334 decoded, tone 1000.0 Hz. The Moto G's
  screenshot shows the iPhone's screen in the view; the user saw the Moto G's
  screen on the iPhone and heard both tones. The iPhone's own screenshot can't
  see the video layer (it samples black), so iOS pixels rest on the user's
  eyes and the simulator's pixel match.
- `mob_dev` gained two plugin build features on branch
  `webrtc-a9t.6-isolate-symbols`: `isolate_symbols`, and an iOS link check
  that accepts symbols other activated plugins define (`mai_*`).
- Still missing for a usable call: an adaptive jitter buffer and clock-drift
  correction for audio (playout drops audio past 500 ms) and B-frame
  reordering for video. Two-way calls on one peer connection, TURN, and a
  production signaling channel are open.
- Correction (same day): this record first listed the microphone path as
  unverified on a device. It has since been verified iPhone mic → Moto G
  speaker (`:duplex`, preset `:voice`): about 4,300 packets decoded with no
  underruns, and the user heard their voice clearly, about 100 ms late by ear.
  The Moto G's microphone has not sent yet.
- `MobWebrtc.Audio` is one per device (the NIF's state is global).
