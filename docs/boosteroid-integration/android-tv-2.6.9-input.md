# Physical controller input in Boosteroid TV 2.6.9

**The TV gameplay path still sends physical controller input as JSON text on the native control WebSocket.** The current build adds device-specific layouts and trigger source handling. It also parses incoming rumble without driving an actuator. The CloudNow baseline is one registered Apple extended gamepad with analog triggers and a single ordered WebSocket sender. The Mac client's additional UDP axis path has no counterpart in the traced TV writers. [Previous TV capture](android-tv-controller-capture.md) · [Mac sender comparison](macos-native-client.md)

## Evidence and entry points

The input code is in `base.apk/classes2.dex` of the supplied build 20609. Below, short class names refer to the obfuscated DEX names. JADX emits these under `sources/defpackage/`. For the two incomplete JADX methods, inspect apktool's `smali_classes2/com/boosteroidtv/streaming/UI/tv/StreamActivity.smali`, methods `n(ILandroid/view/KeyEvent;)Z` and `z(Landroid/view/MotionEvent;)Z`. The four hardware-layout tables are the last four integer arrays in `smali_classes2/mi.smali`. [Supplied APKM](../../../CloudStroid/com.boosteroidtv.streaming_v.2.6.9.tv-20609_1arch_2dpi_24lang_c2e4d6f1d009c45d3cefa3b711362875_apkmirror.com.apkm)

- `cb1.run` creates `q50` from Android's `InputManager` during stream startup and installs the streaming view's generic-motion listener. That listener calls `StreamActivity.z`. Hardware key down/up run through the activity and its `n` mapper. Mouse source events branch separately. `TouchCloudActivity` also detects controllers for its own UI. Counting a paired pad on that screen does not prove stream registration.
- An unseen device on the motion path triggers registration and consumes that event. Overlay key-down and overlay generic motion also have registration paths. `onInputDeviceAdded` in the stream activity handles physical mouse presence. `onInputDeviceChanged` invalidates the cached controller layout. Entry into `q50.a` requires a valid device, a gamepad or joystick source, no pending registration for that Android ID and an open socket.
- `q50.a` sends `type=controller, action=connected, name=<decimal Android device ID>`. `rc` dispatches the reply and `ry1.r` parses the name back to an integer, stores the assigned ID, initializes the last hat and sticks to zero and the two trigger sentinels to −32768, and clears pending/chord flags. Names containing a hyphen or `virtual` take a separate roster path. Use a decimal alias local to each socket generation. Discard a stale ACK after disconnect. The virtual-pad QR and the account QR have separate lifecycles.
- `StreamActivity.onInputDeviceRemoved` sends a disconnected message with the mapped ID and clears mapping, motion and layout caches. The observed path can attempt a disconnect with zero when the map has no entry. CloudNow should send one disconnect per assigned ID, invalidate pending aliases too, and restore the previous GameController handlers when releasing the streaming lease.

## Multiple players on one stream

**Android TV supports independent controller registrations on one native WebSocket. Its pairing UI treats four players as full. CloudNow currently registers one physical pad at a time.** Local multiplayer requires a game that supports multiple players on the same PC. All pads share one game allocation, video stream and account. The traced client adds a controller through the existing socket without another enqueue, start or details request.

### What the four-player limit covers

`StreamActivity.E` adds the number of acknowledged physical pads in `q50.c` to the separately tracked virtual pads in `StreamActivity.Y`. It passes that sum as `VirtualGamepadFragmentExtraCount`. With one to three players, `pl1.onViewCreated` offers another player. At four or more it shows the maximum-player message and replaces the session pairing payload with the unavailable message. The overlay in `dc1.r` changes the count indicator at the same threshold. The physical registration method `q50.a` has no corresponding count check. Four is a defensible client target. The gateway's physical-only ceiling and the number of simultaneous players a particular game accepts still require live verification.

The phone gamepad uses the in-session pairing QR. `rc.y` routes names containing `virtual` or a hyphen to `kb1.a/b`, which maintains the separate roster by service ID. Physical replies use decimal aliases. Keep phone events out of physical registration even if they arrive while a local controller is waiting. [Boosteroid phone gamepad](https://help.boosteroid.com/en/content/boosteroid-gamepad-application)

### Registration and replay

I ran the extracted `q50.a/b` methods, the state updates from `ry1.r`, the `j70.n/m` packet writers and the APK's Gson models with synthetic input devices, a recording socket and simulated gateway replies. Each device attempted registration twice before acknowledgement. Four requests went out. Replies arrived in reverse order. Then every device pressed button 0 and sent the same half-stick value twice. Each emitted its own press and one axis update. The numbers below are fixture values.

| Local alias | Reply order | Assigned ID | Button and axis packets |
|---|---|---|---|
| `"17"` | Fourth | 7 | Both carry ID 7 |
| `"38"` | Third | 19 | Both carry ID 19 |
| `"51"` | Second | 3 | Both carry ID 3 |
| `"64"` | First | 11 | Both carry ID 11 |

For each pad, send `{"type":"controller","action":"connected","name":"17","id":0}` with its unique alias. Bind a reply by the echoed `name`. Use the assigned `id` for button, axes, hat and disconnect. The ID is opaque. The replay verifies client routing and independent change detection. It does not determine the remote player's order or prove that four physical pads were admitted by a live gateway. [Mac controller assignment](macos-native-client.md) · [Sony and Microsoft mappings](steam-desktop-input.md)

### CloudNow changes and acceptance checks

A macOS harness compiled the current Swift driver and desktop input code with two `GCController.withExtendedGamepad()` devices. With both present, only the first got a handler and registration. A second connect notification left the first active. Removing it emitted disconnect for ID 7, then registration for alias `"2"`. The existing two-profile regression exercises controllers one at a time. [Current attachment and acknowledgement](../../CloudNow/Boosteroid/BoosteroidGamepad.swift) · [Playback fixtures](../../CloudNowTests/Boosteroid/BoosteroidPlaybackTests.swift)

1. Keep one controller manager per native connection and one ordered writer. Track each extended pad by object identity with a unique, increasing decimal alias. Preserve existing assignments across enumeration changes. Reserve pending slots as well as acknowledged ones. Reuse the host's slot and handler restoration patterns. [GFN controller slots](../../CloudNow/Streaming/InputSender.swift) · [Xbox controller slots](../../CloudNow/Xbox/XboxCloudInputDriver.swift)
2. Keep the assigned ID, `BoosteroidPadState`, held-button suppression, chord, delayed tap, touch handlers, previous queue and gesture settings per device. Bind each live alias once and reject unknown aliases, stale connections, zero IDs and IDs already in use. Re-register attached pads when the native socket changes. Avoid deriving a service ID from the local player index.
3. Use a single desktop pointer and keyboard owner. Keep Start and Select on the same device for a menu chord. Neutralize every assigned pad on overlay entry, cancel delayed edges and suppress held inputs across transitions. On unplug, release only the departing device's inputs and restore its handlers. Leave other players' IDs and held inputs intact. [Desktop input](../../CloudNow/Boosteroid/BoosteroidDesktopInput.swift)
4. On shutdown, snapshot all assignments before removal and emit one balanced release sequence and disconnect per assigned ID. Android's `StreamActivity.m` deletes entries while iterating forward over the shrinking map, which can skip devices. Exercise four pads against CloudNow's 512-batch queue and 500 ms shutdown deadline, including a stalled writer. [Native transport](../../CloudNow/Boosteroid/BoosteroidNativeTransport.swift)
5. Test reversed replies, simultaneous identical presses, opposing stick directions, unplug before acknowledgement, reconnect with a late old reply, a fifth pad, and controller removal during a delayed tap. Verify two players independently join and move in a local multiplayer title, then repeat with four in a compatible title before advertising a maximum. On Apple TV, unset Buddy Controller for independent players. Connect pads before Play and exercise each as the session starts. [Apple TV controller settings](https://support.apple.com/en-ph/guide/tv/atvbc9f8f810/tvos) · [Boosteroid connection guidance](https://help.boosteroid.com/en/content/how-to-connect-a-gamepad-correctly)

## Message and mapping contract

| Physical event | Build 20609 behavior |
|---|---|
| Face buttons, shoulders, stick clicks | The standard layout maps Android keycodes 96/97/99/100 to A/B/X/Y → button 0/1/2/3, 102/103 to shoulders → 4/5 and 106/107 to stick clicks → 8/9. `j70.n` sends `{"type":"controller","action":"button","id":7,"button":0,"value":1}` for a synthetic press on assigned pad 7. Release uses value 0. |
| Back and Start | Standard keycodes 109 and 108 map to buttons 6 and 7. Android Back (4) also maps to 6 on API 30 in the gameplay branch. Per-device flags recognize the two-button overlay gesture. A single-key release can send a press and schedule its release 60 ms later through `p50`. That runnable looks up the assigned ID when it fires. Cancel delayed edges on overlay, disconnect or lease change in CloudNow. |
| Sticks | `q50.b` reads X/Y/Z/RZ (Android axes 0/1/11/14) into wire axes 0/1/3/4. It computes `Math.round(sample × 32767)` and compares each integer with its own cached value. The difference must exceed 1000. Exactly 1000 is suppressed. There is no radial deadzone in this writer. |
| Analog triggers | `StreamActivity.z` normally reads LTRIGGER/RTRIGGER (17/18), quantizes each as `round(sample × 65534) − 32767`, and sends changed values to wire axes 2/5. Rest, half and full are −32767, 0 and 32767. The initial sentinels allow a first rest report on each axis. `j70.m` produces `{"type":"controller","action":"axes","id":7,"axes":2,"value":0}` at half press. |
| Digital trigger events | The per-layout key mapper returns internal codes 108/109 for the two digital trigger keys. `StreamActivity.n` translates them into axes 2/5 at +32767 on press and −32767 on release. These are internal mapper codes. The standard *raw* Android 108/109 keys are Start/Select. A device exposing both key and motion paths merits a duplicate-event test. |
| D-pad | `StreamActivity.z` reads hat X/Y (15/16). Up/right/down/left contribute 1/2/4/8, diagonals 3/6/12/9 and neutral 0. It sends changed hats under action `pad`, for example `{"type":"controller","action":"pad","id":7,"hat":3}`. |
| Guide/mode key | The layout includes raw 110 mapped to 110. A special vendor 7514 press opens the local overlay. Other recognized nonnegative codes can reach the general button writer, including 110. Establish Apple system-gesture ownership and service handling before adding Guide to the baseline. |

Each gameplay writer checks for a nonzero assigned ID. A shared counter can add epoch milliseconds in `time` on the twentieth counted event. `sc.h` tests the open flag and invokes the WebSocket text sender. Incoming timing echoes in `rc` support RTT statistics. They do not acknowledge every edge or measure visible game response.

## What changed in trigger capture

`q50.l` caches one of four named layouts per Android device. The lookup in `q50.c` maps raw keys into semantic roles using these tables. The last three columns are digital trigger keys and Mode.

| Layout | Raw A/B/X/Y | LB/RB | Back/Start | L3/R3 | LT/RT/Mode |
|---|---|---|---|---|---|
| STANDARD | 96/97/99/100 | 102/103 | 109/108 | 106/107 | 104/105/110 |
| PS_LEGACY | 97/98/96/99 | 100/101 | 104/105 | 109/108 | 102/103/110 |
| PS_LEGACY_FIRE | 96/97/99/98 | 100/101 | 104/105 | 109/108 | 102/103/110 |
| PS4_FIRE_LEGACY | 96/97/99/100 | 102/103 | 4/82 | 106/107 | 104/105/110 |

The selector considers Sony vendor 1356, products 1476/2508 or 3302, Android SDK level, Fire-style `aft` model/device names, Shield model and the presence of both motion ranges 17/18. In particular, product 3302 on SDK ≤30 without both ranges and outside Shield can take a legacy layout. For that product in the two applicable legacy layouts, `q50.m` suppresses analog-trigger processing in `StreamActivity.z`. Digital key edges can still drive the trigger axes.

In the gameplay motion path the alternate source is BRAKE/GAS (23/22). It is selected for Microsoft vendor 1118, for the Google vendor 6353 on API ≥29, and on API <29 for devices outside the recognized older Sony pair unless the 3302 device exposes both trigger ranges. The menu uses its own source-selection checks. These tests describe Android driver normalization. In CloudNow, sample named GameController triggers once, reconcile any digital-only profiles, and quantize to the service range at the wire boundary. Keep Apple Y-axis polarity and trigger independence as physical-device checks.

## Overlay, feedback and Apple TV verification

`StreamActivity.w` combines overlay, keyboard and modal state. When visible, `n` can click the focused Android control, go back, open the keyboard or produce a mouse click. The ordinary gameplay motion branch requires `w() == false`. The separate activity overlay branch can call `q50.b` with the left-stick send flag disabled. Its right-stick writer still runs on that path. CloudNow should give the overlay exclusive input ownership, neutralize held controls at entry, and verify that moving either stick or releasing a trigger inside the overlay leaves no held gameplay state.

**Rumble changes in this build.** The `rc` WebSocket handler deserializes controller ID plus left/right integers. Its smali checks `indexOfValue(id) > 0`, fetches the Android key and reads both values, then exits that branch. There is no actuator call there. The older TV build's duration conversion and the Mac app’s haptic path cannot establish 20609 physical feedback. Keep haptics capability unconfirmed and wait for an observed device effect and known units before mapping to CloudNow. [CloudNow haptics](../../CloudNow/Streaming/ControllerHaptics.swift)

For host implementation, reuse handler ownership, slot cleanup and system-gesture restoration from the Xbox capture code. Tap the GameController values before the existing GFN mask, idle filtering and 8-bit trigger conversion. Run deterministic registration and packet tests for half-trigger, independent trigger rest, digital-only triggers, ±1000/1001 stick delta, hat neutral, a quick face-button tap and a single Menu click versus both buttons. Then test Xbox and Sony pads on an Apple TV in a controller-dependent game. Include a delayed registration after unplug, a pending 60 ms release after switching providers, return to neutral across overlays and local navigation after playback ends. No physical playback or input session was run for this trace. [Xbox capture and restoration](../../CloudNow/Xbox/XboxCloudInputDriver.swift) · [GFN capture and conversion](../../CloudNow/Streaming/InputSender.swift) · [Navigation ownership](../../CloudNow/UI/UIControllerNavigationCoordinator.swift)
