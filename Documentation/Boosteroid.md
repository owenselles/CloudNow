# Boosteroid on Apple TV

Boosteroid is selectable in Debug and Release builds. The Release build supports manual testing on Apple TV, from phone QR sign-in through session teardown. Live gameplay and delivered quality are pending manual verification.

## From the chooser to a game

Choose **Boosteroid** and scan the TV’s QR code with a phone. Complete sign-in on Boosteroid. **New Code** replaces the current challenge and **Cancel** stops polling and returns to the service chooser. Once CloudNow verifies the account and saves its access and refresh credentials in the device’s Boosteroid Keychain record, **Library** shows the installed games for that account.

On return, CloudNow uses the saved access token to check the account with Boosteroid. A rejected access token or a record from an older build triggers renewal. If the service rotates the credentials, CloudNow keeps the replacement in the Keychain while it verifies the same account. An interrupted profile check can resume after relaunch. Boosteroid’s account-session list tracks the device login separately from these credential checks and from running game sessions. A sign-in failure shows the failing step and, when available, the HTTP status.

Search or refresh the library, select a game, connect an extended controller, and choose **Play**. The service menu and **Settings** both support provider switching. Returning to Boosteroid restores its saved account. **Sign Out** applies to that account.

## What the player requests

| Mode | Availability |
|---|---|
| 1080p AVC | Default for a new session |
| 1440p60 SDR or 2160p60 SDR | Requires a display mode with sufficient dimensions, at least 60 Hz display capability and hardware HEVC decoding |

Choose **Settings → Stream Quality → Resolution** to set the session ceiling for Boosteroid games. CloudNow saves the choice and uses 1080p if the current output cannot support it. The pause menu can request a lower size and restore the ceiling. Statistics show decoded dimensions and renderer frame rate when measurements are available. Standard statistics can also show the negotiated codec and decoded stereo Opus sample rate. On the simulator, generated AVC and HEVC pictures reached 3840 × 2160 and generated Opus decoded to 48 kHz stereo. Sustained 2160p60 delivery and audible output require a live device run.

The player uses the TV queue and token-only V2 start, a native WebSocket for control and gamepad events, and separate UDP flows for video and audio. Gameplay input begins when the server assigns the controller an ID. The shared CloudNow player surface presents decoded frames, and the pause overlay takes ownership of local navigation.

While connecting, CloudNow displays save-loading progress when the gateway supplies it. Each percentage increase renews the 30-second wait for video. If loading stalls, the existing session remains available for recovery.

## Playback timing

Native video has no verified source clock. CloudNow estimates its cadence from the median of the last five picture arrival intervals and limits extra delay to one 60 Hz frame. A dropped picture leaves audio running independently at 48 kHz.

For short audio gaps, CloudNow uses the RTP sample clock when available. Grouped audio uses redundant packets first and estimates missing durations from nearby Opus packets. A gap longer than seven missing packets disables historical concealment. The 200 ms audio queue counts PCM waiting for the player to render. HDMI or Bluetooth output latency is measured separately.

For device testing, enable **Standard** statistics and filter the device debug log for `BoosteroidAudio`. The two frame counts for packet size and concealment use 48 samples per millisecond. The log also shows recovered and rejected packets, queue depth, overflow count, time from scheduling to render completion, output latency and peak handoff time to the main actor. These measurements help diagnose stalls. Confirm audible sync separately with a simultaneous flash and click before and after a route change.

### Video recovery and latency testing

CloudNow uses parity first. If a gap remains, it asks for up to 32 missing packet numbers once per blocked window. At eight groups ahead or 100 ms of waiting it drops the backlog and requests a keyframe. The request budget accounts for the most recent echoed round trip, with a 20 ms estimate until an echo arrives. CloudNow limits keyframe requests to one per 400 ms. Ten consecutive one-second samples without decoded pictures during play lead to recovery. **Rejoin Session** checks the recorded VM before reconnecting.

Once video starts, CloudNow reports received payload bitrate, packet and frame loss, and received and decoded picture counts about once a second. The bitrate limit stays automatic. In **Standard** statistics, filter the device debug log for `BoosteroidVideo` to compare these measurements with displayed FPS, peak receive gaps, processing time, blocked time, control queue age and echoed round trip. A recovered group can have arrived through parity, reordering or retransmission.

For device comparisons, add one launch argument at a time in Xcode. Remove it to restore the default.

- `-boosteroid.disableReceptionReports YES` suppresses bitrate reports and their RTT samples.
- `-boosteroid.experimental.videoReadAhead YES` lets the video socket keep receiving during decode, retaining at most 360 datagrams and skipping backlog aged 100 ms or more.
- `-boosteroid.experimental.udpPointer YES` duplicates touchpad motion over associated video UDP with the same command ID. Check for doubled movement before enabling this routinely. Controller axes, clicks and button releases still use the control socket.

Compare the same sequence on Ethernet and Wi-Fi with packet loss and jitter. Check that the gateway returns requested packets, that pointer distance stays unchanged and that button releases still register under load. Measure input to picture with a camera. The gateway’s response to feedback and the effect on physical Apple TV latency still need verification.

## Local multiplayer

Choose a game that supports local multiplayer on one PC. Pair each controller separately with Apple TV and use the game's own controls to join. CloudNow registers up to four extended controllers on the same stream. A fifth waits until a slot opens. The gateway assigns each controller an ID, and the game determines player order and how many players can join. Four-controller routing has been tested with simulated devices. Live multiplayer on Apple TV still needs verification.

Any player can open the pause menu using both menu buttons on their own controller. This releases all players' game inputs. After closing the menu, release held buttons and center the sticks before resuming. In **Keyboard & Mouse** mode, the first registered controller with a server ID controls the pointer and keyboard. If it disconnects, the next registered controller with an ID takes over.

### Controller rumble

In Boosteroid **Settings → Controller**, turn **Controller Rumble** on or off and choose **Rumble Power** from 25% to 100%. The default is on at 100%. These settings apply to the next Boosteroid connection. Rumble requires a compatible controller and a game that sends feedback.

CloudNow routes feedback to the controller assigned by the gateway. Each update refreshes a 300 ms pulse, with separate left and right motor strengths. Pausing, switching to desktop controls, or ending the stream stops all pulses. Disconnecting a controller stops its own pulse. Simulator tests cover message routing and timing. Physical strength and motor mapping still need verification on Apple TV.

## Using a desktop launcher

If Steam opens on its desktop screen, press Back on the Siri Remote or Share + Options on a DualShock 4. Choose **Keyboard & Mouse**. Move the cursor with the right stick and press R3 to click. On a DualShock 4 or DualSense you can also slide a finger on the touchpad and press the pad to click or drag. The gateway controls cursor visibility.

Open Steam’s upper-right Big Picture button with the pointer, or select a text field and press Triangle (Y). In desktop mode, **Type with Apple TV Keyboard** shows the shortcut symbol supplied by tvOS for the active controller. Steam may show Xbox button prompts when you use a DualShock. Choose **Send** to type the reviewed text into the focused remote field. CloudNow maps it to a US keyboard. Open the keyboard with an empty draft to send Backspace or Return separately. Choose **Controller** in the pause menu to return the stick and R3 to the game.

## Ending a session

**Cancel** withdraws a queued launch. During playback, open the pause menu and choose **End Session**. CloudNow checks for a matching terminal session and zero active sessions before releasing a known allocation. If cleanup is pending, **Library** or the remote’s Back button returns to the games. Select **Session cleanup pending** in the library to reopen the existing player. **Rejoin Session** connects to the recorded game on the same VM. If the start reply was lost and Boosteroid reports a live session for that game, CloudNow asks whether to use it. The session may be open on another device. Confirm Rejoin or End to act on the identified session. CloudNow checks that the same session is still live before proceeding. **End Session** checks and ends the outstanding allocation. For a restored queue, **Cancel this account’s Boosteroid queue entry** explicitly withdraws the current account-wide entry after confirmation. The TV shows which launch or cleanup step failed, including an HTTP status or service code when available.

Pressing Home on the recovery screen keeps the game available for Rejoin. During Rejoin, **Cancel** or Back returns to recovery and keeps the game running. **End & Switch** closes the recorded game and waits for Boosteroid to confirm release before switching services. If you lose access to the account, choose another service from the sign-in screen. CloudNow remembers that choice and retains the Boosteroid recovery record. If contact with the queue is lost, cancelling requires confirmation because it withdraws the account’s current queue entry, which another device may be using.

When Boosteroid asks **Are you still playing?**, choose **Keep Playing** before the countdown expires to send a reply. Back dismisses the question.

While **Checking session status…** is on screen, **Library** or the remote’s Back button returns to your games. The same cleanup continues in the background. Its library entry clears when CloudNow confirms End. If the check times out, reopen the entry and choose **End Session** to retry. If the native connection is gone, an explicit End can use the session finish endpoint after Boosteroid identifies the same live game and VM. CloudNow keeps the entry until it can confirm release. The status line identifies the step that timed out. Rejoin is available when CloudNow has a recoverable game and the original start has settled.

If Boosteroid rejects a start, CloudNow withdraws the admitted queue entry. If the start response was lost before CloudNow received a session ID, End checks the account’s session history. After a minute, an empty or ended history together with two checks showing no live game and zero active sessions can clear the pending start. For older records, the minute starts when CloudNow first opens recovery after the update. The account keeps its recovery record across restarts until CloudNow can confirm the outcome.

A tester on Apple TV 4K (3rd generation) confirmed QR sign-in, gameplay with sound at the 1080p setting, provider switching with the same account, recovery End confirmed in Boosteroid, and 2160p at 60 FPS on their display. The verification record includes the separate simulator codec and audio results. [Fixture results and physical validation](../docs/boosteroid-integration/validation.md)
