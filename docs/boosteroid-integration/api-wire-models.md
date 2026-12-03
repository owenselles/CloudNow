# Android TV 20609 wire models

Companion to the [API contract](api-contract.md). Names below are the serialized JSON keys in the supplied Android TV build. Types describe what its DTO can consume or produce. Gson can leave missing strings, objects and lists null and missing primitive fields at Java defaults. A primitive declared in bytecode does not establish that the server always sends the field. For requests, default Gson omits null reference fields. A class declaration alone does not establish that every field is set for every message.

## HTTP request bodies

| Model | Wire fields |
|---|---|
| `ChangePasswordRequest` | `new_password: string`, `new_password_confirmation: string`, `old_password: string` |
| `EnqueueRequest` | `appId: int` |
| `LoginRequest` | `client_id: int`, `client_secret: string`, `email: string`, `password: string` |
| `ReceiptRequest` | `amazonReceiptId: string`, `amazonUserId: string`, `amount: string`, `amountCurrency: string` |
| `RefreshTokenRequest` | `client_id: int`, `client_secret: string`, `refresh_token: string` |
| `ResetPasswordRequest` | `email: string` |
| `SetPasswordRequest` | `email: string`, `password: string`, `password_confirmation: string`, `token: string` |
| `SignUpRequest` | `email: string`, `password: string`, `password_confirmation: string`, `phone: string` |
| `StartStreamingRequest` | `id: int` |
| `SyncQrRequest` | `auth-code: string`, `clientId: int` |
| `TokenRequest` | `sessionToken: string` |
| `UpdatePhoneRequest` | `phone: string` |
| `UpdateUserRequest` | `day_of_birth: int`, `email: string`, `gender: string`, `month_of_birth: int`, `name: string`, `phone: string`, `social_accounts: SocialAccounts`, `year_of_birth: int` |

## HTTP responses, envelopes and nested objects

| Model | Wire fields |
|---|---|
| `ActiveSessions` | `active_sessions: int` |
| `ArtifactType` | `kind: string`, `type: string` |
| `AvatarResponse` | `avatar: string` |
| `Banner` | `appId: int`, `backgroundColor: string`, `backgroundImage: string`, `buttonText: string`, `external: bool`, `id: int`, `logo: string`, `mobileImage: string`, `subtitle: string`, `subtitleColor: string`, `title: string`, `url: string` |
| `BillingPlan` | `description: string`, `interval: string`, `paymentSystemTitle: string`, `period: int`, `title: string` |
| `BillingTariff` | `amount: string`, `content: string`, `title: string` |
| `CarouselItem` | `boosteroidApp: int`, `external: bool`, `htmlBanner: string`, `htmlModal: string`, `id: int`, `img: string`, `text: string`, `title: string`, `url: string` |
| `Collection` | `description: string`, `footerHint: string`, `headerHint: string`, `id: int`, `name: string` |
| `CommonErrorResponse` | `error_code: int`, `error_message: string` |
| `CommonListResponse` | `data: T[]` |
| `CommonObjectResponse` | `data: T` |
| `ElementsItem` | `attributes: any JSON[]`, `filters: any JSON[]`, `forceUpdate: bool`, `outputFile: string`, `type: string`, `versionCode: int`, `versionName: string` |
| `Game` | `bannerImage: string`, `controller: bool`, `createdAt: int64`, `descriptionUrl: string`, `genre: int[]`, `icon: string`, `id: int`, `installed: bool`, `keyboard: bool`, `maintenance: bool`, `monetizeType: string`, `mouse: bool`, `name: string`, `platform: int[]`, `publisher: string`, `saveType: string`, `underEula: bool` |
| `GameInfo` | `ageLimit: int`, `applicationLink: string`, `bannerImage: string`, `collection: string`, `controller: bool`, `cost: string`, `description: string`, `descriptionUrl: string`, `enabled: bool`, `genre: int[]`, `icon: string`, `id: int`, `images: string[]`, `installed: bool`, `keyboard: bool`, `maintenance: bool`, `monetizeType: string`, `mouse: bool`, `name: string`, `platform: int[]`, `popularity: int`, `publisher: string`, `relatedApps: Game[]`, `releaseDate: string`, `saveType: string`, `trailers: Trailer[]`, `type: string`, `underEula: bool` |
| `Genre` | `icon: string`, `id: int`, `name: string` |
| `GwAddress` | `address: string`, `priority: bool` |
| `LastSession` | `appId: int`, `sessionId: string`, `status: string` |
| `LibraryResponse` | `data: Game[]`, `meta: Meta` |
| `LoginResponse` | `access_token: string`, `expires_in: string`, `refresh_token: string`, `session_id: string`, `user: User`, `user_data: string` |
| `MessageResponse` | `message: string` |
| `Meta` | `current_page: int`, `last_page: int` |
| `Platform` | `icon: string`, `id: int`, `name: string` |
| `Possibility` | `possibility: int` |
| `QueryStringResponse` | `applicationName: string`, `idleTimeout: int`, `nickName: string`, `userId: int` |
| `RefreshTokenResponse` | `access_token: string`, `expires_in: string`, `refresh_token: string` |
| `SessionLog` | `message: string`, `sessionId: string` |
| `SessionResponse` | `browser: string`, `city: string`, `country: string`, `createdAt: string`, `currentSession: bool`, `device: string`, `ip: string`, `platform: string`, `sessionId: int` |
| `SettingsUdp` | `action: string`, `audioport: int`, `ip: string`, `type: string`, `videoport: int` |
| `SocialAccounts` | `facebook: string` |
| `SortItem` | `id: int`, `name: string` |
| `StartSessionResponse` | `gateways: GwAddress[]`, `sessionId: string`, `status: string` |
| `StreamingDetailsResponse` | `gw: string`, `platformUid: string`, `queryString: string`, `showAd: bool`, `userHasActiveSubscriptions: bool`, `userId: int`, `vmTimeSeconds: int` |
| `SubscribeResponse` | `amount: string`, `amountCurrency: string`, `billingPlan: BillingPlan`, `billingTariff: BillingTariff`, `isActive: bool`, `isLive: bool`, `lastPaymentDatetime: string`, `nextPaymentDatetime: string`, `status: string`, `subscriptionId: int`, `userId: int` |
| `Trailer` | `embedded_provider: string`, `url: string` |
| `UpdateFileResponse` | `applicationId: string`, `artifactType: ArtifactType`, `elementType: string`, `elements: ElementsItem[]`, `variantName: string`, `version: int` |
| `UrlResponse` | `url: string` |
| `User` | `avatar: string`, `dayOfBirth: int`, `email: string`, `firstName: string`, `gender: string`, `id: int`, `isActive: bool`, `lastName: string`, `monthOfBirth: int`, `name: string`, `phone: string`, `socialAccounts: SocialAccounts`, `timeLeft: string`, `yearOfBirth: int` |

## WebSocket message models

| Model | Wire fields |
|---|---|
| `Clipboard` | `action: string`, `text: string`, `type: string` |
| `CommonModel` | `action: string`, `type: string`, `value: any JSON` |
| `DxgcapStatsModel` | `action: string`, `params: ParamsModel`, `type: string`, `value: string` |
| `ParamsModel` | `bitrate_max: int`, `codec: string`, `framerate_max: int`, `gpu: string`, `hdr: bool`, `proto: int`, `type: string`, `ver: string` |
| `QueueStateModel` | `appId: int`, `eta: int`, `position: int` |
| `ScreenModel` | `height: int`, `width: int` |
| `ServerTimeMessage` | `action: string`, `time: int64`, `type: string`, `value: string` |
| `SetStatusModel` | `codec: string`, `framerate: number`, `hdr: bool`, `mouse_drv: bool`, `proto: number`, `svc: number` |
| `StartQueueModel` | `appId: int`, `token: string` |
| `TerminatingPacket` | `action: string`, `code: string`, `icon: string`, `title: string`, `type: string`, `value: string` |
| `UnavailableQueueModel` | `reason: string` |
| `VisibleModel` | `action: string`, `is_visible: bool`, `type: string` |

## Controller, pointer and keyboard models

| Model | Wire fields |
|---|---|
| `AxesPacket` | `action: string`, `axes: int`, `id: int`, `time: any JSON`, `type: string`, `value: int` |
| `ButtonPacket` | `action: string`, `button: int`, `id: int`, `time: any JSON`, `type: string`, `value: byte` |
| `Controller` | `action: string`, `id: int`, `name: string`, `type: string` |
| `CursorControl` | `action: string`, `control: bool`, `type: string` |
| `CursorDraw` | `action: string`, `draw: bool`, `type: string` |
| `CursorMissed` | `action: string`, `name: string`, `type: string` |
| `CursorMove` | `X: number`, `Y: number`, `action: string`, `isVisible: bool`, `offsetX: int`, `offsetY: int`, `type: string` |
| `CursorState` | `action: string`, `isVisible: bool`, `name: string`, `resource: string`, `type: string` |
| `InitKeyboard` | `CapslockState: bool`, `NumlockState: bool`, `action: string`, `LAltBtnState: bool`, `LCtrlBtnState: bool`, `LShiftBtnState: bool`, `RAltBtnState: bool`, `RCtrlBtnState: bool`, `RShiftBtnState: bool`, `type: string` |
| `InitMouse` | `action: string`, `LeftBtnState: bool`, `MiddleBtnState: bool`, `RightBtnState: bool`, `type: string` |
| `KeyPacket` | `action: string`, `code: int`, `from_udp: any JSON`, `id_cmd: any JSON`, `isPressed: bool`, `time: any JSON`, `type: string` |
| `MouseBtnPacket` | `action: string`, `btn: int`, `isPressed: bool`, `time: any JSON`, `type: string` |
| `MouseWheel` | `action: string`, `deltaY: int`, `type: string` |
| `PadPacket` | `action: string`, `hat: int`, `id: int`, `time: any JSON`, `type: string` |
| `TouchPacket` | `X: double`, `Y: double`, `action: string`, `from_udp: any JSON`, `id_cmd: any JSON`, `isVisible: bool`, `offsetX: int`, `offsetY: int`, `time: any JSON`, `type: string` |
| `Vibrator` | `action: string`, `id: int`, `left: int`, `right: int`, `type: string` |

The request models for password sign-in and refresh include Android registration fields. The field inventory omits credential values. For keyboard and pointer classes, consult the actual sender before treating a model field as active on a physical gamepad.
