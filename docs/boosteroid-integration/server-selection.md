# How Boosteroid selects a server and a streaming gateway

**Boosteroid controls which locations can run the game. The clients rank network routes supplied for a session.** A session ID exists before the client probes these routes. The observed APIs do not reveal when the service binds a particular VM, whether a gateway influences final placement, or the backend scoring formula. A low gateway ping alone cannot identify the game machine or predict input-to-picture latency.

This comparison uses the [Android TV 2.6.9 build 20609 package](android-tv-2.6.9.md), the [Mac 1.10.24.4981582f Beta arm64 binary](macos-native-client.md), public support material and an offline replay of CloudNow. Mac addresses are unslid. No live session was started and no account settings were changed.

## What the account controls

| Choice | Documented behavior | Evidence in the inspected builds |
| --- | --- | --- |
| Automatic location | Boosteroid describes the closest available location that can run the selected game. [Server selection guide, French](https://help.boosteroid.com/fr/content/selection-du-serveur) | TV queues the game by `appId`. Mac does the same in `Cloud::Actions::Streaming::Enqueue` at `0x100050528–0x1000505e4`. Neither request specifies a machine. |
| Allow distant regions | Off by default. Regions group countries and servers. After enabling, allow up to five minutes for propagation and start a **new session**. The eligible set expands to available servers supporting that game. [Distant-region guide](https://help.boosteroid.com/en/content/what-is-distant-region-connection) | Mac reads `onlyMyRegion` from the profile at `0x1000d329c–0x1000d3370`. The UI inverts the switch at `0x1000b9b34–0x1000b9b58`. The relative PATCH path is `/user/update/streaming-regions` with JSON `{"onlyMyRegion":false}` to allow distant regions and `true` to restrict them. See `UserController::updateRegion` at `0x1000d3828` and request construction at `0x10005544c–0x1000554e0`. |
| Preferred location | Manual location selection is an [Ultra Pro benefit](https://help.boosteroid.com/en/content/what-tariff-plans-do-you-have). The guide describes the browser and the app’s Latest channel. Game availability, capacity and maintenance can affect placement. [Ultra Pro FAQ](https://boosteroid.com/blog/2025/09/09/ultra-pro-frequently-asked-questions/) | TV has a `server_location_preferences` subscription benefit label in `nd1` / `tv_subscribe_sku`. No manual location write was established in `BoosteroidTokenApi` or the inspected Mac flow. A preferred gateway is insufficient evidence of an account location API. |

These sources give constraints, not a way to compute a city from an IP address. They leave the definition of “closest”, weighting of load versus latency, and mapping between gateway priority and account region open. Treat `priority` as a provider-supplied Boolean. The TV prompt mentions another region, but a false flag alone does not establish geography or permission to change the account.

## Android TV launch and ranking

The [selected-game trace](selected-game-session.md) covers ownership and cancellation. The V2 route selection sequence is as follows.

1. `POST /api/v2/streaming/session/enqueue` sends `{"appId":74}` for the example game. The account socket supplies a `queues/start` token. `POST /api/v2/streaming/session/start` sends only `{"sessionToken":…}` and returns `sessionId` and potentially `gateways[]` with `address` and `priority`.
2. `POST /api/v1/streaming/session/details?session=<id>` supplies an opaque `queryString` and optional `gw`. **Choose one source.** A non-null `gw` becomes a priority singleton. Otherwise use the nonempty start list. Only when both are absent or empty does TV request `GET /api/v1/streaming/gateways`. The directory supplies routes, with no evidence it lists free VMs. See `qp1.t`, especially `qp1.smali` lines 1889–1901 and 3733–3934.
3. `r71.b/e/f/g` separates priority and secondary addresses. If priority is empty, begin with secondary. For the active tier launch parallel probes of HTTPS entries using `wss://<authority>/?<opaque-query>&ping=1`. Two client timeouts are configured at 2 s. The tier completes when callbacks finish or its 5 s timer fires (`r71.smali` lines 776 and 975).
4. After WebSocket open, `q71.z/y` sends one application message `{"type":"settings","action":"ping","value":<wall-clock-ms>}`. The first text reply supplies the elapsed time. This path does not check the echoed value. Failures get −1. `r71.h` snapshots and sorts results, appends them to `ct0`, then walks forward to the first strictly positive delay. `dt0.compareTo` sorts nonzero delays ascending and treats a zero operand as a tie. Late callbacks check completion flags.
5. `StreamActivity.v` opens `wss://<authority>/native?…`. The `settings/udpforward` handler in `rc.y` separately obtains a media IP and audio/video ports. Record control latency and UDP delivery quality separately. See [native playback](cloudnow-native-playback.md).

### When a route fails

- **No successful priority ping.** Exhausting a nonempty result list with no positive entry can trigger the 20-second Connect / Terminate prompt about another region. An empty snapshot can error directly. Connect and countdown expiry lead toward probing the secondary tier. Terminate declines. See `qb1`, `ib1`, `xp0`, `yp0.onFinish`, `h91.f` and the `unpriority_*` strings. This prompt does not establish a persistent account write.
- **A gateway answers but playback terminates before frames.** `rc.y`, `jb1.a` and `StreamActivity.p` track skipped twins and advance through ranked candidates while startup is still pending. Exhaustion can reach the same prompt. There is a caveat in this build. `r71.h` sets the winner flag `j`, `r71.f` resets only tier completion `k`, and `q71` checks both. Successful secondary probing after a previous winner needs live verification.
- **Transport drops.** `rc.w` waits about one second and calls guarded reconnect while the retry counter is below ten. `StreamActivity.i/q` can use an adjacent even/odd paired hostname for the same allocation. This is separate from queue admission. For CloudNow, re-resolve service-issued hosts for the owned session and avoid inferring new hostnames.

## Mac ranking and retry logic

The native Mac path uses a separate worker per candidate and repeated application pings. The following is reconstructed from control flow, including a subtle difference between the requested reply count and the number of samples in the mean.

| Stage | Observed behavior and binary anchors |
| --- | --- |
| Candidate source | `Global::Controller::startStreaming` has a preferred singleton branch with priority set (`0x1000832a0`, `0x100083388–0x1000833b4`, `0x1000838a4`). Ordinary lists carry priority (`0x10008371c–0x100083734`, `0x1001168dc`, `0x100116a14–0x100116a38`). The preferred branch has separate failure handling in `tryNextHost` at `0x100062250` and `clearPreferred` at `0x10006240c`. |
| Sampling | `NetManager::pingGateways` passes 5 to `WSPinger::start` at `0x100116eb0`. Worker launch is at `0x10014b5bc–0x10014b63c`. The normal path adds `&ping=1`, starts a steady clock after open and sends a settings ping (`0x10014ecc0`, `0x100150308`, `0x100150500`). The callback compares the echoed unsigned value and calculates elapsed milliseconds (`0x1001510dc–0x1001511a0`). |
| Score | The counter and mean start at zero. The callback increments the count before checking the target. On the fifth matching response it branches to completion **before** the mean update. The first four replies contribute to a complete run. The ordinary worker has a 10 s watchdog. A partial positive mean can survive, while a nonpositive result becomes −1. See `0x10014ee94`, `0x100151174–0x100151180`, `0x100151238–0x10015129c`, `0x100151528`, `0x10014f3d4–0x10014f454` and `0x10014f85c`. |
| Ordering | When workers finish, failed scores move to the end and the valid prefix is sorted ascending (`0x10014cc70–0x10014cd64`). `nextBestHost` advances until the end or a negative score (`0x10014b870`). Equal-score order is unconfirmed. |
| Connection | `tryNextHost` advances through stream URLs and reads the selected ping (`0x100062714`, `0x100062d40–0x100062d68`). `tryHost` checks TCP reachability and can try twice before WebSocket startup (`0x10006441c–0x100064670`). `waitForConnected` receives 2,000 ms at `0x10006589c`. |
| Recovery | When primary routes run out and secondary candidates exist, the Mac initializes a 20-second decision timer (`0x100062d80–0x100062db8`). `priorityContinue` leads to `reconnectWithNoPriority` and another ping pass (`0x10006bf14`, `0x10006bd7c–0x10006bddc`). `priorityCancel` is separate. Twin selection depends on whether playback had started (`0x100060714`, `0x100060ad4–0x100060b48`, `0x1000626d8`). |

For example, matching replies of 12, 14, 16, 18 and 90 ms would leave a 15 ms mean by this branch order. This example illustrates the disassembly, with no measured Mac traffic. The separate `runSpeedTest` sets the NDT flag (`0x100066884–0x1000668a4`) and selects `_pingHostNdt` (`0x10014e9d8`, `:4443/ndt/v7/upload`). There is no demonstrated bandwidth, jitter or packet-loss term in the ordinary client ranking function.

## CloudNow comparison and offline verification

[BoosteroidAllocation.controlURL](../../CloudNow/Boosteroid/BoosteroidAllocation.swift) validates session/account details and deduplicates probe URLs. It **falls through across sources** on failure in the order assigned gateway → start list → directory. Within each source it automatically tries priority before secondary. This is broader than TV's initial source selection and can reach a secondary route without the TV prompt.

Each batch contains at most eight candidates. The first successful result opens a 150 ms window for other replies. Lowest measured RTT in that window wins, and a successful batch stops further probing. A 15 s deadline is checked between batches. `BoosteroidSocket.probe` schedules a 3 s close, opens the socket including a WebSocket protocol ping, then uses a monotonic timer around an application ping and one receive. Setup time affects eligibility for the window even though the score excludes it.

The offline harness compiled the working tree's unmodified allocation, API and HTTP transport Swift sources with a stand-in for the keychain error type. It injected fake HTTP responses and `measureGateway` durations for reserved `.invalid` hosts. The final case used a fake control socket directly. All times are synthetic. These results test decisions, not network speed.

| Input | Observed outcome |
| --- | --- |
| Assigned 80 ms, start list 4 ms | Assigned won. Start list untouched. |
| Assigned failed, start list 4 ms | Start route won. |
| Priority 30 ms, secondary 2 ms | Priority won. Secondary untouched. |
| First result 20 ms at 20 ms, second 6 ms at 68 ms | Second won despite later open. |
| Same RTTs, second arrives at 260 ms | First won after the grace period. |
| Nine priority routes, first eight score 39 down to 32 ms, ninth scores 1 ms | Eighth won at 32 ms. Ninth was never probed. |
| Start priority failed, secondary 50 ms, directory priority 4 ms | Secondary won. No directory fetch. |
| All start routes failed, valid directory candidate | One directory request, then success. |
| Unrelated JSON as first reply | Probe accepted the reply. |

### Recommended order of work

1. **Verify fallback policy first.** Confirm on a controlled session whether an assigned `gw` can be replaced when unreachable. Compare the same session's details before and after a failed route. Preserve the lease and cancel on explicit End. Never enqueue again just to find a lower ping. Keep account region changes separate from a one-session fallback prompt.
2. **Verify what counts as a reply.** Record sanitized message type, action and whether the value matches. If the deployed gateway reliably echoes, require correlation within the existing deadline. Test unrelated messages, mismatches, timeout, cancellation and a legitimate reply after unrelated traffic.
3. **Measure the cost of bounded selection.** Compare today's batch strategy with a rolling pool of eight that admits later candidates while budget remains. Within the same priority tier, test two or three samples for finalists. Measure time to first frame, selected RTT, UDP loss, jitter and freezes. Preserve the Android TV tier order and avoid blindly copying the Mac fifth-reply behavior.
4. **Report only what can be observed.** Use source, tier, candidate count, attempts, opening time, post-open RTT and failover reason. Keep query strings, tokens and raw session identifiers out of diagnostics. Display a server city only when independently provided for the active session. Compare gateway telemetry with [streaming latency and recovery](streaming-latency.md).
