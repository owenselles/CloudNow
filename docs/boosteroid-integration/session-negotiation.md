# Boosteroid native session negotiation

**The Mac advertises its capabilities in response to `stream/getstatus`.** The launch URL carries screen geometry and refresh rate. The status reply carries a codec preference, user limits and test results. The server then has its own say through `stream/setstatus`. The safest new control for CloudNow is **Auto or 3–80 Mbps**, since both native clients agree on the launch field, runtime message and units.

The primary reference is the supplied [Mac 1.10.24.4981582f Beta arm64 binary](macos-native-client.md). Addresses are unslid. UI line numbers refer to the embedded `/desktop/Streaming/` resources registered at `0x10000b658`. Cross-checks use [Android TV 2.6.9 build 20609](android-tv-2.6.9-video.md) and the CloudNow working tree. These are client contracts reconstructed from code. The examples use synthetic data. Server acceptance, ordering across transports, effective quality and current production defaults require a live session.

## 1. From Play to the native socket

| Phase | Mac behavior | Evidence |
| --- | --- | --- |
| Queue | POST `/streaming/session/enqueue` with integer `appId`. After admission, POST `/streaming/session/start` with string `sessionToken`. Read `data.sessionId` and `data.gateways`. No quality settings appear in these bodies. | `0x100050528–0x1000505e4`, `0x100051850–0x100051954`, `0x1000b7650–0x1000b7a08` |
| Avoid a second start | The V2 path sets the flag at controller offset `0x84`. The common start routine returns success immediately when set. The separate `StartStreamingWeb` branch uses `appId` and reads `data.url`. Sending both would misread the native flow. | `0x1000be0c0`, `0x1000bb10c–0x1000bb128`, `0x1000bb2d4`, `0x100083188–0x1000831a0` |
| Resolve | POST `/streaming/session/details?session=<id>`. Read `data.queryString` and optional `data.gw`. Rank the supplied routes using the [gateway selection algorithm](server-selection.md). | `0x10005087c–0x100050890`, `0x1000bb84c–0x1000bbb48` |
| Open native control | Use the selected gateway and append the display parameters below to the opaque query. The Mac also sets a desktop User-Agent. | `0x100064658–0x100064670`, `0x100115ef8`, `0x100131770–0x1001318c8`, `0x100131f04`, `0x10013217c–0x10013219c` |

Paths above are the Mac action constructors' relative paths. For CloudNow, keep the [verified TV version prefixes and ownership checks](selected-game-session.md). Never log or reconstruct the session query.

```text
Mac     wss://<host>:<port>/native?<query>&x=<width>&y=<height>&rs=0&mobile=0&refreshRate=<Hz>
TV      wss://<authority>/native?<query>&x=<width>&y=<height>&lang=<language>&tv=1&clientType=native&devType=tv&os=atv
```

Mac `tryHost` reads the window's screen or primary screen, multiplies logical dimensions by device pixel ratio, rounds to pixels, and reads the refresh rate. The fallback constants are 1920 × 1080 and 60 Hz (`0x100064204–0x1000643d4`). A 120 Hz display and a 60 fps stream cap are compatible inputs. The Mac literal fixes `rs=0` and `mobile=0`. There is no demonstrated user switch for either. This build still initializes its Reed–Solomon decoder, so interpreting `rs=0` as “disable packet repair” is unsafe.

Boosteroid separately describes [preferred desktop session resolution](https://help.boosteroid.com/en/content/choosing-preferred-screen-resolution-sJZ1A) and automatic monitor-based selection. The automatic path is visible here. A manual override API was not established in this build. The game's own resolution and the decoded picture can differ from requested geometry.

## 2. The Mac capability offer

On `{"type":"stream","action":"getstatus"}`, a worker prepares the reply. It waits while the speed tester is active, then polls for a video payload measurement for up to 20 sleeps of 20 ms if needed. The 400 ms budget applies only to that second wait. The decoder test also has a separate wait before launch. See `0x100083080–0x1000830ac`, `0x10007ce5c`, `0x10007f380–0x10007f3c0` and `0x10007f668–0x10007f6b8`.

An illustrative offer with a manual 40 Mbps limit and a 60 fps cap follows. The version and GPU placeholders stand for dynamic strings. The test values illustrate separate measurements.

```json
{
  "type": "stream",
  "action": "status",
  "value": "ok",
  "params": {
    "type": "macos",
    "ver": "<client version>",
    "gpu": "<OpenGL GPU name>",
    "proto": 3,
    "codec": "h265",
    "bitrate_max": 40000000,
    "bitrate_test": 75000000,
    "framerate_max": 60,
    "framerate_test": 105,
    "cursor_zip": true,
    "mtu": 1420
  }
}
```

| Field | Explicit contract and origin |
| --- | --- |
| `type`, `ver`, `gpu`, `proto` | Lowercase `macos`, version string, OpenGL GPU name, integer 3. The nested type identifies the platform. The top-level type stays `stream`. |
| `codec` | One string from `preferredCodecExtension()`. The observed choices are `h264` and `h265`. There is no AV1, HDR or audio-format field in this Mac offer. |
| `bitrate_max` | Integer bits/s. The saved float in Mbps is truncated to an integer then multiplied by 1,000,000. Zero selects automatic operation. |
| `bitrate_test` | Integer from the speed-test model, passed directly without the manual-limit multiplier. The nine-entry params template initializes this key to integer zero. A positive measured result replaces it. |
| `framerate_max` | Integer 60 or 120, selected by the saved FPS switch. The fresh preference defaults to false (60). |
| `framerate_test` | Integer decoder performance result for the offered codec. A result of −1 becomes 120 in this code path. It is unsafe to infer 120 fps delivery from this fallback. |
| `cursor_zip` | Boolean true. The cursor path also handles zipped resources and decompression failures. Only advertise this when the consumer supports it. |
| `mtu` | Optional integer. Added only when a positive, locally acceptable probe length exists. No observation means the key is absent. This measures a video UDP datagram payload in bytes. |

The JSON template is built at `0x100145c5c–0x100146258`, including the zero at `0x1001460f0–0x1001460f8`. Trace the caller at `0x10007f3c0–0x10007f660` and `0x10007f944–0x10007f974` into `sendStatus` at `0x10013ca64–0x10013cf5c`. The final two integers arrive on the stack. Their destinations are `framerate_test` and `mtu`. The client follows status with `stream/refreshRate`, `stream/screenSize` and `sendInitialInfo` in that call order (`0x10007f9bc–0x10007f9fc`).

### How the Mac chooses H.265

The decoder starts with an AVC extension. The performance test assigns HEVC to slot 0 and AVC to slot 1. In the comparison branch, **HEVC wins when its measured FPS exceeds 1.10 × AVC FPS**. A tie goes to AVC. Other branches bypass this comparison. An empty first result list selects the second slot, and a flag or a first-record metric above 239 selects the first slot directly. The flag's user-facing meaning is unresolved. The 10% rule alone cannot reproduce every decision.

See `0x10015dafc–0x10015db08`, `0x100165eec–0x100165ef8` and `0x10016bcd8–0x10016bd94`. The status worker copies the extension before setting the decoder's local codec ID back to AVC at `0x10007f4b4`. That reset leaves the copied offer intact. Boosteroid's [codec guide](https://help.boosteroid.com/en/content/supported-streaming-codecs) also describes automatic performance-based desktop selection. The TV app instead starts with AVC and has local opt-ins.

## 3. What the gateway decides

The following handlers operate independently. Preserve the differences between fields at the top level and fields under `value`. A partial order is more useful than assuming one global packet sequence.

| Message | What the Mac consumes or does |
| --- | --- |
| `stream/setstatus` | Reads nested `value`. Numeric `framerate` ≥120 enables the FPS switch. A checked switch then applies 120 locally. Lower positive replies follow the 60 path. A missing field has its own diagnostic. Numeric `svc` goes to both the repair and video decoders. Boolean `mouse_drv` selects a send-delay argument of 5 when true and 4 otherwise. `codec` containing `h265` selects HEVC, with an AVC branch otherwise. A missing codec is logged separately. The handler also processes optional `mtu`. See `0x10007c708–0x10007cacc`, `0x10007d838–0x10007dcf0` and `0x10006ca78–0x10006ca9c`. |
| `settings/udpforward` | Reads top-level `ip` string and numeric `audioport`, `videoport`. The description callback passes these to streamer initialization and start. See `0x10013ac60–0x10013ad4c`, `0x10013b3c0–0x10013b4c0` and `0x1001160c4–0x1001160e4`. |
| `settings/streamIds` | Desktop metadata includes `applicationName` and unsigned `width`, `height`, `languageCode`, `sensitivity` with numeric defaults 0, 0, 1, 100 respectively. These are server metadata. The dimensions alone do not prove coded resolution. See `0x10013af84–0x10013b0ec`. |
| `stream/key` | After installing the supplied material the Mac replies with `{"type":"stream","action":"key","value":"ok"}`. The same path sends mouse and keyboard registration, default cursor request, layout, activity and microphone state. If nonzero it also reports the best decoder FPS using `stream/framerate`. See `0x10007cd1c–0x10007cdbc`, `0x10007d7c4–0x10007d7fc` and `0x100145630–0x100145794`. |

For TV, preserve `value.proto` and HDR validation. The Mac handler above does not establish a requirement that every gateway echo every offer field. Neither client demonstrates a per-session request for Opus sample rate, channel count, audio bitrate, bit depth, chroma format, GOP length, encoder preset or a specific GPU. See [audio handling](android-tv-2.6.9-audio.md) and [input registration](macos-native-client.md).

### UDP bootstrap and packet size

- **Association.** Mac `_sendPings` loops ten times over the two remote ports. Both calls pass length 6, and the bytes at `0x10597e6bf` are `70 69 6e 67 00 01`. The length reaches `sendto` unchanged. The last two bytes may result from the literal's storage. Their meaning is unknown. TV uses four ASCII bytes. See `0x100124fd8–0x1001250d4` and `0x10012e4a8–0x10012e510`.
- **Relay.** The Mac stores the audio and video settings strings separately. Once both flags are set it signals `jsonReceived`. The port sender contains ten alternating pairs of WebSocket sends guarded by connection state. See `0x100125bc0–0x100125be4`, `0x1001261f0–0x100126214`, `0x100116220–0x10011644c` and `0x100133b34–0x100133ce8`. CloudNow forwards the first valid settings text independently per flow. No live evidence requires desktop repetition on TV.
- **Probes.** The Mac recognizes the eight-byte ASCII prefix `BSTRPMTU` on the video path and tracks the largest observed datagram length. It consumes recognized probes before video processing (`0x100125768–0x100125810`, `0x100127414–0x100127418`). The offer guard allows nonzero lengths 13 through 1420. The return path checks the server integer fits an unsigned 16-bit value, otherwise retains the measurement, then validates the decoder layout. Zero maps to the default 1420-byte datagram with 1408 bytes after a 12-byte header (`0x10007c7e0–0x10007c8f0`, `0x1001580b4–0x100158104`, `0x1001583a8–0x1001583c8`).
- **Ordering risk.** The Mac starts UDP on the endpoint callback and can observe probes before sending status. CloudNow starts media only after endpoint, key and codec are available. Blocking its status reply on a probe could delay the very negotiation that supplies those prerequisites.

## 4. Runtime controls and limits

Each entry below is a separate native WebSocket JSON message. Examples illustrate shape and units. There is no demonstrated per-change success acknowledgement for every control.

```jsonl
{"type":"stream","action":"bitrate_max","value":40000000}
{"type":"stream","action":"bitrate_max","value":0}
{"type":"stream","action":"framerate_max","value":120}
{"type":"stream","action":"refreshRate","value":59.94}
{"type":"stream","action":"screenSize","value":{"width":1920,"height":1080}}
{"type":"stream","action":"page","is_visible":true,"is_focus":true}
{"type":"settings","action":"microphone","value":false}
```

| Surface | Available option and constraints |
| --- | --- |
| Bitrate | `Settings.qml` lines 648–694 show a manual switch and a slider from **3 to 80 Mbps in steps of 1**. Stored defaults are unchecked and 0. Enabling takes the model's starting value. Disabling clears the limit. The slider sends an update on release. The conversion is decimal Mbps × 1,000,000 at both startup and runtime. See `0x1001ab18c–0x1001ab1a4`, `0x1001ab4c8–0x1001ab4e0`, `0x1000bed08–0x1000bee9c`, `0x10013f094–0x10013f0e4` and TV `dc1.n`. [Official bitrate and FPS guide](https://help.boosteroid.com/en/content/how-to-change-bitrate-and-streaming-fps) |
| Frame rate | `Settings.qml` lines 600–643 bind the switch to `fpsCanSwitch`. Default off, persisted in `Streaming/fpsChecked`. Toggle sends an integer 60 or 120 and updates local frame limits. See `0x1001aae5c–0x1001aae74`, `0x1000bec60–0x1000bed04` and `0x10013f4a0–0x10013f4e4`. A 120 fps test result alone does not unlock it. |
| Display | Floating-point refresh and integer dimensions are separate messages. Also sent on relevant display changes at `0x100065a84` and `0x1000660ec`. The client can express a new size. Accepted ceilings remain service-dependent. |
| Presence and microphone | Visible and focused are independent booleans. Microphone state depends on availability and mute state. No microphone permission should be inferred from session admission. See `0x10013bdcc–0x10013be14`, `0x100144d3c–0x100144e60` and `0x10007cda8–0x10007cdbc`. |
| Performance reports | `stream/bandwidth` carries a numeric speed result when available, guarded against repeated reporting on that path. `stream/framerate` carries best decoder FPS. The separate `stream/bitrate` telemetry reports reception. Keep these apart from user limits. See `0x10007c520–0x10007c56c`, `0x10007d7d4–0x10007d7fc` and [latency and feedback](streaming-latency.md). |

**Hidden debug controls.** There is another serializer with top-level `type:"request"`, `action` equal to `bitrate`, `framerate` or `redundancy`, and numeric `value`. Its wrappers convert bitrate to bits/s and pass through FPS and redundancy. `ParamsPanel.qml` shows sliders of 1–32 Mbps, 10–60 fps and 0–100 percent. The bitrate label says 2–32, the redundancy signal is integer despite a half-step slider, and `DebugPanel.qml` lines 125–145 hard-code the panel invisible with a differently cased redundancy handler. These are poor evidence for supported production controls. See `0x100146c94–0x100146dfc`, `0x10013e9d0–0x10013ea88`, `0x10013ee10–0x10013ee40` and `0x1001cb9f4–0x1001cba74`. Server acceptance is unverified.

## 5. The Mac connection warning

`calcRecommendedBitrate` multiplies screen width by height and takes the first ascending pixel threshold greater than or equal to that product. The table comes from eight little-endian pairs of 32-bit integers at `0x10597a4f0–0x10597a52f`. The lookup and fallback are at `0x10006c194–0x10006c598` and `0x10006c768–0x10006c778`.

| Up to this many pixels | Example dimensions | Recommended value |
| ---: | --- | ---: |
| 921,600 | 1280 × 720 | 14 |
| 1,044,480 | 1360 × 768 | 17 |
| 1,440,000 | 1600 × 900 | 20 |
| 2,073,600 | 1920 × 1080 | 24 |
| 2,359,296 | 2048 × 1152 | 34 |
| 3,686,400 | 2560 × 1440 | 44 |
| 5,760,000 | 3200 × 1800 | 54 |
| 8,294,400 | 3840 × 2160 | 64 |

A lookup miss falls back to 25, even above UHD. Avoid extrapolating that value to higher modes. In the enabled warning path, the app shows an unstable connection if session ping exceeds 20 ms **or** measured speed divided by 1,048,576 and truncated is below the recommendation. The dialog also grades headroom at 1.2× and 1.3×. See `0x100062d40–0x100062d5c`, `0x1000803a8–0x1000803e4`, `0x1000805f8–0x1000806e8` and `UnstableConnectionDialog.qml` lines 21–32.

The UI labels this speed Mbps, while the warning uses a binary divisor. For UHD the comparison therefore needs 67,108,864 bits/s to reach 64. Entering 64 on the manual slider sends 64,000,000 bits/s. **The table drives a warning.** It does not establish an automatic bitrate cap, allocation threshold or per-codec quality guarantee.

## 6. CloudNow implementation priorities

For the current implementation and simulator evidence, see [protocol 3 versus 5 on Apple TV](protocol-validation.md). CloudNow has since added codec and bitrate selection, decision logging and a guard against incompatible video packet sizes.

1. **Keep the TV identity and protocol.** [Allocation](../../CloudNow/Boosteroid/BoosteroidAllocation.swift) uses TV parameters with `os=tvos`. [Native transport](../../CloudNow/Boosteroid/BoosteroidNativeTransport.swift) advertises `type:"tvOS"`, `proto:5`, SDR, 60 fps and automatic bitrate. It accepts both nested and stringified status values. Avoid mixing in the Mac protocol number, desktop URL flags or invented benchmark scores.
2. **Verify the shared bitrate preference.** Auto maps to 0. Manual maps to an integer 3…80 multiplied by 1,000,000. The [quality tests](../../CloudNowTests/Boosteroid/BoosteroidSessionQualityTests.swift) exercise repeated status responses and live changes. Verify restoration on reconnect and measure received bitrate separately because a ceiling can exceed actual traffic.
3. **Record the server decision.** CloudNow reads codec, protocol, HDR and mouse-driver state. Track the offered values, returned `framerate`, `svc`, optional `mtu`, actual coded dimensions, frame cadence and packet-size distribution separately. Keep unknown fields compatible. Exclude credentials, endpoint queries and media keys. Qualify 120 fps on the entire device path before adding any UI.
4. **Defer desktop-specific capabilities until supported.** Both the [video receiver](../../CloudNow/Boosteroid/BoosteroidNativeTransport.swift) and [packet parser](../../CloudNow/Boosteroid/BoosteroidMediaPackets.swift) assume 1420 bytes. CloudNow now filters probe datagrams and rejects explicit incompatible sizes in the [decision parser](../../CloudNow/Boosteroid/BoosteroidSessionQuality.swift). Validate a smaller fixture throughout parsing, parity repair and decode before advertising `mtu`. Keep the existing bootstrap until a controlled comparison shows a need for a change.
5. **Validate with an owned session.** Use the same game and gateway conditions. Capture sanitized event order and time to first frame, then vary only bitrate or screen size. Verify AVC fallback from an HEVC offer, duplicate and reordered status/key/endpoint events, port rotation, cancellation, and explicit End. Compare freezes and input latency as well as mean throughput. A successful socket write alone proves only that the client submitted the request.
