# Android TV 20609 HTTP endpoint inventory

The [API contract](api-contract.md) explains headers, response handling, queue and playback sequencing. The [wire model dictionary](api-wire-models.md) expands each request body and response type below. The three Retrofit interfaces declare the following operations. Paths use a leading slash for readability and retain their original case. Path substitutions occur inside braces. Query and multipart fields are named in their own column. JSON requests reference the exact body model.

In the response column, `data: T` means a JSON object with a top-level `data` key. Brackets denote a list. `Void` means that the Android caller discards a success body. `LibraryResponse` and `UpdateFileResponse` are top-level objects. `Declaration only` means a scan of the two DEX smali trees found no direct interface invocation for the method. The HTTP status column records the success branches traced here. A dash means the return type is known but an exact status was not pinned for that route. Direct callers are class names from this build.

## Account access and sign-in

| Method and path | Input | Success shape | Observed success HTTP | Direct Android caller |
|---|---|---|---|---|
| `POST /api/v1/auth/login` | JSON `LoginRequest` | `data: LoginResponse` | 200 | `ka1` |
| `GET /api/v1/auth/login/{provider}/verify-token` | Path `provider: string`<br>Query `token: string`, `clientId: int`, `clientSecret: string` | `data: LoginResponse` | 200 | `na1` |
| `POST /api/v1/auth/refresh-token` | JSON `RefreshTokenRequest` | `data: RefreshTokenResponse` | 200 | `StartActivity`, `qn` |
| `POST /api/v1/auth/resend-verification-link` | JSON `ResetPasswordRequest` | `data: MessageResponse` | — | `nb` |
| `POST /api/v1/auth/password/reset` | JSON `ResetPasswordRequest` | `data: MessageResponse` | — | `StartActivity` |
| `POST /api/v1/auth/password/reset/verification` | JSON `SetPasswordRequest` | `data: MessageResponse` | — | Declaration only |
| `POST /api/v1/auth/registration` | JSON `SignUpRequest` | `data: MessageResponse` | 201 | `rs0` |
| `POST /api/v1/auth/login/qr-code/sync` | JSON `SyncQrRequest` | `data: LoginResponse` | 200 | `p1` |
| `GET /api/v1/auth/verification/{id}/{hash}` | Path `id: string`, `hash: string`<br>Query `expires: string`, `signature: string` | `data: MessageResponse` | — | Declaration only |

## Authenticated account, catalog, payments and streaming

| Method and path | Input | Success shape | Observed success HTTP | Direct Android caller |
|---|---|---|---|---|
| `POST /api/v1/user/password/change` | JSON `ChangePasswordRequest` | `data: MessageResponse` | — | Declaration only |
| `DELETE /api/v1/user/sessions` | — | `Void` | 200 | `zs` |
| `DELETE /api/v1/boostore/applications/installed/{id}` | Path `id: int` | `Void` | 204 | `sc0`, `yg1` |
| `DELETE /api/v1/user/sessions/{id}` | Path `id: int` | `Void` | — | Declaration only |
| `DELETE /api/v1/user` | Query `delete_reason: string` | `Void` | — | Declaration only |
| `POST /api/v2/streaming/session/dequeue` | — | `Void` | 200, 204 | `gx`, `j1` |
| `POST /api/v2/streaming/session/enqueue` | JSON `EnqueueRequest` | `Void` | 200, 204 | `fx`, `gx` |
| `GET /api/v1/user/sessions` | — | `data: [SessionResponse]` | 200 | `ct` |
| `GET /api/v1/streaming/user/active-sessions` | — | `data: ActiveSessions` | — | Declaration only |
| `GET /api/v1/boostore/applications` | Query `collection: int`, `platform: int`, `genre: int`, `monetizeType: string`, `controller: string`, `orderBy: string`, `page: int` | `LibraryResponse` | — | `jn`, `u50`, `v50` |
| `GET /api/v1/boostore/carousel` | — | `data: [Banner]` | — | Declaration only |
| `GET /api/v1/boostore/applications/collections` | — | `data: [Collection]` | 200 | `x50` |
| `GET /api/v1/boostore/applications/{id}` | Path `id: int`<br>Query `controller: string` | `data: GameInfo` | 200 | `qn` |
| `GET /api/v2/boostore/applications/genres` | Query `controller: string` | `data: [Genre]` | 200 | `qp1` |
| `GET /api/v1/streaming/gateways` | — | `data: [GwAddress]` | — | `aa1`, `qp1` |
| `GET /api/v1/boostore/applications/installed` | Query `platform: int`, `genre: int`, `monetizeType: string`, `controller: string`, `orderBy: string`, `page: int` | `LibraryResponse` | 200 | `bp0`, `cp0`, `gp0` |
| `GET /api/v1/streaming/user/last-session` | — | `data: LastSession` | 200 | `r50` |
| `GET /api/v2/boostore/applications/platforms` | Query `controller: string` | `data: [Platform]` | — | `qp1` |
| `GET /api/v1/streaming/user/possibility` | Query `appId: int` | `data: Possibility` | 200 | `v70` |
| `POST /api/v1/streaming/session/details` | Query `session: string` | `data: StreamingDetailsResponse` | 200 | `r71` |
| `GET /api/v1/payments/subscriptions/active` | — | `data: [SubscribeResponse]` | 200 | `TouchCloudActivity`, `jn` |
| `GET /api/v1/user` | — | `data: User` | — | `gp0`, `j1`, `jn`, `k1` |
| `PATCH /api/v1/boostore/applications/installed/{id}` | Path `id: int` | `data: GameInfo` | 200 | `sc0`, `yg1` |
| `GET /api/v1/auth/logout` | — | `Void` | 204 | `ek0` |
| `POST /api/v1/streaming/session/log` | JSON `SessionLog` | `Void` | — | `co` |
| `GET /api/v1/boostore/applications/search` | Query `name: string`, `controller: string` | `data: [Game]` | 200 | `TouchCloudActivity`, `wv` |
| `POST /api/v2/payments/amazoniap/subscription/validate` | JSON `ReceiptRequest` | `Void` | — | Declaration only |
| `POST /api/v2/streaming/session/start` | JSON `TokenRequest` | `data: StartSessionResponse` | 200, 201 | `StreamActivity` |
| `POST /api/v1/streaming/session/start` | JSON `StartStreamingRequest` | `data: UrlResponse` | 200, 201 | `StreamActivity` |
| `PATCH /api/v1/user/update/phone` | JSON `UpdatePhoneRequest` | `data: User` | — | Declaration only |
| `PATCH /api/v1/user` | JSON `UpdateUserRequest` | `data: User` | — | Declaration only |
| `POST /api/v1/user/upload/avatar` | Parts `width`, `height`, `padding_x`, `padding_y`, `avatar`, extra prebuilt multipart part (name supplied at runtime) | `data: AvatarResponse` | — | Declaration only |

## Update metadata

| Method and path | Input | Success shape | Observed success HTTP | Direct Android caller |
|---|---|---|---|---|
| `GET /android/tv/Updates.json` | — | `UpdateFileResponse` | — | Declaration only |

The updater declares a relative resource path. A production origin for this interface was not established. The avatar method is declared multipart with five named raw request-body parts and one caller-built part. The declaration does not establish a filename, content type or the name of that last part. For the library filters, nullable Retrofit arguments are omitted. The Android detail screen can send `controller=true`. The dedicated installed-shelf request starts at page 1.
