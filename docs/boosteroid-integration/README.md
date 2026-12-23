# Add Boosteroid to CloudNow

Build Boosteroid as the third service in the existing CloudNow app. A player chooses Boosteroid, scans a QR code with a phone, signs in on Boosteroid, opens their installed games, and plays through CloudNow's native player. The app keeps each service signed in independently. The first implementation milestone is **chooser → QR → installed library → switch away and back**. This exercises the real app, account and storage boundaries before a launch can allocate a VM.

Playback follows the **Android TV native route**. After an authorized game launch, the TV client opens the service’s native control WebSocket, receives media on separate UDP flows, and sends gamepad events over that WebSocket. CloudNow supplies the player shell, input capture and presentation infrastructure. The first playback milestone is one moving H.264 frame, audible Opus audio and one acknowledged controller performing an in-game action on the same allocation. Physical Apple TV and live-account results are pending.

```mermaid
flowchart LR
    A["TV start and session details"] --> B["Native control WebSocket"]
    B -->|"Session settings and media key"| C["Boosteroid playback adapter"]
    V["Video UDP"] --> C
    S["Audio UDP"] --> C
    C -->|"Reassembled H.264"| D["VideoToolbox → CloudNow renderer"]
    C -->|"Decoded Opus PCM"| E["CloudNow audio playout"]
    G["CloudNow controller capture"] --> F["Boosteroid gamepad encoder"]
    B -->|"Assigned pad ID and feedback"| F
    F -->|"Buttons, axes and D-pad"| B
```

## Implementation references

| Question | Where to start |
|---|---|
| Which CloudNow files own selection, presentation, persistence, reset and tests? | [Host code and reuse map](cloudnow-reuse.md) |
| What endpoints and wire schemas does Android TV build 20609 use, and which Swift behaviors need checking? | [API contract and implementation checks](api-contract.md) · [HTTP endpoints](api-http-endpoints.md) · [Wire models](api-wire-models.md) |
| How does Play bind a particular store edition, resume the same game and recover when the connection drops? | [Selected-game launch and session continuity](selected-game-session.md) |
| What does Cancel, socket close or End actually do, and when can CloudNow clear the session? | [Session lifecycle and cleanup evidence](session-cleanup.md) |
| How does a DualShock operate Steam when its desktop launcher opens? | [Steam desktop, controller cursor and touchpad](steam-desktop-input.md) |
| What must the QR, account, catalog and allocation clients send, receive and retain? | [Account, library and session contracts](account-library-session.md) |
| Where can Install & Play cards get Steam covers, and how should tvOS cache them? | [Steam cover art research](steam-cover-art.md) |
| What should players see when sign-in, loading, queuing or playback fails, and which actions are safe? | [Error messages and recovery on Apple TV](error-presentation.md) |
| Which TV build and native allocation branches were verified? | [2.6.9 package, queue and playback trace](android-tv-2.6.9.md) |
| How do Mac and Android TV reduce latency and recover packet loss? | [Client comparison, CloudNow packet replay and priorities](streaming-latency.md) |
| Who selects the game server, and how are gateways ranked? | [Location policy, native gateway algorithms and offline CloudNow tests](server-selection.md) |
| Which settings can a client negotiate at launch or change during play? | [Mac session negotiation, wire examples and TV compatibility](session-negotiation.md) |
| Should Apple TV use protocol 3 or 5, and how can we validate the choice? | [Audio framing, video presentation and the tvOS comparison](protocol-validation.md) |
| Which resolution, codec, HDR and bitrate settings reach the decoder? | [2.6.9 native video negotiation](android-tv-2.6.9-video.md) |
| Which audio packets feed playout and how are missing frames handled? | [2.6.9 native audio](android-tv-2.6.9-audio.md) |
| How do physical gamepads reach the assigned service ID? | [2.6.9 capture and messaging](android-tv-2.6.9-input.md) |
| How many players can share one stream and how should their inputs be routed? | [Multiple controllers, the four-player pairing limit and CloudNow checks](android-tv-2.6.9-input.md#multiple-players-on-one-stream) |
| Where is the older fixed-mode client documented? | [1.2.9 playback and input](android-tv-playback-input.md) |
| What does the Apple Silicon client establish about 4K, stereo and native controller delivery? | [Mac binary evidence and TV inspection priorities](macos-native-client.md) |
| Which CloudNow media and input components can receive this traffic? | [Native playback and input integration map](cloudnow-native-playback.md) |
| What did the standalone Swift prototype implement? | [CloudStroid WebRTC comparison](streaming-input.md) |
| Which observations permit the feature to ship? | [Verification and release decisions](validation.md) |
| Where did the endpoint inventory and desktop behavior come from? | Historical OpenStroid audit (local research file `docs/boosteroid-openstroid-api-audit.md`) |

The host baseline is CloudNow commit `15d882a` and its current project settings. The sibling CloudStroid directory is a local prototype snapshot. Its Swift source takes precedence over its project notes where they differ. OpenStroid at `d8ed7b7` has acquired direct QR login since the referenced audit. The desktop companion and token import proposed in the earlier chat have no role in this feature. Android TV 2.6.9 (20609) supplies the native allocation and playback reference. Reuse the prototype’s QR and V2 queue work where the native TV contracts agree. Its WebRTC gateway remains comparison material. [CloudStroid sources](../../../CloudStroid/CloudStroid) · [OpenStroid QR implementation](../../../OpenStroid/server/lib/qrLogin.ts)

Start with **1080p AVC and 48 kHz stereo**. The same native route supports requests for 1440p and 2160p. **2160p60 SDR is the next device target**, followed by HDR on a verified decoder/display combination. [TV negotiation](android-tv-2.6.9-video.md) · [Mac UHD samples](macos-native-client.md)

## What the player gets

| Surface | First release | Expansion requiring separate evidence |
|---|---|---|
| Service selection and sign-in | Existing chooser and service menu, scan on phone, waiting state, New Code, Cancel, restore on relaunch, provider-scoped sign-out | Additional simultaneous Boosteroid accounts within one Apple TV profile |
| Browsing | Installed Library with search, refresh, artwork or placeholder, empty/offline/error states, detail and Play. Library and Settings are sufficient initial tabs. | Full Browse, install/remove, genre/platform filters, Home recommendations, favorites and recents |
| Session | One allocation per launch, eligibility and provisioning feedback, native control and UDP playback, explicit End and confirmation of upstream cleanup | Leave/Continue, automatic reconnect, region selection and adoption of sessions started on other devices |
| Input and quality | One physical controller registered with the service, buttons and analog controls, Siri Remote navigation, pause menu and measured playback quality | Independent rumble, multiple controllers, microphone, HDR, surround, additional codecs or high frame rates after verification |

The development build can exercise QR and the installed library independently. Promote Play when a physical gamepad can operate a controller-dependent title through the native input path.

## Media and controller contract for the first release

| Area | Android TV 2.6.9 evidence | CloudNow implementation decision |
|---|---|---|
| Size and codec | The native URL requests 1080p, 1440p or 2160p. The client offers AVC, HEVC or AV1 according to preferences and available decoders. The server’s reply selects the configuration. The in-session resolution control is bounded by the pre-session maximum. | Start with AVC. Model the ceiling, requested size, selected codec and actual crop separately. Exercise downshift and restore. Advertise optional codecs only when the Apple device can decode them. |
| Rate and color | The decoder hint is 60 fps. The HDR path sets BT.2020/PQ and depends on preference, decoder, display and server selection. | Measure delivered cadence and color metadata on Apple TV. Verify SDR first and validate HDR independently. |
| Bitrate | The TV can send automatic (zero) or manual 3–80 Mbit/s limits. Its network test uses separate reference values. | Start in automatic mode. Measure received bitrate independently. Test a manual ceiling before exposing the control. |
| Audio | Legacy RTP and the protocol-5 grouped receiver both feed a 48 kHz stereo Opus decoder, 960 frames/channel per full block. The grouped receiver can recover redundant entries or invoke concealment. | Select framing from the negotiated version, handle key and sequence changes, and enqueue valid returned PCM frames. Keep 24 kHz mono as an old-build fixture. |
| Gamepad capture | Four physical layouts cover button, hat and six-axis mappings, including analog and digital trigger paths. Gameplay events go over native WSS under an assigned ID. | Capture semantic values ahead of GFN/Xbox encoding. Gate sends until registration, preserve ordered edges and neutral releases, and test one physical pad first. |
| Overlay and feedback | The client has local overlay/chord handling. The incoming rumble handler reads motor values without calling an actuator. | Give the CloudNow overlay exclusive input ownership, preserve single-button actions and keep physical rumble unavailable pending a hardware test. |

Separate controls from capabilities in the Boosteroid adapter. A fixed decoder format needs no selectable quality/audio option. Leave `maximumControllerSlots` unset until verified. Use connected-device presence for launch eligibility and registration acknowledgement for in-session readiness. In the HUD, `channelLayoutLabel` currently falls through to “Stereo” for one or zero channels. Add mono and unknown handling and separate decoder output from compressed-stream metadata and the actual HDMI/Bluetooth route before publishing Boosteroid measurements. [Host capability types](../../CloudNow/Services/CloudGamingCapabilities.swift) · [HUD audio formatting](../../CloudNow/UI/StatsHUDView.swift)

## Ownership and handoffs

Keep the current app/test targets, tvOS 26.2 deployment target, and resolved LiveKitWebRTC 144.7559.10. Both projects already resolve the same package revision. Place provider code in a proposed `CloudNow/Boosteroid/` directory, with provider screens alongside the existing screens in `CloudNow/UI/`. The host project uses synchronized source folders. The GFN and Xbox runtime continues to own its RTC factory. Use the existing exclusive local playback lease for the native transport, and extend media ingress where a CloudNow component accepts only an RTC track or delegate. [Host architecture](../../Documentation/Architecture.md) · [Host RTC runtime](../../CloudNow/Streaming/CloudRTCRuntime.swift)

| Handoff | Data and owner |
|---|---|
| App → selected mode | Register a Boosteroid capability adapter, lightweight auth manager and lazy production dependencies in both Debug and Release. Construct catalog, allocation and playback clients on demand. Use one availability decision for chooser, menu, Settings and restored selections. |
| QR → account | Boosteroid owns the TV login protocol and typed credential. Use a separate Keychain record through CloudNow's persistence actor and reset generation. Publish authenticated state after a current attempt has a validated account identity and a successful save. |
| Account → library | Pass a scoped provider/account identity to the library model. Keep integer application IDs for service calls. Present normalized, bounded card/detail values and key artwork/activity by the appropriate scope. |
| Library → launch | Pass the numeric application ID and current account to a single attempt. Reserve before enqueue, process queue admission or a service-directed legacy launch, start once and fetch TV details. Bind the VM ID to the server lease. Keep the service-provided native query and session key transient. |
| Launch → player | Hand off the owned session, gateway and opaque query. Use the existing local-peer lease to arbitrate native playback. The Boosteroid adapter opens the native control socket, processes endpoint/key updates, starts both UDP receivers, and binds gamepads to server-assigned IDs. |
| Player → host | Deliver decoded video to a shared pixel-buffer presentation path and decoded PCM to an audio sink under CloudNow’s playback/route policy. Reuse frame pacing, focus and pause UI, controller capture patterns, haptics output and HUD. Fence callbacks by lease and attempt. These sinks need explicit integration because current media ingress is RTC-bound. |
| End → next provider | The Boosteroid action reconciles the upstream allocation. The shared coordinator releases ownership on a confirmed result. An ambiguous result keeps the lease and offers retry/check status. Switching accounts or clearing data must preserve a way to resolve an outstanding allocation before deleting the credentials it needs. |

## Work order

Each row is a reviewable change with an observable exit condition. Names for new types in the references are proposals. The shared abstractions named above already exist.

| Step | Dependencies | Implementation and exit condition |
|---|---|---|
| 0. Establish evidence | Android source and current host | Baseline GFN/Xbox and the QR/library fixture. Build a native TV launch/control probe in a development build for an authorized account. Record whether TV start/details grants a native session, the sockets deliver media, controller registration returns an ID and End releases the allocation. A service refusal or unavailable UDP path is a distinct result. |
| 1. Add the provider boundary | Host map | Add the stable `boosteroid` raw value, name, icon, availability and fixture route. Cover every provider switch and two-provider default, including reset error handling. Instantiate the Boosteroid runtime lazily. A fresh install, a pre-selector GFN install and saved selections each take the expected path. Selecting an existing service produces zero Boosteroid requests. |
| 2. Implement QR and credential ownership | Step 1 | Port the QR request and parsing into injectable clients. Reuse the shared QR image and supply QR-only instructions. Own one cancellable poll per visible attempt. Validate the user, save atomically, coalesce refresh, rotate credentials, and isolate profile/reset generations. A late QR response after Cancel, New Code, sign-out or switch has no effect. |
| 3. Ship the internal account/library slice | Step 2 | Add the Boosteroid Library and Settings to the tab shell. Fetch installed applications and optional details through the host transport. Provide search, retry and refresh. If caching, publish only validated snapshots for the active account and distinguish empty from failed. A fixture UI test switches to another service and back, retaining sign-in and showing only that account's games. Play stays unavailable until the allocation and player work is integrated. |
| 4. Own TV allocation, cancellation and End | Steps 1–3 | Implement the native V2 queue, dequeue, token-only V2 start and TV details lookup. Handle an existing session and the explicit 340006 legacy branch separately. Bind and reconcile a single attempt on lost responses, Cancel, or End. Cover cancellation before any media endpoint arrives. |
| 5a. Deliver native video | Step 4 for device runs, synthetic fixtures can start earlier | Implement UDP association, repair and keyframe recovery, then feed complete H.264 access units to VideoToolbox and CloudNow’s renderer. Verify visible crop, format changes, missing color metadata and measured presentation cadence. Track requested dimensions and the provider rate hint independently from delivered output. Exercise the renderer with generated UHD samples, then verify a TV 2160p60 session as a separately selectable mode. |
| 5b. Deliver game audio | Step 4 for device runs, parallel to 5a | Implement negotiated RTP and grouped audio, bounded redundant-frame recovery and packet-loss concealment. Decode to 48 kHz stereo and enqueue the returned frame count. Test short blocks, sequence reset, decoder errors, underrun and a route change. Confirm a new GFN/Xbox session takes over playout cleanly. |
| 6a. Capture and register physical pads | Step 4 for live registration | Take ownership of an extended pad’s handlers for the current attempt. Map a connection-local decimal alias to the service ID on acknowledgement. Gate events until registered. On detach, cancel pending work and restore previous handlers, gesture claims and player index. Verify hot-plug, reconnect and stale acknowledgements before enabling gameplay. |
| 6b. Encode, arbitrate and prove gameplay | 6a, 5a and 5b for end-to-end proof | Send numeric button edges, six signed axes and D-pad hats on ordered native WSS. Keep terminal neutral values even when suppressing small motion deltas. Give the pause chord one owner. Test rapid taps, independent triggers, diagonal hats and an overlay while controls are held. Confirm actual analog gameplay on a physical controller-dependent title. |
| 7. Harden switching, reset and recovery | Steps 1–6 | Exercise every ordered pair of the three services. Cover pending allocation, in-game, background/foreground, failed termination, failed credential removal and process relaunch. A switch cancels inactive work while retaining accounts. Old work cannot write data into a cleared account or attach a stale receiver to a new launch. |
| 8. Enable and document the release | Steps 0–7 | Run the full shared test plan, localization and pinned lint checks, archive inspection and physical matrix. Add `Documentation/Boosteroid.md` with proven capabilities, and update the provider tables, user guide, settings and release checklist. Enable the production route when required rows pass. |

**Parallel work.** QR/library, native allocation, synthetic media fixtures and gamepad encoding can progress independently. Bring them together on one leased native session. Establish successful UDP negotiation, packet recovery, controller registration and confirmed End before expanding catalog or settings UI.

## First native playback milestone

1. **Prove media compatibility offline.** Use synthetic Android-compatible fixtures with a known H.264 access unit and expected PCM. Check intact, reordered and recoverable missing video shards, an unrecoverable frame followed by resynchronization, and short Opus sequences. Verify parity bytes against a known answer before choosing a Reed–Solomon implementation. The APK’s JNI libraries are Android binaries.
2. **Prove the host adapters independently.** Display decoded pixel buffers with CloudNow’s existing latest-frame and flush behavior. Feed bounded PCM into the active output route. Register a controller against a fake native socket, drive the encoder from physical control values and verify assigned-ID routing. Repeat teardown and run the existing GFN/Xbox surface and audio tests.
3. **Join the paths on Apple TV.** Open one authorized native session and record time to control readiness, first displayed frame, audible game audio and a verified analog action. Drop the network while a button is held and confirm neutral input state on a new connection. End the VM and launch another service in the same process.

## Decisions for implementation

- **Capability gating.** Start with a fixture/development route. Use `CloudGamingProviderCapabilities` to expose availability, supported controls and reasons consistently. Make disabled or unavailable persisted selections recoverable from the shell. Populate optional capabilities from evidence. A saved preference or successful HTTP response alone cannot establish delivered quality.
- **Allocation safety.** A timed-out TV start may have allocated a VM. Reconcile before another write. TV V2 enqueue sends `appId`, V2 start sends only `sessionToken`, legacy V1 start sends `id`, and details uses the query parameter `session`. Keep wire models scoped to each route and separate account-login IDs from stream IDs.
- **Lifecycle.** Separate local playback teardown, cancellation of a pending allocation and VM termination. Start with End-only semantics. Add parking or reconnect only after the provider confirms ownership and a valid resume interval. On relaunch reconcile outstanding work under its original account before allocating again.
- **Account and network boundaries.** Keep authenticated service REST, the account queue socket, native WSS control and session-scoped UDP receivers separate. Bind receiver endpoints to the authenticated session and bound inbound datagrams, frame assembly and PCM buffers. Log stages, durations, counts and delivered metrics. Keep QR codes, tickets, media keys, packet contents and input payloads out of logs, snapshots and fixtures.
- **Rollback.** If a live dependency breaks, disable new Boosteroid launches or its availability in the production configuration. Preserve provider credentials and the ability to finish an owned session. Test cold launch with a saved Boosteroid selection in the disabled configuration. GFN and Xbox continue to use their existing routes.

The [verification matrix](validation.md) defines the difference between a functioning prototype, an integrated preview and a releasable provider.
