# Video negotiation in Boosteroid Android TV 2.6.9

**The native TV route explicitly requests 1080p, 1440p or 2160p and implements H.264, HEVC and AV1 playback.** The client chooses the resolution before opening the control socket. It advertises a codec and HDR capability when the server requests status, then configures the decoder from the server’s reply. The default and decoder frame-rate hint are 60 fps. These are properties of build 20609, with no live session or physical display measurement in this trace.

## Enabling and verifying H.265

**A fresh Android TV installation offers H.264.** Before Play, open **Settings → Stream Quality → Video codec** and select **Enable H.265 codec if available**. To test HEVC specifically on build 20609, leave AV1 off. Keep HDR off for SDR. Resolution and codec are independent in this build, so 1080p can request HEVC and selecting 4K alone still permits AVC. Boosteroid describes H.265 as taking priority when enabled. The APK resolves the two-switch case more specifically by testing eligible AV1 first. [Boosteroid codec defaults](https://help.boosteroid.com/en/content/supported-streaming-codecs) · [TV settings](https://help.boosteroid.com/en/content/how-to-change-stream-resolution-and-codec-on-tv)

The checkbox starts unchecked in the layout. `lc1` reads `H265_SUPPORT` with default false, and `jc1` writes that local preference. The codec travels in the native `stream/status` reply to `stream/getstatus`. For HEVC SDR the relevant fields are `params.codec="h265"`, `hdr=false`, `proto=5`, `framerate_max=60` and automatic `bitrate_max=0`. The client sends a single codec name. The Android preference keys stay local. The enqueue, start, details and client-added native URL parameters require no extra codec flag.

| What the client observes | Offer in `ob1.a` |
|---|---|
| Both optional preferences off, or a saved `DECODER_ERROR` | `h264` |
| AV1 enabled with an eligible decoder and no error flag | `av1`, including when HEVC is also enabled |
| AV1 disabled or unavailable, HEVC enabled and eligible, no error flag | `h265` |
| Neither enabled option has a usable decoder | `h264` |

Two details matter when an enabled switch still produces AVC. First, `dr` can exclude an HEVC decoder based on its name, hardware classification, latency features or performance relative to AVC. Its special override for a dimension **above 4096** never applies to 3840 × 2160. Second, `p11.c` can set `DECODER_ERROR` after more than 20 failed checks for a configured decoder. The startup path in `cb1.run` clears the flag. The subsequent server `stream/setstatus.value.codec` identifies the selected codec. Record the offer and reply separately when diagnosing a fallback.

### CloudNow on Apple TV

In the inspected CloudNow implementation, **Boosteroid → Settings → Stream Quality → Resolution** saves a combined preset in `boosteroid.stream.resolution`. The default 1080p preset offers AVC. The 1440p60 and 2160p60 SDR presets offer HEVC when the current output dimensions, maximum frame rate of at least 60 Hz and hardware HEVC support qualify. An unavailable saved mode resolves to 1080p AVC. The pause menu sends only `screenSize`, so lowering the size within a higher preset does not explicitly renegotiate the codec. In **Standard** statistics, check **HEVC** or **AVC** alongside decoded dimensions. An earlier physical 2160p60 report omitted that codec reading. [Mode selection](../../CloudNow/UI/BoosteroidServiceView.swift) · [Negotiation](../../CloudNow/Boosteroid/BoosteroidNativeTransport.swift) · [Statistics](../../CloudNow/UI/BoosteroidPlayerView.swift) · [Device record](validation.md)

An offline Swift probe exercised the extracted mode and status branches for all three launch presets and 18 combinations of server codec and HDR flag. Both higher presets accepted SDR H.265 and SDR H.264 fallback. The 1080p preset accepted only SDR H.264. All rejected AV1 and HDR. For Android-style 1080p HEVC, separate the codec preference from resolution, gate HEVC by hardware support, and use that decision in both the offer and reply validation. Drive the decoder from the accepted server choice. Test the same launch size with both preferences and a server fallback. A 4K decode alone cannot establish the codec used by a particular live session.

Game audio follows its own path. Both Android TV receivers feed the same Opus decoder at 48 kHz stereo. No audio setting is required for HEVC. [Audio receiver and decoder](android-tv-2.6.9-audio.md) · [CloudNow Opus decoder](../../CloudNow/Boosteroid/BoosteroidOpusDecoder.swift)

## Resolution from settings to the screen

| Setting in TV app | Persisted maximum | Native launch dimensions | Network-test reference |
|---|---:|---:|---:|
| Full HD (default) | 0 | 1920 × 1080 | 24 Mbit/s |
| 2K | 2 | 2560 × 1440 | 44 Mbit/s |
| 4K | 4 | 3840 × 2160 | 64 Mbit/s |

1. The settings fragment writes the selected value to local `maxUserResolution`. It hides the 4K row for `Build.MODEL == Chromecast` and hides the stream quality tab for `AFTSSS` (case-insensitive comparisons). The values in the last column become `yk1.d`, used when evaluating a speed test. The encoder bitrate limit has a separate control. Evidence: `lc1.onViewCreated`, `k81.a`, `StreamActivity.v`, `qp1.d(long)`.
2. `StreamActivity.v` sets the session ceiling `customUserResolution` at launch and opens the native WSS route. The query suffix is `&x=<width>&y=<height>&lang=<language>&tv=1&clientType=native&devType=tv&os=atv`. These identity values document the official Android client. A 4K setting follows the same URL builder as Full HD.
3. The in-game overlay exposes the three sizes and disables choices above the session ceiling. `dc1.o` emits a native WebSocket message with type `stream`, action `screenSize` and a value object with integer `width` and `height`. With a 4K ceiling the user can lower the resolution and return to 4K. The choice requests a change. It doesn't confirm that a new frame arrived.
4. `StreamActivity` initially sets aspect ratio from the settings. When MediaCodec signals an output-format change, `n11.run` reads its width and height. `gw0.a` derives visible dimensions from valid inclusive crop bounds and falls back to the reported dimensions. `pz0.a` posts a layout change when the decoded size differs. This gives CloudNow a concrete acceptance criterion for an in-session change: a frame with the newly reported visible dimensions.

## Codec, HDR and frame rate

| Stage | Evidence in this build |
|---|---|
| Local preferences and decoder discovery | The AV1, H.265 and HDR settings in `lc1` are independent booleans, each defaulting to false. `StreamActivity.o` builds the decoder search for the selected maximum dimensions. `dr` searches for AVC, HEVC and AV1 decoders. It considers decoder names, hardware/software and low-latency characteristics and compares candidates using Android performance points or achievable rates at the requested size and 60 fps. A MIME type alone is insufficient to reproduce the decision. |
| Client offer | On incoming `stream/getstatus`, `rc` calls `ob1.a()`. It selects AV1 first when opted in and available, otherwise HEVC when opted in and available, then H.264. A persisted `DECODER_ERROR` bypasses both optional choices. The outgoing `stream/status` message has value `ok` and a separate `params` object. Fields include `ver`, `proto=5`, `type=androidTV`, `gpu`, `codec` (`av1`, `h265` or `h264`), `hdr`, `framerate_max` and `bitrate_max`. |
| HDR eligibility | HDR advertising requires three things together: the chosen AV1/HEVC decoder declares profile `0x1000`, the app reports a compatible HDR display and the HDR preference is enabled. The display check recognizes Dolby Vision, HDR10, HLG and HDR10+ capability identifiers. Those are local eligibility inputs. They do not establish four available stream formats. |
| Server choice | `rc` parses the value of `stream/setstatus` as `SetStatusModel`. It maps `h265` to decoder mode 1, `av1` to 2, and other codec names to AVC mode 0. It retains the server’s HDR flag and protocol version. `ob1.b`, `StreamActivity.j` and the startup branch in `cb1.run` carry the chosen mode into `p11`. The standalone incoming `framerate` value is parsed and discarded here. |
| Decoder configuration | `p11.d` selects `video/avc`, `video/hevc` or `video/av01` and builds a MediaFormat at the requested dimensions. It sets a frame-rate hint of 60, and sets maximum dimensions when adaptive playback is available. On server-reported HDR, it sets BT.2020, ST 2084/PQ, limited range, a packaged 29-byte static metadata block and dedicated HEVC/AV1 HDR profile fields on the applicable branches. These decoder settings do not measure received color or verify HDR output. The routine retries with fewer low-latency options on configuration failure. |
| Presentation | `p11.a` configures the codec to a Surface and starts it. The receiver's `bj1.g` queues assembled input. `n11.run` drains available outputs, discards older pending frames and schedules the latest for display. The saved `maxUserFps` preference read has a default of 60. The inspected app path provides no 120 fps selection. The desktop’s 120 fps AVC test asset is a different result. |

**Bitrate.** Automatic mode sends zero as the limit. For manual mode `ob1.a` reads `maxUserBitrate` (default 40) and multiplies by 1,000,000 for `bitrate_max`. The in-game overlay calls `dc1.n` to send `stream/bitrate_max` with the same conversion. Its seek bar has maximum 80, initial progress 40 and a minimum of 3 on API 26+. Separate this requested ceiling from received traffic and displayed FPS.

## Consequences for CloudNow

- Deliver 1080p60 AVC first, then exercise 1440p60 and 2160p60 over the same native transport. Give the session model separate fields for initial maximum size, current request, server-selected codec/HDR and actual visible output. Retain a supported fallback if a server selects a different codec or hardware decoding fails.
- Exercise the three native status choices with synthetic fixtures, including AV1/HEVC opt-in competition, fallback after decoder failure, and a server choice different from the offer. Gate each higher codec on the actual Apple TV device, decoder and display chain. Verify 4K60 first with SDR, then separately verify bit depth, transfer and output in an HDR session before enabling HDR.
- For downshift and restore, verify decoder reconfiguration, correct crop, aspect ratio and bounded latency while audio and held gamepad inputs continue. Reuse CloudNow’s VideoToolbox and presentation abstractions. The Android vendor-specific codec flags and static mastering metadata do not transfer directly to tvOS. [CloudNow native playback](cloudnow-native-playback.md) · [Mac UHD sample comparison](macos-native-client.md)

## Reproducing the static trace

Use the base APK from the supplied APKM. Decode `classes2.dex` with apktool and inspect `smali_classes2/com/boosteroidtv/streaming/UI/tv/StreamActivity.smali`, `lc1.smali`, `dc1.smali`, `rc.smali`, `ob1.smali`, `dr.smali`, `p11.smali`, `n11.smali` and `gw0.smali`. The overlay seek bar is in `res/layout/tv_fragment_stream_controls.xml`. JADX omits the bodies of `ob1.a`, the `dr` constructor and `p11.d` from its normal Java output. Use their smali implementations to verify the codec branches and arguments. The separate [1.2.9 video trace](android-tv-video-modes.md) describes the older fixed AVC/1080p client.
