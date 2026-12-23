# Choosing a Boosteroid media protocol for Apple TV

**Keep offering protocol 5. Exercise protocol 3 as a server-selected compatibility case.** The strongest difference established by client code is audio framing and recovery after loss. Both versions can deliver the same decoded picture through CloudNow. We found no evidence that changing the protocol number by itself improves video latency, resolution, HDR, controller handling or frame rate.

Three observations must be recorded separately in any comparison.

1. **Offer** is the integer at `stream/status.params.proto`. The inspected Mac sends 3. Android TV and CloudNow send 5.
2. **Decision** is the gateway's `stream/setstatus.value.proto`. It can differ from the offer in a fixture. We have no measured frequency of such differences in production.
3. **Delivery** is the packet format and the resulting decoded audio and displayed video. A reply of 5 still permits RTP audio in the clients. The number alone cannot prove use of redundant audio.

This field is independent of the V1/V2 HTTP session routes, the native WebSocket route, RTP's own version bits and codec profile or level. The [complete negotiation trace](session-negotiation.md) describes the separate platform fields. The evidence below uses the [Mac 1.10.24.4981582f Beta executable](macos-native-client.md), [Android TV 2.6.9 build 20609](android-tv-2.6.9.md), CloudNow source and offline fixtures. It does not establish a public server compatibility matrix.

## Where the version is used

| Client | Evidence | Consequence |
| --- | --- | --- |
| Mac | At `0x10007f968` the caller passes 3 to `sendStatus`, which stores it under `params.proto` at `0x10013cc70`. The traced reply handler processes `mtu`, `framerate`, `svc`, `mouse_drv` and `codec`. No corresponding read of the server version was found there. | This build is a reference for a 3 **offer** and an RTP receiver. We cannot infer that the server always echoes 3 or that offering 3 from tvOS is supported. |
| Android TV | Across the decoded smali there is one read of the negotiated field `mc1.M`. It initializes to 2 (`mc1:121–128`), is cleared to zero in the status builder (`ob1:70,665`), and the builder separately offers 5 (`ob1:690`). `rc:2007–2018` converts the returned number to an integer. `cb1:1134–1228` passes `M >= 5` into `zi1` and chooses the receive callback. | A decision below 5 installs the legacy RTP callback. At 5 or higher the enhanced callback accepts grouped audio and recognizes RTP. The Boolean is fixed at audio construction, so callback ordering matters. The initial 2 and transient 0 do not establish supported offers. |
| CloudNow | [Quality and decision](../../CloudNow/Boosteroid/BoosteroidSessionQuality.swift) offer 5 and parse a positive, non-Boolean integer from an object or JSON string. [Transport](../../CloudNow/Boosteroid/BoosteroidNativeTransport.swift) waits for decision, key and endpoint. [Audio packets](../../CloudNow/Boosteroid/BoosteroidMediaPackets.swift) try fixed-header RTP first, then gate grouped packets on `version >= 5`. | The version changes the audio parser. A change to version **or** codec also restarts both media flows, even if the ports stay the same. A repeated decision with only FPS metadata changed leaves the flows running. Accepting an unknown positive integer in the parser does not certify interoperability. |

### Audio and perceived responsiveness

On Mac, `AudioRender::decodePacket` constructs an RTP packet, checks the 16-bit sequence, counts discontinuities, and calls Opus with the current payload and `decode_fec=0` (`0x1000e2f84–0x1000e30e0`). The header offset is 12 + 4 × CSRC count (`0x10010d3c4–0x10010d3f8`, `0x10010d4a4–0x10010d4c8`). The player creates a 48,000 Hz, two-channel decoder at `0x1000e06d4–0x1000e06dc`. No grouped-copy recovery or explicit gap-filling decode was observed on that Mac path. This says nothing about whether the server will send identical packets to a different platform.

Android's `aj1.smali` lines 140–297, 1221 and 1248–1301 and `zi1.smali` lines 80–150 distinguish the two paths. Both ultimately feed Opus. The enhanced path can deliver a prior copy from the next datagram. It does not need to request a retransmission to use that copy. See [Android packet loss handling](android-tv-2.6.9-audio.md).

| Observed input | CloudNow decision 3 | CloudNow decision 5 |
| --- | --- | --- |
| Fixed 12-byte RTP header, payload type 97, supported Opus duration | Plays | Plays |
| One missing 20 ms RTP packet with a consistent sample clock | Requests 960 frames of concealment before current audio | Same |
| Group with current Opus and a copy of the missing previous packet | Ignored, so a grouped-only stream would be silent | Recovers previous audio, then decodes current audio |
| No packets arriving | Queued sound eventually drains | Same, since a future packet is needed for recovery |

CloudNow currently requires RTP byte zero to be `0x80`. The Mac accounts for contributing sources. Check for header differences if a real protocol 3 stream produces pictures and silence. CloudNow also accepts Opus packet durations only from 120 through 960 frames at 48 kHz. A valid 40 or 60 ms Opus packet is outside this decoder's current limit. A real sample is needed before expanding those bounds.

[Audio playout](../../CloudNow/Boosteroid/BoosteroidAudioPlayer.swift) has a 9,600-frame capacity (200 ms), independent of the version. It releases receipts at `.dataRendered`. This is a maximum queue size, not a 200 ms startup target. Apple's [outputPresentationLatency](https://developer.apple.com/documentation/avfaudio/avaudionode/outputpresentationlatency) estimates downstream latency. It cannot measure game input to audible response. Measure speaker output separately from the video display, especially with a receiver, Bluetooth or wireless speakers.

### Picture presentation

- The [video decoder](../../CloudNow/Boosteroid/BoosteroidVideoDecoder.swift) takes a codec and packet data. No protocol number is passed into VideoToolbox. The current [decision parser](../../CloudNow/Boosteroid/BoosteroidSessionQuality.swift) rejects HDR, unoffered HEVC and explicit nonzero video datagram sizes other than 1420. It records `framerate` and `svc`. It does not use either to select a new TV display mode.
- [BoosteroidPlayer.begin](../../CloudNow/Boosteroid/BoosteroidPlayer.swift) enables adaptive pacing with a 60 fps budget. [VideoFrameInput](../../CloudNow/Video/VideoSurfaceView.swift) passes native picture arrival time with no RTP timestamp. [AdaptiveFramePacer](../../CloudNow/Video/AdaptiveFramePacer.swift) estimates cadence from five arrival intervals and caps its extra hold at one budget interval, about 16.7 ms. The surface submits with immediate display after pacing. An audio RTP timestamp is not a video presentation clock.
- A version change during play invalidates the previous presentation generation and recreates the decoder. A new picture can need parameter sets and a keyframe. A temporary freeze at that boundary would confound a latency comparison. Use separate launches for comparisons.
- Mac's 120 fps switch depends on a returned frame rate of at least 120 and the user's preference (`0x10007ca90–0x10007cacc`). Boosteroid describes [60 fps for TV apps](https://help.boosteroid.com/pt/content/posso-ter-mais-de-60-fps) and [separate TV resolution and codec controls](https://help.boosteroid.com/en/content/how-to-change-stream-resolution-and-codec-on-tv). Its [codec guide](https://help.boosteroid.com/en/content/supported-streaming-codecs) also distinguishes desktop performance tests from TV choices. These sources give no guarantee of a different mode for a different protocol.

## Reproducible validation in CloudNow

**Recorded result.** Both suites passed on each of two Apple TV 4K (3rd generation) simulators, 121 tests per destination. The tvOS 26.2 simulator used the 1080p configuration. The tvOS 26.5 simulator used the standard configuration. Buffer dimensions below are decoder output, independent of the simulator's display configuration.

The deterministic test plan disables live services. From the repository root, select an installed Apple TV simulator and run the two suites below. The environment overrides keep host macOS headers and libraries out of the tvOS build.

```sh
xcrun simctl list devices available
env -u CPATH -u LIBRARY_PATH xcodebuild \
  -project CloudNow.xcodeproj -scheme CloudNow -testPlan CloudNow \
  -destination 'platform=tvOS Simulator,id=<simulator UDID>' \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  -only-testing:CloudNowTests/BoosteroidIntegrationTests \
  -only-testing:CloudNowTests/AdaptiveFramePacerTests test
```

| Check | What a pass establishes | Boundary |
| --- | --- | --- |
| [sameOpusLossUsesRTPConcealmentOrGroupedRecovery](../../CloudNowTests/Boosteroid/BoosteroidSessionQualityTests.swift) | The same 20 ms stereo Opus fixture at sequence 1 then 3 exercises one missing packet. Both decisions yield 960 frames of RTP concealment. Only decision 5 yields a recovered grouped copy followed by the current packet. | Checks the receiver's returned entries. Concealment duration does not measure sound quality. |
| [protocolChangeReopensBothFlowsAndResumes1080pVideoAndAudio](../../CloudNowTests/Boosteroid/BoosteroidSessionQualityTests.swift) | The actual native transport offers 5. A fake server replies 3, repeats 3, then sends 5. Two 1920 × 1080 AVC callbacks and 48 kHz audio are observed on each side of the change. The two ports are opened exactly twice each. | Uses synthetic AVC shards and scripted audio on in-memory flows. It proves local reconfiguration. It does not test offering 3 to the service, physical panel timing or audible output. |
| [decodesGeneratedPicture](../../CloudNowTests/Boosteroid/BoosteroidIntegrationTests.swift) | A two-by-two matrix parses each decision then decodes 1080p AVC or 2160p HEVC through VideoToolbox. | Uses individual access units with the test decoder's default hardware policy. Live higher modes explicitly require hardware. This cannot prove sustained 4K60. |
| [AdaptiveFramePacerTests](../../CloudNowTests/Video/AdaptiveFramePacerTests.swift) | Native pacing handles synthetic arrivals from 24 to 120 fps, including 59.94, an omitted picture and a late picture. | Tests pacing math independently of the protocol and actual HDMI refresh. |

## Physical Apple TV decision procedure

1. **Establish a baseline.** Keep the shipping TV offer of 5. In Standard statistics capture the actual decision, codec, FPS, `svc`, `mtu`, server size, coded size, received bitrate, decoded and displayed counts, output rate, packet loss, repairs, freezes and audio queue/overflow counters. Inspect the local session log for `setstatus` and the quality log for packet sizes. Unavailable FPS must stay unknown. The diagnostic log can print zero for missing optional values.
2. **Verify the actual audio format.** Existing logs count recovered and rejected packets, but zero recoveries is ambiguous. For a diagnostic build add per-generation counts of accepted RTP, accepted groups, unsupported framing, malformed input, rejected Opus durations, duplicate/late packets, concealment frames and decoder failures. Count accepted formats after validation. The current rejection counter combines several causes. Keep only aggregates. Exclude payloads, authentication material, session identifiers and query strings.
3. **Choose a comparison path.** First compare naturally returned 3 and 5 decisions from otherwise matched TV sessions. If only 5 is returned, this establishes the baseline only. To establish offer compatibility, use a provider-supported test profile or staging negotiation where 3 is available to tvOS with equivalent protection. Vary only the offered version in the test profile. Keep the TV identity, URL, codec, SDR, bitrate and FPS offer fixed. Record the actual reply. If it stays 5, label the run as 5. A Mac session is a useful reference but changes too many variables to isolate the version. Do not make a new production selector based on the simulator.
4. **Control the comparison.** Start on wired 1080p60 AVC SDR with the same game, saved scene, controller, audio route and TV game mode. Record the device, OS, HDMI mode and gateway class. Alternate separate, cleanly ended launches in both orders. As a starting sample, collect at least three matched runs per case and 30 repeatable input events per case. Repeat with HEVC at the same size, then 2160p60 only on capable hardware. Keep a separate group for Wi-Fi or controlled loss. Differences in route or delivered codec confound the protocol result.
5. **Measure at the outputs.** Time first picture and first sound separately. Use a high-speed recording of a repeatable controller press and its visible response. For A/V skew use a synchronized flash and click from a controlled test scene, with camera audio and a fixed microphone position. Compare median and p95 input-to-picture, skew and drift, freezes, audible gaps, dropped frames, queue pressure and reconnect recovery. Check stability over a longer run. The HUD's frame rate is derived from renderer counters. It cannot measure HDMI scanout or TV processing.
6. **Decide.** Keep 5 when only it is confirmed, when both give comparable results, or when grouped recovery reduces glitches. Consider 3 for a scoped compatibility case only after it is actually negotiated, audio stays usable, required protection is maintained, and repeated matched runs show a concrete benefit without worse loss recovery, pacing, startup or cleanup. If only a metadata or packet-size change correlates with the issue, test that variable independently.

The [previous physical Apple TV report](validation.md) covers working audio and user-reported 2160p60, with no paired protocol trace. It cannot identify which audio framing was delivered or decide between versions.
