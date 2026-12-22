# Boosteroid Android TV API contract for CloudNow

This is a client-observed contract for the supplied Boosteroid Android TV 2.6.9.tv, build 20609. The integration uses five surfaces: a phone validation link, TV REST requests, an account queue WebSocket, a per-session native control WebSocket, and two UDP media flows. The Android application also exposes a small OS deep-link surface. The count of 42 HTTP operations covers the three Retrofit interfaces. Hand-built URLs and socket messages are documented separately below.

- [HTTP endpoint inventory](api-http-endpoints.md) lists all 42 declarations by verb, path, parameter location and type, response envelope and direct caller. The DEX has direct call sites for 30. The other 12 are declarations whose runtime use and success statuses remain unverified.
- [Wire model dictionary](api-wire-models.md) lists 78 request, response, envelope, input and socket classes with their serialized field names and types. It includes catalog writes, account management and billing so a caller can distinguish them from playback operations.
- [Package identity and reproduction](android-tv-2.6.9.md) identifies the APKM and its hashes. The inventory uses the three interfaces under `network/api/calls`, smali `za0` for HTTP verb mappings, Gson annotations or field names for JSON keys, and direct interface references in both DEX files for callers. The behavioral notes use call sites and callbacks. The examples use synthetic values. A previously supplied web capture independently provides account and installed-list shapes. A tester subsequently confirmed phone QR sign-in and installed-library access on physical Apple TV. Live renewal, allocation, media and termination acceptance remain open.

## Origins, authentication and identifiers

| Surface | Address and credentials | Scope |
|---|---|---|
| Phone validation | `https://cloud.boosteroid.com/api/v1/auth/login/qr-code/validate?auth-code=<UUID>` | The TV creates a UUID and displays the link. The phone completes Boosteroid's interactive approval. The TV observes the result by polling. |
| TV HTTP | `https://cloud.boosteroid.com` + inventory path | Anonymous and authenticated Retrofit factories use different interceptors. Responses usually have a top-level `data` key. |
| Account events | `wss://cloud.boosteroid.com/ws?uid=<integer user.id>&token=<encoded access token>` | The URL carries the account token. Android URL-encodes it. Preserve token characters such as a literal plus during query construction. The socket carries events for the account and can outlive a particular queue attempt. |
| Gateway probe and playback | `wss://<gateway authority>/?<opaque query>&ping=1` then `wss://<authority>/native?<opaque query>&x=<width>&y=<height>&lang=<language>&tv=1&clientType=native&devType=tv&os=atv` | The stream details response supplies the query. The Android client extracts the authority from the provider's HTTPS gateway URL. Use the returned host and port and preserve the encoded query. `os=atv` is Android's observed identity. Apple client acceptance requires separate validation. |
| Media and controller | Audio and video UDP to the two negotiated ports. Physical gamepad JSON goes over the native control socket. | Each flow is scoped to the current allocation. Android's optional phone gamepad points at `https://boosteroid.com/gamepad` and also prepares a session-specific gateway URL. It is separate from account sign-in. |

**HTTP header profiles.** Both Android factories supply `User-Agent`, the entry-point cookie (`boosteroid_entrypoint_source=1;boosteroid_entrypoint_page=1`), `Device-Name`, `Device-Uniq-Id`, `Accept-Language`, `Device-Info`, and JSON Accept and Content-Type. The anonymous interceptor also supplies `X-Nonce-17`. The authenticated interceptor sends `Authorization` with the raw access token and `Authorization-Data` with the opaque login `user_data` when both are present. Android configures a 10-second authenticated read timeout and 40 seconds for the Amazon payment path. These are Android client choices. CloudNow should use its authorized client registration and verify which fields Boosteroid requires for tvOS. Credential values, paired QR links and query strings do not belong in logs, snapshots, artwork headers or fixtures. Source anchors are `w3.b/c`, `v3`, `yf1.b` and `TouchCloudActivity.p`.

| Identifier | Origin and type | Consumer |
|---|---|---|
| QR challenge | Locally generated UUID string | Phone validation query and TV sync body. Renewing the challenge invalidates the local attempt. |
| Account ID | Login `data.user.id` or GET user `data.id`, integer in TV DTO | Account queue `uid`, persisted account scope and optional equality check against stream details `userId`. |
| Login session | Login `data.session_id` string. The device-login sessions list separately declares integer `sessionId`. | Account/session management. The TV declares distinct types here. |
| Application ID | Catalog `id` integer | Detail path, enqueue `appId`, eligibility query and legacy start `id`. Multiple store editions can share a name. |
| Queue admission | `queues/start.value.token` string | V2 start body `sessionToken` only. Android uses the all-zero UUID as a sentinel during branch selection. |
| Streaming session | V2 `data.sessionId` string or ID derived from legacy `data.url` | Details query `session`, active allocation journal, last-session comparison and session-scoped End. |
| Controller alias / assigned ID | Client decimal string `name`, server integer `id` | Register under a connection-local alias, then send input using the acknowledged nonzero ID. |

## Request and response sequence

Each JSON block below is an independent fixture for a single request or response. Ellipses are unnecessary. An omitted optional response field in an example can still exist in the full wire model.

**1. Sign in and renew.** For QR sync POST the same UUID shown on the TV. The Android input uses a hyphen in `auth-code` and camel case in `clientId`. The phone validation URL carries only the challenge.

```json
{"auth-code":"11111111-1111-4111-8111-111111111111","clientId":6}
```

```json
{"data":{"access_token":"fixture-access","refresh_token":"fixture-refresh","expires_in":"2030-01-02 10:15:00","session_id":"fixture-login","user_data":"fixture-context","user":{"id":42,"name":"Player"}}}
```

The QR callback consumes HTTP 200 and the embedded user. CloudNow requires renewable credentials and separately validates the account; nonapproval, transport interruption or a tokenless 200 can keep the same challenge visible. Its three-second poll and five-minute local deadline are client policy. A 401 on QR sync has different consequences from a 401 on an authenticated library fetch. Server expiry, polling limits and pending response variants need a live observation.

Android's anonymous renewal POST serializes `refresh_token`, `client_id` (6) and `client_secret` (registration string). The response is `{"data":{"access_token":"fixture-new","refresh_token":"fixture-rotated","expires_in":"2030-01-02 10:15:00"}}`. Android attempts a date parse of the string. Treat expiry representation, timezone, rotation and omitted fields as explicit client decisions. Preserve the previously validated account and its opaque context when appropriate. Cold restore should prove a real authenticated request succeeds after renewal. Switching services, clearing local credentials and requesting upstream logout are three distinct operations. Android's logout endpoint is a GET with side effects.

**2. Identify the user and page through installed games.** Fetch `GET /api/v1/user`, then `GET /api/v1/boostore/applications/installed?page=1`. Keep the filter selection consistent on further pages. The Android declaration includes optional `platform`, `genre`, `monetizeType`, `controller`, `orderBy` and `page`. The controller filter is a query string such as `true`. Android supplies no web-specific `paginate` argument. Game detail uses the numeric ID and can send `controller=true`. Platforms and genres have V2 metadata endpoints, while installed list and detail are V1.

```json
{"data":[{"id":73,"name":"Fixture Game","icon":"https://assets.example.invalid/tile.png","bannerImage":"https://assets.example.invalid/hero.jpg","platform":[4],"genre":[2],"controller":true,"installed":true,"maintenance":false,"underEula":false}],"meta":{"current_page":1,"last_page":2}}
```

Decode list rows as `Game` and detail as `data: GameInfo`. Preserve separate icon and banner URLs, store-specific IDs, controller support, maintenance and install-and-play status. The web capture had nullable profile properties and extra catalog metadata. Missing optional data can coexist with a valid ID and title. A failed page, successful empty result and stale cached shelf have different UI consequences. [Library behavior and replay](account-library-session.md)

**3. Open the account socket, enqueue and await admission.** The Android queue socket is already listening when the client writes `POST /api/v2/streaming/session/enqueue` with `{"appId":73}`. Success has no consumed body. An admission event on that socket provides the token for the next request.

| Account socket input | Shape and meaning |
|---|---|
| `queues/added` | `value.appId` integer is consumed. Queued acknowledgement. |
| `queues/state` | `value: {"appId":73,"position":4,"eta":120}`. ETA is in seconds. It is an estimate. |
| `queues/start` | `value: {"appId":73,"token":"fixture-admission"}`. The model declares both fields; the TV callback consumes the token. Explicitly reject a mismatched game. For a missing game ID, require independent correlation to the pending attempt before accepting a token or changing ownership. |
| `queues/removed`, `queues/unavailable`, `queues/canceled` | Distinct outcomes. The first two paths read a reason. A universal code vocabulary and game ID on every terminal event are unverified. Reconcile a user cancellation with `POST /api/v2/streaming/session/dequeue` (empty body). |
| `session/created`, `session/started`, `subscription/created`, `websocket/closed` | Additional account notifications handled by `hx`. A session notification alone cannot establish ownership of a particular launch. |

A full state message looks like `{"type":"queues","action":"state","value":{"appId":73,"position":4,"eta":120}}`. Android compares the queue type/action case-insensitively. A repeated start, a late event after Back or an unrelated account event must leave the number of start writes unchanged.

**4. Start exactly one VM and resolve the gateway.** For V2 send `POST /api/v2/streaming/session/start` with `{"sessionToken":"fixture-admission"}`. Android accepts HTTP 200 or 201 and reads a nested response.

```json
{"data":{"sessionId":"fixture-stream","status":"fixture-status","gateways":[{"address":"https://gw.example.invalid:8443","priority":true}]}}
```

On enqueue HTTP 400 with integer `error_code=340006`, Android calls legacy eligibility `GET /api/v1/streaming/user/possibility?appId=73` and, on HTTP 200, proceeds toward V1 start with `{"id":73}`. The callback reads and discards the `possibility` integer. Legacy start returns `data.url`; Android extracts the text after the first equals sign. Exact legacy URL variations need a fixture from an authorized session. An existing known streaming session goes directly to details. A lost start response requires reconciliation before another allocation.

Both versions resolve a session with **POST**, query parameter **session**, and an empty body: `/api/v1/streaming/session/details?session=fixture-stream`. The declared response includes `gw`, `queryString`, `platformUid`, `userId`, `showAd`, `userHasActiveSubscriptions` and `vmTimeSeconds`. A streaming session ID is not a declared response field here.

```json
{"data":{"gw":"https://gw.example.invalid:8443","queryString":"ticket=fixture%2Bvalue%3D","userId":42,"showAd":false,"userHasActiveSubscriptions":true,"vmTimeSeconds":3600}}
```

Android probes an assigned gateway. Without an assigned one it can use start-response candidates, then `GET /api/v1/streaming/gateways` returning `{"data":[{"address":"https://gw.example.invalid:8443","priority":true}]}`. It groups candidates by priority and uses probe timing/reachability. Preserve the port and already-encoded query. Reject user info, foreign schemes or embedded path/query/fragment in a value intended to be an origin. A malformed or unreachable first candidate should not invalidate an otherwise usable list. Source anchors are `StreamActivity.onStart/v`, `qn`, `xq`, `ry1`, `qp1.t` smali and `r71.b/e/g/h`.

## Native control, media and input

The table below describes Android TV protocol 5. See [Mac session negotiation](session-negotiation.md) for the protocol 3 fields, capability tests, runtime controls and CloudNow compatibility limits.

C→S means client to gateway. S→C means gateway to client. Messages are JSON text on the native WebSocket except the UDP entries. Capitalization and top-level versus nested placement matter.

| Direction and message | Payload and effect |
|---|---|
| C→S `stream/page` | Top-level `is_visible: bool`. Android reports visibility at open and during lifecycle changes. Hiding the surface and ending the session are distinct operations. |
| S→C `stream/getstatus`; C→S `stream/status` | Reply includes `value:"ok"` and a top-level `params` object with `ver`, `proto`, `type`, `gpu`, `codec`, `hdr`, `framerate_max`, `bitrate_max`. The Android build advertises `v.2.6.9.tv`, `proto:5`, `androidTV` and device capabilities; bitrate is bits/s, 0 is automatic. Advertise capabilities Apple TV can deliver. |
| S→C `stream/setstatus`; S→C `stream/key` | Selected `value` object can contain `codec`, numeric `proto`, `svc`, `framerate`, boolean `hdr` and `mouse_drv`. Key is a hex string in `value`; C→S replies `stream/key` with `value:"ok"`. Scope endpoint/key changes and late callbacks to this attempt. |
| S→C `settings/udpforward` | Top-level `ip:string`, `audioport:int`, `videoport:int`. Android uses separate UDP sockets. It ignores `settings/streamIds` in this build. |
| UDP C→S bootstrap and keepalive | Each flow sends a burst of ten raw ASCII `ping` datagrams for association. Its received settings text is relayed unchanged on native WSS. The periodic datagram is UTF-8 `{"type":"keepalive"}`, first scheduled after about 10 seconds and repeated about every 10 seconds. Test each port independently. |
| UDP S→C video and audio | The video receiver accepts 1,420-byte media datagrams, recovers shards and feeds complete access units to the negotiated decoder. Audio uses RTP on older protocol, with grouped audio plus legacy RTP support in the enhanced receiver; this build decodes Opus to 48 kHz stereo. The request can ask for 1920×1080, 2560×1440 or 3840×2160. Delivered format and cadence come from received media. [Video negotiation](android-tv-2.6.9-video.md) · [Audio framing and loss recovery](android-tv-2.6.9-audio.md) |
| C→S `stream/screenSize`, `stream/lostkeyframe`, `stream/lostpackets` | Exact case for `screenSize`; `value:{"width":1920,"height":1080}`. A keyframe request carries no value; lost-packet requests carry an array of integer packet IDs. Test loss recovery independently of size changes. |
| C→S then S→C `controller/connected` | Android emits `{"type":"controller","action":"connected","name":"42","id":0}` after negotiation and input discovery. The gateway echoes the decimal name with a nonzero integer `id`. Android's default Gson output with those setters was reproduced offline. |
| C→S physical controller | `button`: top-level `id,button,value`, integer press 1/release 0. `axes`: `id,axes,value`, sticks on axes 0/1 and 3/4, triggers on 2/5, trigger rest/center/full −32767/0/32767. `pad`: top-level `id,hat`; directional bits up/right/down/left are 1/2/4/8, neutral is 0. `disconnected` uses the assigned ID. Input must be suppressed until the current registration is acknowledged. |
| S→C warnings and termination | `message/warning` is advisory. `message/activity` includes a top-level time in minutes; explicit Keep Playing sends `settings/activity` with `value:"I am here"`. `message/maintenance` and `message/time_expired` carry timed notices. A `settings/terminating` packet may carry top-level string `code,title,value,icon`. Preserve the reason through cleanup. |
| Auxiliary native input and reports | Mouse connected/button/move/wheel, keyboard connected/button/clipboard, cursor handling, timed input echoes and stream statistics have separate shapes. Controller rumble has integer `id,left,right`; the inspected TV branch reads those fields. Physical actuation and units remain unverified. [Wire models](api-wire-models.md) · [Physical input](android-tv-2.6.9-input.md) |
| C→S End | Android sends `{"type":"settings","action":"terminating"}` on native WSS. A successful local send records submission to the transport. Confirm release against the recorded account/game/session. CloudNow's matching last-session status (the Android last-session callback compares `EN` case-insensitively) plus zero active count is a local reconciliation policy. The declared `active-sessions` count route has no direct caller in this build. |

## Responses, errors and recovery

| Operation | Observed success or branch | On failure or ambiguity |
|---|---|---|
| QR / refresh / installed-list read | HTTP 200 in Android callbacks. Account HTTP errors and QR-pending states have different meanings. Some callbacks recognize 302 with a maintenance marker in Location. | Keep a pending code visible. Retry an authenticated read after bounded renewal for the same account. On a maintenance signal show an availability message. Ignore arbitrary redirect destinations. |
| Enqueue and dequeue | Android `qn` accepts 200 or 204 for both. HTTP 401 has its own credential handling. Only enqueue's 400/340006 takes the compatibility branch. | Keep the original provider code. A timeout or an unrecognized 2xx such as 202 after a mutation leaves completion uncertain. Preserve the queue journal until a matching terminal result or confirmed completion. |
| Start / details | V1 and V2 start accept 200/201. Details consumes 200. Malformed or incomplete success bodies cannot supply a valid session descriptor. | Handle a lost response as an ambiguous write. Retain the journal and reconcile. A details GET, an account login session ID, or account-session DELETE cannot substitute for the streaming contract. |
| Optional catalog/account UI | Search, collections, active subscriptions and login-session listing consume 200. The install callback consumes 200, removal consumes 204, registration consumes 201 and Android logout recognizes 204. | For other declared routes the inventory gives the DTO and caller evidence. Exact server-side validations, rate limits, requiredness and full status sets are unknown. |
| REST error body | Top-level `{"error_code":340006,"error_message":"fixture message"}`. Integer and string respectively. Android can fall back to localized generic text for missing/unparseable error data. | Classify using operation, HTTP status and recognized service code. Localize known causes, bound diagnostic fields and avoid displaying raw error bodies or signed URLs. |
| Stream terminal event, disconnect, first-frame timeout | Native reasons and the local first-frame watchdog are independent signals. Android uses local UI categories for capacity, connection and datacenter errors. | Distinguish loss of media from loss of account access. For uncertain ownership, explain that the session may still be running and offer scoped recovery. [Error presentation and test cases](error-presentation.md) |

## Initial implementation cross-check

| Priority and component | Difference found in the inspected Swift tree | Regression or acceptance check |
|---|---|---|
| 1. Gateway origins | `BoosteroidAllocation.Details.controlURL` rejects slash characters and appends `wss://` to a bare host. Its fallback uses the first candidate. Android handles HTTPS origins and probes candidates in priority order. An offline Swift probe reproduced the rejection. | Exercise assigned HTTPS origin with port and escaped ticket, candidate-only response, failed first candidate followed by a reachable one, malformed origins and an already encoded query. Verify the exact resulting WSS URL. |
| 2. Queue completion and sentinels | The shared HTTP request helper accepts every 2xx. Reconciliation can therefore clear a journal after a dequeue 202. The parser also admits the all-zero UUID when a matching app ID is present. The offline probe reproduced this. | Script enqueue/dequeue 200, 204 and ambiguous 202, plus lost start/End. Check journal retention and mutation count. Reject sentinel token and sentinel returned session ID; test duplicate start, mismatched app ID and a token-only event correlated to one attempt. |
| 3. Account renewal | CloudNow sends `refresh_token` and the numeric TV `client_id` used for QR approval. Android also sends its registration secret. CloudNow supplies its Apple client profile and sets the two auth headers independently. | Validate an authorized Apple registration and real cold renewal with rotated credentials, then read `/user` and the library. A successful initial QR scan does not cover renewal. Use an exact anonymous/authenticated header fixture and verify a credential never goes to artwork or a redirect. |
| 4. UDP and input | `BoosteroidNativeTransport` continues sending raw ping for periodic keepalive. `BoosteroidGamepad` registers as soon as WSS opens and omits the Android serialized initial ID. The current native recovery sends keyframe requests; Android also requests individual lost packets. | Record both UDP flows with a fake clock through the second keepalive. Exercise registration after negotiation, echoed alias/ID, late ACK and the first actual game input. Verify what the service accepts for the Apple client identity and capabilities on hardware. |
| 5. Per-game metadata and status | CloudNow now independently resolves icon/banner and carries controller, maintenance and install-and-play flags. Its installed-list path uses only the page query. Android can refresh details on selection and resolve platform IDs. | Use two store editions with one title and different IDs, a detail whose maintenance status changed, and a mixed-support multipage library. Verify the correct numeric ID reaches enqueue. |
| 6. Preserve failure identity | The current queue parser folds multiple terminal events together. Native termination, disconnect and a first-frame timeout also lose detail before display. | Check receipt of a provider termination during normal play and during cleanup. The cause should survive dismissal. Block relaunch while ownership is unresolved. |

Implementation sources: [HTTP and auth](../../CloudNow/Boosteroid/BoosteroidAPI.swift) · [Allocation and queue](../../CloudNow/Boosteroid/BoosteroidAllocation.swift) · [Player lifecycle](../../CloudNow/Boosteroid/BoosteroidPlayer.swift) · [Native control and UDP](../../CloudNow/Boosteroid/BoosteroidNativeTransport.swift) · [Gamepad](../../CloudNow/Boosteroid/BoosteroidGamepad.swift)

## CloudNow follow-up on build 20609

The repository unit plan passed 1,169 tests on the tvOS 26.5 simulator, including 678 of 678 required coverage lines. The 32 Boosteroid tests also passed on tvOS 26.2. The gateway and account fixtures use synthetic responses. The UDP check uses two local sockets and advances the sender delays independently of real ten-second intervals.

| Operation | Current implementation and verification boundary |
|---|---|
| Gateway selection | CloudNow accepts an HTTPS origin or a bare authority, preserves the explicit port and opaque query, and probes the root WSS route with a timestamped `settings/ping`. A malformed candidate leaves the returned session ID and other candidates available for routing and End. CloudNow tries the assigned gateway, then start candidates, then the gateway directory. Within each priority group it probes up to eight candidates concurrently and selects the first reply. The probe has a three-second timeout. The gateway control and End paths use the same selection logic. Actual region selection and provider probe acceptance require a live allocation. |
| Queue and teardown | Enqueue and dequeue accept 200/204, both start versions accept 200/201, and details requires 200. An ambiguous dequeue retains the journal and coordinator lease for retry. Only enqueue 400/340006 enables the legacy eligibility path. Admission requires a matching numeric app ID and a usable token. The client ignores unscoped admissions because the account socket supplies no independent attempt ID. The all-zero UUID cannot authorize a start or identify a session for End. A known VM requires its terminal last-session record and zero active sessions. For an ambiguous start without a VM ID, last-session HTTP 404 means empty history. After a 60-second settling interval, CloudNow can also retire the attempt if history is empty or ended and two consecutive authenticated live-session/active-count reads report explicit null and zero. This recovery policy has fixture coverage and needs live confirmation. |
| UDP and input | Each port sends ten raw association pings followed by JSON keepalives at ten-second intervals. A selected stream status enables physical controller discovery. Registration carries a decimal alias and initial ID zero. Only the matching ACK enables gameplay input. The synthetic tests exercise two loopback UDP ports and an extended-gamepad snapshot. Actual NAT behavior, controller response and audiovisual playback require a device session. |
| Cold renewal | The fixture rotates credentials, reuses the opaque account context, validates the same user and fetches the library. The anonymous refresh request carries the refresh token and TV client ID. A saved access token can also restore via authenticated `/user` without renewal. The Android registration fields differ, and the checkout has no verified Boosteroid registration for CloudNow on tvOS. Verify the supported Apple renewal contract and cold restore with a real account before concluding that refresh interoperates. |
| Other differences still open | Installed titles retain distinct numeric IDs, card/banner artwork, maintenance, controller support and install-to-play state. The model publishes the library after the final page, uses list metadata on detail and has no store-ID lookup. Queue terminal reasons, stream advisories, explicit activity acknowledgement, remote termination codes and stage-specific playback errors still need separate work. See the [library trace](account-library-session.md) and [error presentation review](error-presentation.md). |

## Android app links

The OS manifest exposes `StartActivity` for the launcher and the browsable `stream://boosteroid.tv` scheme. The TV channel publisher constructs `stream://boosteroid.tv/open/` and `stream://boosteroid.tv/game?id=73&eula=0` for synthetic game 73. The receiving path recognizes game, play, library, subscribe, favorite and install. Its game resolver reads an integer ID or a game name with optional platform name. These are Android navigation contracts. Wire operations still require an authenticated account and the TV launch sequence. The separate Amazon authorization callback is `amzn://com.boosteroidtv.streaming`. Source anchors are the decoded manifest, `res/values/strings.xml`, `qg`, `StartActivity` and `TouchCloudActivity.m`.
