# Operating Steam’s desktop launcher with a DualShock 4

The supplied Android TV app can operate the remote desktop even when Steam opens outside Big Picture. Its stream controls provide a right-stick cursor, a mouse click and an on-screen keyboard. CloudNow now offers a corresponding Keyboard & Mouse mode in its Boosteroid pause menu. The physical Steam validation below remains open.

## Controls the Android TV build actually exposes

| Action | Standard DualShock 4 mapping in build 20609 |
|---|---|
| Open Boosteroid stream controls | Press **Share + Options** together. Android detects the logical Select + Start pair. TV firmware can intercept a system button. |
| Enable the remote cursor | Focus **Show cursor** in the lower-left controls area and select it with **Cross**. The accompanying label says “If cursor available.” A gateway change clears the checkbox. |
| Point and click | Move the **right stick**. In the stream controls, press and release **R3** (push the right stick inward) for a left mouse click. Ordinary gameplay maps R3 to controller button 9. |
| Type in Steam | In the stream controls, **Triangle** or the keyboard icon opens Boosteroid’s on-screen keyboard. The generic hints show Y/B; the Sony layout substitutes Triangle/Circle. **Circle** backs out of the controls. A physical keyboard and mouse are also supported by the official Android TV app. |
| Enter Steam Big Picture | Once the Steam desktop is interactive, select Steam’s **Enter Big Picture Mode** button in the upper-right corner. Valve also documents a Home shortcut, but PS/Home delivery through the TV OS and CloudNow has not been established. |

The primary anchors are `tv_fragment_stream_controls.xml`, `dc1.onViewCreated/r/u`, `sb1`, `q50.b`, `ry1.r`, `StreamActivity.n/z` in smali, and `AspectFrameLayout.a`. Boosteroid’s help also describes its overlay cursor switch and Android TV keyboard/mouse support. [Boosteroid TV controls](https://help.boosteroid.com/en/content/tv-applications) · [Valve’s Big Picture controls](https://help.steampowered.com/en/faqs/view/3725-76D3-3F31-FB63)

**Steam startup mode.** The selected title’s numeric app ID goes to enqueue, the admission token goes to V2 start, and the session ID goes to details. Android sends TV/native flags when opening the media gateway. The inspected paths carry no Big Picture request or Steam launch arguments. The Steam-specific prelaunch branch in `ob` selects the account reminder for platform ID 6. Desktop Steam in a session is consistent with this flow. The server-side launcher configuration and the mode used for an individual title remain unverified. [Selected-game launch trace](selected-game-session.md)

## Recognition of the physical pad and its touch surface

- Android’s `q50` recognizes Sony vendor `054c` and DS4 product IDs `05c4` and `09cc` for local mapping. Registration on the native socket uses a decimal device alias and initial ID zero. The gateway replies with the assigned ID for normalized buttons, axes and hat. Boosteroid documents that its service presents controllers as an **Xbox 360 gamepad**. Xbox-style prompts are consistent with a correctly paired DS4. The exact name shown in an individual Steam session still needs a physical check. [Boosteroid supported controllers](https://help.boosteroid.com/en/content/supported-controllers-gamepads)
- Sliding a finger, mechanically pressing the pad and clicking R3 are three distinct inputs. The Android build’s gameplay path has no dedicated DS4 touch-contact translator. Its mouse-motion path accepts mouse or relative-mouse sources. Android’s generic DS4 layout can emit `BUTTON_1` for the pad click, which the app’s gamepad mapping does not assign. Other driver versions expose the touch surface as a separate input device. Only a device reporting compatible mouse events can use that independent pointer path. The “Touchpad” loading tip is a zoom hint hidden on TV/Leanback. [Android DS4 key mapping](https://android.googlesource.com/platform/frameworks/base/+/master/data/keyboards/Vendor_054c_Product_09cc.kl) · [Android separate-device layout](https://android.googlesource.com/platform/frameworks/base/+/92114886bdce/data/keyboards/Vendor_054c_Product_05c4_Version_8000.kl)

## Native input contract and CloudNow handoff

### DualShock and Xbox registration compared

**Both physical families use the same gateway registration.** I ran the decompiled `q50.a(int)` registration method and the APK’s `Controller` model with default Gson, substituting synthetic Android input devices and a recording socket. A Sony `054c:09cc` DS4 and a Microsoft `045e:0b13` pad with the same synthetic Android device ID of 17 each emitted:

```json
{"type":"controller","action":"connected","name":"17","id":0}
```

Changing the Android device ID to 38 changed only `name` to `"38"`. The field named `type` identifies the message category. The gateway assigns its own numeric `id` and echoes the client alias. After the acknowledgement, both controllers send normalized buttons, axes and hat values under the assigned ID. For example, Cross and Xbox A both produce logical button 0, with press 1 and release 0. The physical-pad registration and input models carry no USB VID/PID, Bluetooth name, Sony/Xbox family field or HID descriptor.

| Where identification occurs | What uses it |
|---|---|
| Local input and hints | `q50.g/l` checks DS4 products `05c4/09cc` under vendor `054c`. The Microsoft checks include vendor `045e` and products `0b13/0b22` for particular axis handling. After an ACK, `ry1.r` looks the echoed alias up on the TV, checks Sony locally and sets the UI flag. `dc1.r` draws Triangle/Circle for Sony and Y/B otherwise. Y/B is also the fallback for other pads. |
| Diagnostics and HTTP headers | The layout diagnostic includes the local name and VID/PID; its sink here is `fy1.r → android.util.Log.i`. HTTP `Device-Info` comes from `w3.a` and describes the Android host and its hardware. Neither path adds controller-family fields to registration. |
| Remote game | Boosteroid documents an Xbox 360-compatible controller for supported physical pads. Seeing Xbox prompts on Steam with a DS4 is expected. Sony glyphs in the TV overlay establish local recognition. [Boosteroid supported controllers](https://help.boosteroid.com/en/content/supported-controllers-gamepads) |

**CloudNow implication.** Its decimal alias, initial zero ID and assignment on acknowledgement match the Android contract. Keep physical-family detection on the Apple TV for local glyphs and optional touchpad input. Substituting a product name for the alias would break the echoed-name lookup in the traced Android physical-pad path. The CloudNow simulator regression used two synthetic extended-gamepad profiles with Cross/Triangle and A/Y labels. Both emitted exactly the four registration fields with alias "1" and ID 0. A wrong alias produced no button event or hint. The matching ACK assigned ID 7, and both profiles sent button 0 down and up under that ID. Separately, the local keyboard shortcut used the mapped Triangle or Y symbol, updated on a tvOS remapping notification and cleared on teardown. A physical DS4/Xbox comparison in Steam remains unverified. [CloudNow registration](../../CloudNow/Boosteroid/BoosteroidGamepad.swift)

### Desktop input messages

| Interaction | Evidence from Android | CloudNow verification |
|---|---|---|
| Enable or disable cursor control | `s82.h` sends `{"type":"controller","action":"cursor","control":true}` or `false`. When enabled the right stick continues to send controller axes 3/4 on the assigned ID. | Keyboard & Mouse requests cursor control. Right-stick axes 3/4 use the current assigned controller ID. Relative mouse movement comes from a separate touchpad gesture. |
| Make the cursor visible | Incoming `cursor/state` carries top-level `isVisible`, `name`, `resource`. The client can cache/resolve a cursor resource and send `cursor/missed` for a missing name. If the server reports visible, controller cursor is enabled and the physical-pointer path is inactive, `s82.l` sends `{"type":"controller","action":"cursor","draw":true}`. | Keep registration, cursor enablement and server visibility separate. Turning the option on cannot establish that the remote cursor is visible. Handle hidden state and invalidate stale cursor state across gateway changes. Verify a single visible pointer on physical hardware. |
| Click and enter text | Context-sensitive R3 emits `mouse/button` with top-level `btn:0` and `isPressed:true` then `false`. Android opens its keyboard with `keyboard/connected` and emits `keyboard/button` edges. | R3 clicks in desktop mode and sends controller button 9 in gameplay. Opening the menu releases held input. Apple TV text entry sends a bounded batch of native key edges through the socket writer. Backspace and Return are explicit actions. |
| Optional Apple touchpad pointer | tvOS exposes DS4 primary/secondary touch axes and a separate mechanical click via `GCDualShockGamepad`. CloudNow’s existing GFN input path already reads primary contact and click. | The Apple input drivers share the touchpad profile lookup. Boosteroid sends relative mouse move/button packets. Verify Y orientation, aspect/coordinate scaling, touch lift and recontact, click-and-drag, and balanced release. Keep this independent of the Android-style right-stick cursor so one gesture drives one pointer. [Apple DualShock profile](https://developer.apple.com/documentation/gamecontroller/gcdualshockgamepad) · [Existing capture](../../CloudNow/Streaming/InputSender.swift) |

[Current Boosteroid gamepad](../../CloudNow/Boosteroid/BoosteroidGamepad.swift) · [Native transport](../../CloudNow/Boosteroid/BoosteroidNativeTransport.swift) · [Boosteroid player view](../../CloudNow/UI/BoosteroidPlayerView.swift) · [Keyboard and pointer wire fields](api-wire-models.md)

**Verification performed.** An offline Gson probe compiled the build’s decompiled `CursorControl`, `CursorDraw` and `MouseBtnPacket` classes and reproduced the enable, draw and left-button down/up payloads above. A Swift SDK typecheck confirmed both DS4 touch contacts and the mechanical click are available at CloudNow’s tvOS deployment target. Neither check exercised a paired controller or live Steam session.

**Physical acceptance.** Open a Steam title that reaches the desktop launcher. Check the controller ACK and one working gameplay button separately from pointer visibility. Open the overlay, enable the cursor, move it with the right stick, click a specific Steam control, type into a field and enter Big Picture. Return to gameplay and verify the same stick and R3 regain their game functions with no stuck click. Exercise DS4 touch motion and click separately, then reconnect and check that the old cursor state and button presses are gone.
