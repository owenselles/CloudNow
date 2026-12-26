import CoreFoundation
import Foundation
import os.log

private nonisolated let cloudMatchLog = Logger(subsystem: "com.owenselles.CloudNow2", category: "CloudMatch")
/// Same subsystem/category as cloudMatchLog, used only for `isEnabled(type:)` so the
/// verbose connection-info dumps skip their JSON work unless debug logging is on.
private nonisolated let cloudMatchOSLog = OSLog(subsystem: "com.owenselles.CloudNow2", category: "CloudMatch")

// MARK: - CloudMatch Headers

/// Shared GFN request headers, also used by `ServerInfoClient` for `/v2/serverInfo`.
nonisolated func gfnHeaders(token: String, clientId: String, deviceId: String, includeOrigin: Bool = true) -> [String: String] {
    var h: [String: String] = [
        "User-Agent": NVIDIAAuth.userAgent,
        "Authorization": "GFNJWT \(token)",
        "Accept": "application/json",
        "Content-Type": "application/json",
        "nv-browser-type": "CHROME",
        "nv-client-id": clientId,
        // Select WebRTC transport while preserving the native client identity used
        // by session payloads and membership capability requests.
        "nv-client-streamer": "WEBRTC",
        "nv-client-type": "NATIVE",
        "nv-client-version": NVIDIAAuth.gfnClientVersion,
        "nv-device-make": "UNKNOWN",
        "nv-device-model": "UNKNOWN",
        "nv-device-os": "WINDOWS",
        "nv-device-type": "DESKTOP",
        "x-device-id": deviceId,
    ]
    if includeOrigin {
        h["Origin"] = NVIDIAAuth.webOrigin
        h["Referer"] = NVIDIAAuth.webReferer
    }
    return h
}

// MARK: - CloudMatch Response Types

private nonisolated struct CloudMatchResponse: Decodable {
    let requestStatus: RequestStatus?
    let session: SessionPayload?
    struct RequestStatus: Decodable {
        let statusCode: Int
        let statusDescription: String?
    }

    struct SessionPayload: Decodable {
        let sessionId: String
        let status: Int
        let gpuType: String?
        let queuePosition: Int?
        let seatSetupStep: Int?
        let seatSetupInfo: SeatSetupInfo?
        let sessionProgress: SessionProgress?
        let progressInfo: SessionProgress?
        let connectionInfo: [ConnectionInfo]?
        let iceServerConfiguration: IceServerConfig?
        let sessionControlInfo: SessionControlInfo?

        var resolvedQueuePosition: Int? {
            queuePosition ?? seatSetupInfo?.queuePosition ?? sessionProgress?.queuePosition ?? progressInfo?.queuePosition
        }

        var resolvedSeatSetupStep: Int? {
            seatSetupStep ?? seatSetupInfo?.seatSetupStep
        }

        /// Estimated time remaining for queue/setup, in milliseconds (0 when unknown).
        var resolvedSeatSetupEtaMs: Int? {
            guard let eta = seatSetupInfo?.seatSetupEta, eta > 0 else { return nil }
            return eta
        }

        struct SeatSetupInfo: Decodable {
            let queuePosition: Int?
            let seatSetupStep: Int?
            let seatSetupEta: Int?
        }

        struct SessionProgress: Decodable {
            let queuePosition: Int?
        }

        struct ConnectionInfo: Decodable {
            let usage: Int
            let ip: AnyCodableString?
            let port: Int
            let resourcePath: String?
        }

        struct IceServerConfig: Decodable {
            let iceServers: [RawIceServer]?
            struct RawIceServer: Decodable {
                let urls: AnyCodableStringArray
                let username: String?
                let credential: String?
            }
        }

        struct SessionControlInfo: Decodable {
            let ip: AnyCodableString?
        }
    }
}

/// Ad action codes sent to CloudMatch
nonisolated enum AdAction: Int {
    case start = 1
    case pause = 2
    case resume = 3
    case finish = 4
    case cancel = 5
}

/// GFN API returns ip as a string, array of strings, 32-bit integer, or {"value": ...} object
private nonisolated struct AnyCodableString: Decodable {
    let value: String?
    init(from decoder: Decoder) throws {
        // Nested object: {"value": "80.84.170.152"} or {"value": 1345682432}
        struct Nested: Decodable { let value: AnyCodableString? }
        if let nested = try? Nested(from: decoder), let v = nested.value?.value {
            value = v
            return
        }
        // Integer IP (32-bit big-endian, e.g. 1345682432 → "80.84.170.152")
        if let intVal = try? UInt32(from: decoder) {
            let b1 = (intVal >> 24) & 0xFF
            let b2 = (intVal >> 16) & 0xFF
            let b3 = (intVal >> 8) & 0xFF
            let b4 = intVal & 0xFF
            value = "\(b1).\(b2).\(b3).\(b4)"
            return
        }
        // String array or plain string
        if let arr = try? [String](from: decoder) {
            value = arr.first
        } else {
            value = try? String(from: decoder)
        }
    }
}

private nonisolated struct AnyCodableStringArray: Decodable {
    let values: [String]
    init(from decoder: Decoder) throws {
        if let arr = try? [String](from: decoder) {
            values = arr
        } else if let single = try? String(from: decoder) {
            values = [single]
        } else {
            values = []
        }
    }
}

/// CloudMatch returns application IDs as either JSON strings or integers. Unlike
/// `AnyCodableString`, numeric values here are identifiers, not packed IPv4 addresses.
private nonisolated struct AnyCodableIdentifier: Decodable {
    let value: String?

    init(from decoder: Decoder) throws {
        struct Nested: Decodable {
            let value: AnyCodableIdentifier?
        }

        if let nested = try? Nested(from: decoder), let nestedValue = nested.value?.value {
            value = nestedValue
        } else if let stringValue = try? String(from: decoder) {
            value = stringValue
        } else if let integerValue = try? UInt64(from: decoder) {
            value = String(integerValue)
        } else if let integerValue = try? Int64(from: decoder) {
            value = String(integerValue)
        } else {
            value = nil
        }
    }
}

private nonisolated struct GetSessionsResponse: Decodable {
    let requestStatus: RequestStatus
    let sessions: [SessionEntry]?
    struct RequestStatus: Decodable {
        let statusCode: Int
        let statusDescription: String?
    }

    struct SessionEntry: Decodable {
        let sessionId: String
        let status: Int
        let sessionRequestData: SessionRequestData?
        let connectionInfo: [ConnEntry]?
        let sessionControlInfo: CtrlEntry?

        struct SessionRequestData: Decodable { let appId: AnyCodableIdentifier? }
        struct ConnEntry: Decodable { let ip: AnyCodableString?; let port: Int?; let usage: Int?; let resourcePath: String? }
        struct CtrlEntry: Decodable { let ip: AnyCodableString? }
    }
}

// MARK: - Session Request Body

private nonisolated func resolutionPixels(for settings: StreamSettings) -> (width: Int, height: Int) {
    let resolutionParts = settings.resolution.split(separator: "x")
    let width = Int(resolutionParts.first ?? "1920") ?? 1920
    let height = Int(resolutionParts.last ?? "1080") ?? 1080
    return (width, height)
}

private nonisolated func cloudMatchSurroundAudioInfo(channels: Int) -> Int {
    // GameStream packs (channelMask << 16) | channels. Standard masks: 5.1 = 0x3F,
    // 7.1 = 0x63F (front, center, LFE, back and side speakers). See Limelight.h:
    // https://github.com/moonlight-stream/moonlight-common-c/blob/master/src/Limelight.h
    // Probe-verified: with 5.1 the server offers multiopus/48000/6 instead of stereo opus.
    switch channels {
    case 8: (0x63F << 16) | 8
    case 6: (0x3F << 16) | 6
    default: 0 // Preserve the server's stereo default.
    }
}

private nonisolated func buildSessionRequestBody(
    _ input: SessionCreateRequest,
    color: StreamColorRequest,
    deviceId: String,
    subSessionId: String,
    timezoneOffsetMilliseconds: Int
) -> [String: Any] {
    let (width, height) = resolutionPixels(for: input.settings)
    let audioChannels = input.settings.audioFormat.resolvedChannelCount

    return [
        "sessionRequestData": [
            "appId": input.appId,
            "internalTitle": input.internalTitle as Any,
            "availableSupportedControllers": [],
            "networkTestSessionId": NSNull(),
            "parentSessionId": NSNull(),
            "clientIdentification": "GFN-PC",
            "deviceHashId": deviceId,
            "clientVersion": "30.0",
            "sdkVersion": "1.0",
            "streamerVersion": 1,
            "clientPlatformName": "windows",
            "clientRequestMonitorSettings": [[
                "monitorId": 0,
                "positionX": 0,
                "positionY": 0,
                "widthInPixels": width,
                "heightInPixels": height,
                "framesPerSecond": input.settings.fps,
                "sdrHdrMode": cloudMatchSdrHdrMode(color),
                "displayData": cloudMatchDisplayData(color),
                "hdr10PlusGamingData": NSNull(),
                "dpi": 100,
            ]],
            "useOps": true,
            // Channel count, like the official client (audioMode = audioChannelCount).
            // surroundAudioInfo alone only switches the TRANSPORT to multiopus; audioMode
            // configures the rig's audio endpoint — leaving it at 2 makes games render
            // stereo, so the rear channels of a negotiated 5.1 stream stay silent.
            "audioMode": audioChannels,
            "metaData": [
                ["key": "SubSessionId", "value": subSessionId],
                ["key": "wssignaling", "value": "1"],
                ["key": "GSStreamerType", "value": "WebRTC"],
                ["key": "networkType", "value": "Unknown"],
                ["key": "ClientImeSupport", "value": "0"],
                ["key": "clientPhysicalResolution", "value": "{\"horizontalPixels\":\(width),\"verticalPixels\":\(height)}"],
                ["key": "surroundAudioInfo", "value": "\(audioChannels)"],
            ],
            "sdrHdrMode": cloudMatchSdrHdrMode(color),
            "clientDisplayHdrCapabilities": cloudMatchDisplayCapabilities(color),
            "surroundAudioInfo": cloudMatchSurroundAudioInfo(channels: audioChannels),
            "remoteControllersBitmap": 0,
            "clientTimezoneOffset": timezoneOffsetMilliseconds,
            "enhancedStreamMode": 1,
            "appLaunchMode": input.settings.appLaunchMode.cloudMatchValue,
            "secureRTSPSupported": false,
            "partnerCustomData": "",
            "accountLinked": input.accountLinked,
            "enablePersistingInGameSettings": input.settings.persistInGameSettings,
            "userAge": 26,
            // Codec preference and max bitrate deliberately stay out of CloudMatch
            // session JSON. SDP answer munging owns both through SDPMunger so there
            // is one negotiation source of truth.
            "requestedStreamingFeatures": [
                "reflex": input.settings.fps >= 120,
                "bitDepth": cloudMatchBitDepth(color),
                "cloudGsync": false,
                "enabledL4S": input.settings.enableL4S,
                "profile": 0,
                "fallbackToLogicalResolution": false,
                "chromaFormat": cloudMatchChromaFormat(color),
                "prefilterMode": 0,
                "prefilterSharpness": 0,
                "prefilterNoiseReduction": 0,
                "hudStreamingMode": 0,
            ],
        ],
    ]
}

private nonisolated func buildResumeSessionRequestData(
    appId: String?,
    settings: StreamSettings,
    deviceId: String,
    subSessionId: String,
    timezoneOffsetMilliseconds: Int,
    acceptedSdrHdrMode: Int
) -> [String: Any] {
    // RESUME attaches the existing allocation and preserves its accepted dynamic range.
    // Resending monitor settings or requested features renegotiates quality and can be
    // rejected with INTERNAL_ERROR 8A8C0000. Keep the existing minimal attachment body.
    let audioChannels = settings.audioFormat.resolvedChannelCount
    var requestData: [String: Any] = [
        "audioMode": audioChannels,
        "remoteControllersBitmap": 0,
        "sdrHdrMode": acceptedSdrHdrMode,
        "networkTestSessionId": NSNull(),
        "availableSupportedControllers": [],
        "clientVersion": "30.0",
        "deviceHashId": deviceId,
        "internalTitle": NSNull(),
        "clientPlatformName": "windows",
        "metaData": [
            ["key": "SubSessionId", "value": subSessionId],
            ["key": "wssignaling", "value": "1"],
            ["key": "GSStreamerType", "value": "WebRTC"],
            ["key": "networkType", "value": "Unknown"],
            ["key": "ClientImeSupport", "value": "0"],
            ["key": "surroundAudioInfo", "value": "\(audioChannels)"],
        ],
        "surroundAudioInfo": cloudMatchSurroundAudioInfo(channels: audioChannels),
        "clientTimezoneOffset": timezoneOffsetMilliseconds,
        "clientIdentification": "GFN-PC",
        "parentSessionId": NSNull(),
        "streamerVersion": 1,
        "appLaunchMode": settings.appLaunchMode.cloudMatchValue,
        "sdkVersion": "1.0",
        "enhancedStreamMode": 1,
        "useOps": true,
        "clientDisplayHdrCapabilities": NSNull(),
        "accountLinked": true,
        "partnerCustomData": "",
        "enablePersistingInGameSettings": settings.persistInGameSettings,
        "secureRTSPSupported": false,
        "userAge": 26,
    ]
    if let appId, let appIdInt = Int(appId) {
        requestData["appId"] = appIdInt
    }
    return requestData
}

private nonisolated func cloudMatchSdrHdrMode(_ color: StreamColorRequest) -> Int {
    color.hdrRequested ? 1 : 0
}

private nonisolated func cloudMatchBitDepth(_ color: StreamColorRequest) -> Int {
    // CloudMatch has historically used 0 for 8-bit and 1 for 10-bit in this client.
    color.bitDepth >= 10 ? 1 : 0
}

private nonisolated func cloudMatchChromaFormat(_ color: StreamColorRequest) -> Int {
    color.chromaFormat ?? ChromaFormat.yuv420.cloudMatchValue
}

private nonisolated func cloudMatchDisplayData(_ color: StreamColorRequest) -> Any {
    guard let capabilities = color.displayCapabilities else { return NSNull() }
    return [
        "desiredContentMaxLuminance": capabilities.desiredContentMaxLuminance,
        "desiredContentMinLuminance": capabilities.desiredContentMinLuminance,
        "desiredContentMaxFrameAverageLuminance": capabilities.desiredContentMaxFrameAverageLuminance,
    ]
}

private nonisolated func cloudMatchDisplayCapabilities(_ color: StreamColorRequest) -> Any {
    guard let capabilities = color.displayCapabilities else { return NSNull() }
    return [
        "version": 1,
        "hdrEdrSupportedFlagsInUint32": capabilities.hdrEdrSupportedFlags,
        "staticMetadataDescriptorId": 0,
    ]
}

// MARK: - Signaling URL Resolution

private nonisolated func resolveSignalingUrl(serverIp: String, resourcePath: String) -> String {
    if resourcePath.hasPrefix("rtsps://") || resourcePath.hasPrefix("rtsp://") {
        let withoutScheme = resourcePath.hasPrefix("rtsps://")
            ? String(resourcePath.dropFirst("rtsps://".count))
            : String(resourcePath.dropFirst("rtsp://".count))
        let host = withoutScheme.components(separatedBy: ":").first?
            .components(separatedBy: "/").first
        if let host = normalizedRigHost(host) {
            return "wss://\(host)/nvst/"
        }
    }
    if resourcePath.hasPrefix("wss://") {
        return resourcePath
    }
    if resourcePath.hasPrefix("/") {
        return "wss://\(serverIp):443\(resourcePath)"
    }
    return "wss://\(serverIp):443/nvst/"
}

private nonisolated func hostFromResourcePath(_ resourcePath: String?) -> String? {
    guard let resourcePath, !resourcePath.isEmpty, !resourcePath.hasPrefix("/") else { return nil }
    return URL(string: resourcePath)?.host
}

/// Returns a usable rig host, or nil for blanks and the ".cloudmatchbeta.nvidiagrid.net"
/// placeholder WebRTC sessions report until a rig is assigned.
private nonisolated func normalizedRigHost(_ value: String?) -> String? {
    guard let host = value?.trimmingCharacters(in: .whitespacesAndNewlines),
          !host.isEmpty, !host.hasPrefix(".")
    else { return nil }
    return host
}

/// Resolves a connection entry's host from its explicit IP, then its resource path.
private nonisolated func rigHost(ip: String?, resourcePath: String?) -> String? {
    normalizedRigHost(ip) ?? normalizedRigHost(hostFromResourcePath(resourcePath))
}

private nonisolated func reportedSdrHdrMode(in data: Data) -> Int? {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let session = root["session"] as? [String: Any],
          let monitors = session["monitorSettings"] as? [Any],
          let monitor = monitors.first as? [String: Any],
          let number = monitor["sdrHdrMode"] as? NSNumber,
          CFGetTypeID(number) != CFBooleanGetTypeID(),
          let mode = Int(exactly: number.doubleValue), (0 ... 2).contains(mode)
    else { return nil }
    return mode
}

// MARK: - CloudMatchClient

actor CloudMatchClient {
    private static let defaultBase = "https://prod.cloudmatchbeta.nvidiagrid.net"

    private let transport: any HTTPTransport
    private let uuid: @Sendable () -> UUID
    private let deviceId: @Sendable () -> String
    private let now: @Sendable () -> Date
    private let timezoneOffsetMilliseconds: @Sendable () -> Int
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private var lastAcceptedSdrHdrSessionId: String?
    private var lastAcceptedSdrHdrMode: Int?
    private var lastColorRequest: GFNSessionColorRequest?

    init(
        resuming session: SessionInfo? = nil,
        transport: any HTTPTransport = URLSessionHTTPTransport(configuration: .ephemeral),
        uuid: @escaping @Sendable () -> UUID = UUID.init,
        deviceId: @escaping @Sendable () -> String = GFNDeviceIdentity.stableDeviceId,
        now: @escaping @Sendable () -> Date = Date.init,
        timezoneOffsetMilliseconds: @escaping @Sendable () -> Int = {
            TimeZone.current.secondsFromGMT() * 1000
        },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = {
            try await Task.sleep(for: .seconds($0))
        }
    ) {
        self.transport = transport
        self.uuid = uuid
        self.deviceId = deviceId
        self.now = now
        self.timezoneOffsetMilliseconds = timezoneOffsetMilliseconds
        self.sleep = sleep
        lastAcceptedSdrHdrSessionId = session?.sessionId
        lastAcceptedSdrHdrMode = session?.acceptedSdrHdrMode
        lastColorRequest = session?.colorRequest
    }

    private func validateHTTPStatus(_ response: URLResponse, data: Data, context: String) throws {
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard statusCode == 200 else {
            let raw = redactedHTTPBody(data)
            throw CloudMatchError.requestFailed(context: context, message: raw)
        }
    }

    private func validateAPIStatus(_ payload: CloudMatchResponse, context: String) throws {
        guard let status = payload.requestStatus else {
            throw CloudMatchError.apiStatus(context: context, statusCode: -1, description: "Missing requestStatus")
        }
        guard status.statusCode == 1 else {
            throw CloudMatchError.apiStatus(
                context: context,
                statusCode: status.statusCode,
                description: status.statusDescription
            )
        }
    }

    private func validateAPIStatus(_ payload: GetSessionsResponse, context: String) throws {
        guard payload.requestStatus.statusCode == 1 else {
            throw CloudMatchError.apiStatus(
                context: context,
                statusCode: payload.requestStatus.statusCode,
                description: payload.requestStatus.statusDescription
            )
        }
    }

    private func shouldRepollThroughResolvedServer(currentBase: String, resolvedServer: String) -> Bool {
        guard !resolvedServer.isEmpty,
              let currentHost = URLComponents(string: currentBase)?.host?.lowercased()
        else { return false }
        let resolvedHost = resolvedServer.lowercased()
        return currentHost != resolvedHost
    }

    // MARK: Create Session

    func createSession(_ input: SessionCreateRequest) async throws -> SessionInfo {
        let clientId = uuid().uuidString
        let deviceId = deviceId()
        let preferredBase = input.streamingBaseUrl.map {
            $0.hasSuffix("/") ? String($0.dropLast()) : $0
        } ?? Self.defaultBase
        let fallbackBase = Self.defaultBase
        let requestedRoutingZoneUrl = normalizedRoutingZoneUrl(input.routingZoneUrl)

        let color = input.settings.colorRequest(
            localCapabilities: input.localVideoCapabilities,
            accountAllowsHDR: input.accountAllowsHDR
        )
        let body = buildSessionRequestBody(
            input,
            color: color,
            deviceId: deviceId,
            subSessionId: uuid().uuidString,
            timezoneOffsetMilliseconds: timezoneOffsetMilliseconds()
        )
        let bodyData = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        cloudMatchLog.debug("[CloudMatch] bodySize: \(bodyData.count, privacy: .public) bytes")
        cloudMatchLog.debug("[CloudMatch] createSession languageCode=\(input.settings.effectiveGameLanguage, privacy: .public) keyboardLayout=\(input.settings.keyboardLayout, privacy: .public)")
        var headers = gfnHeaders(token: input.token, clientId: clientId, deviceId: deviceId, includeOrigin: true)
        // Allocate the native feature envelope, then claim the ready session with
        // WebRTC before connecting. A WebRTC allocation drops native capabilities.
        headers["nv-client-streamer"] = "NVIDIA-CLASSIC"
        let queryItems = [
            URLQueryItem(name: "keyboardLayout", value: input.settings.keyboardLayout),
            URLQueryItem(name: "languageCode", value: input.settings.effectiveGameLanguage),
        ]

        let bases: [String] = if input.skipNvidiaFallback {
            [preferredBase]
        } else {
            preferredBase == fallbackBase ? [preferredBase] : [preferredBase, fallbackBase]
        }
        var lastError: Error?

        for base in bases {
            let params = URLComponents(string: "\(base)/v2/session")!.url!
                .appending(queryItems: queryItems)
            var request = URLRequest(url: params)
            request.httpMethod = "POST"
            for (k, v) in headers {
                request.setValue(v, forHTTPHeaderField: k)
            }
            request.setValue("\(bodyData.count)", forHTTPHeaderField: "Content-Length")
            request.httpBody = bodyData
            cloudMatchLog.debug("[CloudMatch] createSession POST \(params, privacy: .private), appId=\(input.appId, privacy: .public)")

            let (data, resp) = try await transport.data(for: request)
            let statusCode = (resp as? HTTPURLResponse)?.statusCode ?? -1
            cloudMatchLog.debug("[CloudMatch] createSession response: HTTP \(statusCode, privacy: .public)")
            if statusCode == 200 {
                let payload = try JSONDecoder().decode(CloudMatchResponse.self, from: data)
                try validateAPIStatus(payload, context: "createSession")
                let routingZoneUrl: String? = if base == preferredBase {
                    requestedRoutingZoneUrl ?? normalizedRoutingZoneUrl(base)
                } else {
                    nil
                }
                return try toSessionInfo(
                    base: base,
                    routingZoneUrl: routingZoneUrl,
                    payload: payload,
                    rawData: data,
                    clientId: clientId,
                    deviceId: deviceId,
                    colorRequest: .allocation(color)
                )
            }
            let raw = redactedHTTPBody(data)
            cloudMatchLog.warning("[CloudMatch] createSession failed: HTTP \(statusCode, privacy: .public) body: \(raw.prefix(500), privacy: .private)")
            // Clean up phantom session the server allocated despite the error
            if let errPayload = try? JSONDecoder().decode(CloudMatchResponse.self, from: data),
               let session = errPayload.session,
               !session.sessionId.isEmpty
            {
                let sid = session.sessionId
                cloudMatchLog.debug("[CloudMatch] cleaning phantom session \(sid, privacy: .private)")
                try? await stopSession(
                    sessionId: sid,
                    token: input.token,
                    base: input.cleanupBase ?? base,
                    serverIp: input.cleanupBase.flatMap { _ in
                        normalizedControlServerIp(session.sessionControlInfo?.ip?.value)
                            ?? URL(string: base)?.host
                    },
                    clientId: clientId,
                    deviceId: deviceId
                )
            }
            lastError = CloudMatchError.sessionCreateFailed(raw)
        }
        throw lastError ?? CloudMatchError.sessionCreateFailed("No CloudMatch endpoint was available.")
    }

    // MARK: Poll Session

    func pollSession(
        sessionId: String,
        token: String,
        base: String,
        serverIp: String?,
        routingZoneUrl: String? = nil,
        clientId: String,
        deviceId: String
    ) async throws -> SessionInfo {
        let effectiveBase = serverIp.map { "https://\($0)" } ?? base
        let url = URL(string: "\(effectiveBase)/v2/session/\(sessionId)")!
        var request = URLRequest(url: url)
        for (k, v) in gfnHeaders(token: token, clientId: clientId, deviceId: deviceId, includeOrigin: false) {
            request.setValue(v, forHTTPHeaderField: k)
        }
        let (data, response) = try await transport.data(for: request)
        try validateHTTPStatus(response, data: data, context: "pollSession")
        let payload = try JSONDecoder().decode(CloudMatchResponse.self, from: data)
        try validateAPIStatus(payload, context: "pollSession")
        let sessionInfo = try toSessionInfo(
            base: effectiveBase,
            routingZoneUrl: routingZoneUrl,
            payload: payload,
            rawData: data,
            clientId: clientId,
            deviceId: deviceId
        )
        if serverIp == nil,
           sessionInfo.status == 2 || sessionInfo.status == 3,
           shouldRepollThroughResolvedServer(currentBase: effectiveBase, resolvedServer: sessionInfo.serverIp)
        {
            return try await pollSession(
                sessionId: sessionId,
                token: token,
                base: base,
                serverIp: sessionInfo.serverIp,
                routingZoneUrl: routingZoneUrl ?? sessionInfo.zone,
                clientId: clientId,
                deviceId: deviceId
            )
        }
        return sessionInfo
    }

    // MARK: Stop Session

    func stopSession(
        sessionId: String,
        token: String,
        base: String,
        serverIp: String? = nil,
        clientId: String? = nil,
        deviceId: String? = nil
    ) async throws {
        try Task.checkCancellation()
        let effectiveBase = serverIp.map { "https://\($0)" } ?? base
        let url = URL(string: "\(effectiveBase)/v2/session/\(sessionId)")!
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 5
        let lifecycleClientId = clientId ?? uuid().uuidString
        let stableDeviceId = deviceId ?? self.deviceId()
        for (k, v) in gfnHeaders(
            token: token,
            clientId: lifecycleClientId,
            deviceId: stableDeviceId,
            includeOrigin: false
        ) {
            request.setValue(v, forHTTPHeaderField: k)
        }
        let (data, response) = try await transport.data(for: request)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
        if statusCode == 404 || statusCode == 410 {
            return
        }
        guard (200 ..< 300).contains(statusCode) else {
            throw CloudMatchError.requestFailed(
                context: "stopSession",
                message: "HTTP \(statusCode): \(redactedHTTPBody(data))"
            )
        }
        if !data.isEmpty {
            let payload = try JSONDecoder().decode(CloudMatchResponse.self, from: data)
            try validateAPIStatus(payload, context: "stopSession")
        }

        // Individual session records can linger after shutdown. Confirm against the
        // provider's authoritative active list, not the media/control endpoint.
        request.url = URL(string: "\(base)/v2/session")!
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 5
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        for attempt in 0 ..< 15 {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { break }
            let (data, response) = try await transport.data(for: request)
            try validateHTTPStatus(response, data: data, context: "stopSession")
            let payload = try JSONDecoder().decode(GetSessionsResponse.self, from: data)
            try validateAPIStatus(payload, context: "stopSession")
            guard let sessions = payload.sessions else {
                throw CloudMatchError.missingSession(context: "stopSession")
            }
            if !sessions.contains(where: { $0.sessionId == sessionId }) {
                cloudMatchLog.info("[CloudMatch] cleanup confirmed: session absent from active list")
                return
            }
            if attempt < 14 {
                try await sleep(2)
            }
        }
        throw CloudMatchError.sessionStopTimedOut
    }

    // MARK: Active Sessions

    func getActiveSessions(token: String, base: String) async throws -> [ActiveSessionInfo] {
        let url = URL(string: "\(base)/v2/session")!
        var request = URLRequest(url: url)
        let clientId = uuid().uuidString
        let deviceId = deviceId()
        let headers = gfnHeaders(token: token, clientId: clientId, deviceId: deviceId, includeOrigin: false)
        for (k, v) in headers {
            request.setValue(v, forHTTPHeaderField: k)
        }
        let (data, resp) = try await transport.data(for: request)
        let httpStatus = (resp as? HTTPURLResponse)?.statusCode ?? -1
        cloudMatchLog.debug("[CloudMatch] getActiveSessions HTTP \(httpStatus, privacy: .public), \(data.count, privacy: .public) bytes")
        if cloudMatchOSLog.isEnabled(type: .debug), let raw = String(data: data, encoding: .utf8) {
            cloudMatchLog.debug("[CloudMatch] getActiveSessions raw: \(raw.prefix(500), privacy: .private)")
        }
        try validateHTTPStatus(resp, data: data, context: "getActiveSessions")
        let decoded = try JSONDecoder().decode(GetSessionsResponse.self, from: data)
        try validateAPIStatus(decoded, context: "getActiveSessions")
        guard let sessions = decoded.sessions else {
            throw CloudMatchError.missingSession(context: "getActiveSessions")
        }
        return sessions.filter { $0.status == 1 || $0.status == 2 || $0.status == 3 }.map { entry in
            let appId = entry.sessionRequestData?.appId?.value
            let sigConn = entry.connectionInfo?.first { $0.usage == 14 }
            let serverIp = sigConn.flatMap { rigHost(ip: $0.ip?.value, resourcePath: $0.resourcePath) }
                ?? normalizedControlServerIp(entry.sessionControlInfo?.ip?.value)
            let signalingUrl = serverIp.map { resolveSignalingUrl(serverIp: $0, resourcePath: sigConn?.resourcePath ?? "/nvst/") }
            return ActiveSessionInfo(
                sessionId: entry.sessionId,
                status: entry.status,
                appId: appId,
                serverIp: serverIp,
                signalingUrl: signalingUrl,
                controlServerIp: normalizedControlServerIp(entry.sessionControlInfo?.ip?.value)
            )
        }
    }

    func stopActiveSessions(matchingAppId appId: String, token: String, base: String) async throws {
        let activeSessions = try await getActiveSessions(token: token, base: base)
        let matches = activeSessions.filter { $0.appId == appId }
        guard !matches.isEmpty else { return }

        cloudMatchLog.info("[CloudMatch] stopping \(matches.count, privacy: .public) active session(s) for appId=\(appId, privacy: .public)")
        for session in matches {
            try await stopSession(
                sessionId: session.sessionId,
                token: token,
                base: base,
                serverIp: session.controlServerIp ?? session.serverIp
            )
        }
    }

    // MARK: Claim / Resume Session

    /// Attaches to an existing session. Sends a RESUME PUT for ready sessions (status 2/3),
    /// or returns current state for sessions still in queue (status 1).
    /// The caller should continue polling via pollSession() until the session is streaming.
    func claimSession(
        sessionId: String,
        serverIp: String,
        token: String,
        base: String,
        routingZoneUrl: String? = nil,
        clientId existingClientId: String? = nil,
        deviceId existingDeviceId: String? = nil,
        appId: String? = nil,
        settings: StreamSettings,
        accountAllowsHDR _: Bool? = nil
    ) async throws -> SessionInfo {
        let clientId = existingClientId ?? uuid().uuidString
        let deviceId = existingDeviceId ?? deviceId()
        let initialBase = "https://\(serverIp)"
        let preservedRoutingZoneUrl = normalizedRoutingZoneUrl(routingZoneUrl) ?? normalizedRoutingZoneUrl(base)

        // Pre-flight: get current session state
        let preflight = try await pollSession(
            sessionId: sessionId,
            token: token,
            base: initialBase,
            serverIp: nil,
            routingZoneUrl: preservedRoutingZoneUrl,
            clientId: clientId,
            deviceId: deviceId
        )

        // If still queuing, return as-is — caller polls from here
        if preflight.status == 1 || preflight.isInQueue {
            return preflight
        }

        // Status 2 or 3: send RESUME PUT
        let resumeBase = preflight.streamingBaseUrl
        var comps = URLComponents(string: "\(resumeBase)/v2/session/\(sessionId)")!
        comps.queryItems = [
            URLQueryItem(name: "keyboardLayout", value: settings.keyboardLayout),
            URLQueryItem(name: "languageCode", value: settings.effectiveGameLanguage),
        ]
        cloudMatchLog.debug("[CloudMatch] claimSession languageCode=\(settings.effectiveGameLanguage, privacy: .public) keyboardLayout=\(settings.keyboardLayout, privacy: .public)")
        guard let url = comps.url else { throw CloudMatchError.sessionCreateFailed("Invalid resume URL") }
        let resumeMode = preflight.acceptedSdrHdrMode ?? 0
        let body: [String: Any] = [
            "action": 2,
            "data": "RESUME",
            "sessionRequestData": buildResumeSessionRequestData(
                appId: appId,
                settings: settings,
                deviceId: deviceId,
                subSessionId: uuid().uuidString,
                timezoneOffsetMilliseconds: timezoneOffsetMilliseconds(),
                acceptedSdrHdrMode: resumeMode
            ),
            "metaData": [],
        ]
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        for (k, v) in gfnHeaders(token: token, clientId: clientId, deviceId: deviceId, includeOrigin: true) {
            request.setValue(v, forHTTPHeaderField: k)
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await transport.data(for: request)
        try validateHTTPStatus(resp, data: data, context: "claimSession")
        let payload = try JSONDecoder().decode(CloudMatchResponse.self, from: data)
        try validateAPIStatus(payload, context: "claimSession")
        return try toSessionInfo(
            base: resumeBase,
            routingZoneUrl: preflight.zone,
            payload: payload,
            rawData: data,
            clientId: clientId,
            deviceId: deviceId,
            colorRequest: .attachment(resumeMode)
        )
    }

    // MARK: Private

    private func toSessionInfo(
        base: String,
        routingZoneUrl: String?,
        payload: CloudMatchResponse,
        rawData: Data,
        clientId: String,
        deviceId: String,
        colorRequest: GFNSessionColorRequest? = nil
    ) throws -> SessionInfo {
        guard let s = payload.session else {
            throw CloudMatchError.missingSession(context: "CloudMatch response")
        }
        let reportedMode = reportedSdrHdrMode(in: rawData)
        if lastAcceptedSdrHdrSessionId != s.sessionId {
            lastAcceptedSdrHdrSessionId = s.sessionId
            lastAcceptedSdrHdrMode = reportedMode
            lastColorRequest = nil
        } else if let reportedMode {
            lastAcceptedSdrHdrMode = reportedMode
        }
        if let colorRequest {
            // A subsequent attachment must not erase what was requested when we allocated this seat.
            switch (lastColorRequest, colorRequest) {
            case (.allocation, .attachment): break
            default: lastColorRequest = colorRequest
            }
        }
        let connections = s.connectionInfo ?? []
        if cloudMatchOSLog.isEnabled(type: .debug) {
            let connInfoLog = connections.map { c -> String in
                let ipStr = c.ip.map { $0.value ?? "value_nil" } ?? "field_nil"
                return "usage=\(c.usage) ip=\(ipStr) port=\(c.port) path=\(c.resourcePath ?? "nil")"
            }.joined(separator: " | ")
            cloudMatchLog.debug("[CloudMatch] connectionInfo: \(connInfoLog, privacy: .private)")
        }

        // Diagnostic dump (once per active session — status==2 or 3). Gated on debug being
        // enabled so the JSON re-parse never runs otherwise; values carry TURN credentials
        // and server control info, so they're redacted unless a debugger is attached.
        if s.status == 2 || s.status == 3,
           cloudMatchOSLog.isEnabled(type: .debug),
           let root = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any],
           let sess = root["session"] as? [String: Any]
        {
            if let iceConfig = sess["iceServerConfiguration"] {
                cloudMatchLog.debug("[CloudMatch] iceServerConfiguration: \(String(describing: iceConfig), privacy: .private)")
            } else {
                cloudMatchLog.debug("[CloudMatch] iceServerConfiguration: absent")
            }
            if let sci = sess["sessionControlInfo"] {
                cloudMatchLog.debug("[CloudMatch] sessionControlInfo: \(String(describing: sci), privacy: .private)")
            }
        }

        // Signaling server: usage=14
        let sigConn = connections.first { $0.usage == 14 }
        let serverIp = sigConn.flatMap { serverHost(from: $0) }
            ?? normalizedControlServerIp(s.sessionControlInfo?.ip?.value)
            ?? ""
        let resourcePath = sigConn?.resourcePath ?? "/nvst/"
        let signalingUrl = resolveSignalingUrl(serverIp: serverIp, resourcePath: resourcePath)

        // ICE servers
        let rawIceServers = s.iceServerConfiguration?.iceServers ?? []
        let iceServers = rawIceServers.isEmpty
            ? defaultIceServers()
            : rawIceServers.map { IceServer(urls: $0.urls.values, username: $0.username, credential: $0.credential) }

        let media = mediaConnectionInfo(from: connections, fallbackServerIp: serverIp)
        cloudMatchLog.debug("[CloudMatch] mediaConnectionInfo: \(media.map { "\($0.ip):\($0.port)" } ?? "nil", privacy: .private)")

        // Ad state — parse raw JSON for flexibility since ad schema varies
        let adState = extractAdState(from: rawData)

        return SessionInfo(
            sessionId: s.sessionId,
            status: s.status,
            zone: normalizedRoutingZoneUrl(routingZoneUrl) ?? "",
            streamingBaseUrl: base,
            serverIp: serverIp,
            signalingServer: serverIp.contains(":") ? serverIp : "\(serverIp):443",
            signalingUrl: signalingUrl,
            gpuType: s.gpuType,
            queuePosition: s.resolvedQueuePosition,
            seatSetupStep: s.resolvedSeatSetupStep,
            seatSetupEtaMs: s.resolvedSeatSetupEtaMs,
            iceServers: iceServers,
            mediaConnectionInfo: media,
            clientId: clientId,
            deviceId: deviceId,
            adState: adState,
            controlServerIp: normalizedControlServerIp(s.sessionControlInfo?.ip?.value),
            acceptedSdrHdrMode: lastAcceptedSdrHdrMode,
            colorRequest: lastColorRequest
        )
    }

    private func normalizedControlServerIp(_ value: String?) -> String? {
        guard let host = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty else { return nil }
        return host
    }

    /// Accepts dedicated zone hosts and official region addresses, while excluding
    /// the account default endpoint because sessions sent there are server-routed.
    private func normalizedRoutingZoneUrl(_ url: String?) -> String? {
        guard let raw = url?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(),
              scheme == "https",
              let host = components.host?.lowercased(),
              host.hasSuffix(".nvidiagrid.net"),
              Self.defaultBase != "https://\(host)"
        else {
            return nil
        }
        return "\(scheme)://\(host)/"
    }

    /// Parses ad state from the raw response JSON, handling schema variations across GFN API versions.
    private func extractAdState(from data: Data) -> SessionAdState? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessionObj = root["session"] as? [String: Any] else { return nil }

        /// isAdsRequired lives in several possible places
        func bool(_ key: String, in obj: [String: Any]) -> Bool? {
            guard let v = obj[key] else { return nil }
            if let b = v as? Bool {
                return b
            }
            if let i = v as? Int {
                return i != 0
            }
            return nil
        }

        let isAdsRequired = bool("sessionAdsRequired", in: sessionObj)
            ?? bool("isAdsRequired", in: sessionObj)
            ?? bool("isAdsRequired", in: (sessionObj["sessionProgress"] as? [String: Any]) ?? [:])
            ?? bool("isAdsRequired", in: (sessionObj["progressInfo"] as? [String: Any]) ?? [:])
            ?? false

        let isQueuePaused = bool("isQueuePaused", in: sessionObj)
            ?? bool("queuePaused", in: (sessionObj["opportunity"] as? [String: Any]) ?? [:])

        let gracePeriodSeconds = (sessionObj["opportunity"] as? [String: Any])?["gracePeriodSeconds"] as? Int

        let message = (sessionObj["opportunity"] as? [String: Any]).flatMap {
            ($0["message"] ?? $0["description"]) as? String
        }

        let adsRaw = sessionObj["sessionAds"] as? [[String: Any]] ?? []
        let ads: [SessionAdInfo] = adsRaw.enumerated().compactMap { idx, ad in
            let adId = (ad["adId"] as? String) ?? "ad-\(idx + 1)"
            let mediaFiles = (ad["adMediaFiles"] as? [[String: Any]] ?? []).compactMap { f -> SessionAdMediaFile? in
                let url = f["mediaFileUrl"] as? String
                let profile = f["encodingProfile"] as? String
                guard url != nil || profile != nil else { return nil }
                return SessionAdMediaFile(mediaFileUrl: url, encodingProfile: profile)
            }.sorted {
                adMediaPreference($0.encodingProfile) < adMediaPreference($1.encodingProfile)
            }
            let adUrl = ad["adUrl"] as? String
            let mediaUrl = (ad["mediaUrl"] ?? ad["videoUrl"] ?? ad["url"]) as? String
            let lengthSeconds = doubleValue("adLengthInSeconds", in: ad)
                ?? doubleValue("durationMs", in: ad).map { $0 / 1000 }
                ?? doubleValue("durationInMs", in: ad).map { $0 / 1000 }
            return SessionAdInfo(adId: adId, adUrl: adUrl, mediaUrl: mediaUrl,
                                 adMediaFiles: mediaFiles, adLengthInSeconds: lengthSeconds)
        }

        // Only return an ad state if there's actually something to act on
        if !isAdsRequired, ads.isEmpty, isQueuePaused != true {
            return nil
        }

        return SessionAdState(
            isAdsRequired: isAdsRequired,
            isQueuePaused: isQueuePaused,
            gracePeriodSeconds: gracePeriodSeconds,
            message: message,
            ads: ads
        )
    }

    private func doubleValue(_ key: String, in obj: [String: Any]) -> Double? {
        if let number = obj[key] as? NSNumber {
            return number.doubleValue
        }
        if let string = obj[key] as? String {
            return Double(string)
        }
        return nil
    }

    private func adMediaPreference(_ profile: String?) -> Int {
        let profile = profile?.lowercased() ?? ""
        if profile.contains("mp4deinterlaced720p") {
            return 0
        }
        if profile.contains("webm") {
            return 1
        }
        if profile.contains("hlsadaptive") {
            return 2
        }
        return 3
    }

    // MARK: Report Ad Event

    func reportAdEvent(
        sessionId: String,
        token: String,
        base: String,
        serverIp: String?,
        clientId: String,
        deviceId: String,
        adId: String,
        action: AdAction,
        watchedTimeMs: Int? = nil,
        pausedTimeMs: Int? = nil
    ) async {
        let effectiveBase = serverIp.map { "https://\($0)" } ?? base
        guard let url = URL(string: "\(effectiveBase)/v2/session/\(sessionId)") else { return }
        var adUpdate: [String: Any] = [
            "adId": adId,
            "adAction": action.rawValue,
            "clientTimestamp": Int(now().timeIntervalSince1970),
        ]
        if let ms = watchedTimeMs {
            adUpdate["watchedTimeInMs"] = max(0, ms)
        }
        if let ms = pausedTimeMs {
            adUpdate["pausedTimeInMs"] = max(0, ms)
        }
        let body: [String: Any] = ["action": 6, "adUpdates": [adUpdate]]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        for (k, v) in gfnHeaders(token: token, clientId: clientId, deviceId: deviceId, includeOrigin: true) {
            request.setValue(v, forHTTPHeaderField: k)
        }
        request.httpBody = bodyData
        _ = try? await transport.data(for: request)
    }

    private func serverHost(from conn: CloudMatchResponse.SessionPayload.ConnectionInfo) -> String? {
        rigHost(ip: conn.ip?.value, resourcePath: conn.resourcePath)
    }

    private func mediaConnectionInfo(
        from connections: [CloudMatchResponse.SessionPayload.ConnectionInfo],
        fallbackServerIp: String
    ) -> MediaConnectionInfo? {
        if let usage2 = connections.first(where: { $0.usage == 2 }),
           let media = mediaConnectionInfo(from: usage2, fallbackServerIp: nil)
        {
            return media
        }
        if let usage17 = connections.first(where: { $0.usage == 17 }),
           let media = mediaConnectionInfo(from: usage17, fallbackServerIp: nil)
        {
            return media
        }

        return connections
            .filter { $0.usage == 14 }
            .compactMap { mediaConnectionInfo(from: $0, fallbackServerIp: fallbackServerIp) }
            .max(by: { $0.port < $1.port })
    }

    private func mediaConnectionInfo(
        from conn: CloudMatchResponse.SessionPayload.ConnectionInfo,
        fallbackServerIp: String?
    ) -> MediaConnectionInfo? {
        guard conn.port > 0 else { return nil }
        guard let host = rigHost(ip: conn.ip?.value, resourcePath: conn.resourcePath)
            ?? normalizedRigHost(conn.usage == 14 ? fallbackServerIp : nil)
        else {
            return nil
        }
        return MediaConnectionInfo(ip: extractIpFromDashHost(host) ?? host, port: conn.port)
    }

    /// Extracts a dotted-decimal IP from a dash-encoded hostname label.
    /// "80-84-170-153.cloudmatchbeta.nvidiagrid.net" → "80.84.170.153"
    private func extractIpFromDashHost(_ host: String) -> String? {
        let label = host.components(separatedBy: ".").first ?? host
        let parts = label.components(separatedBy: "-")
        guard parts.count == 4,
              parts.allSatisfy({ Int($0) != nil && (Int($0)! >= 0) && (Int($0)! <= 255) })
        else { return nil }
        return parts.joined(separator: ".")
    }

    private func defaultIceServers() -> [IceServer] {
        [
            IceServer(urls: ["stun:s1.stun.gamestream.nvidia.com:19308"], username: nil, credential: nil),
            IceServer(urls: ["stun:stun.l.google.com:19302"], username: nil, credential: nil),
        ]
    }
}

// MARK: - Errors

nonisolated enum CloudMatchError: Error, LocalizedError {
    case sessionCreateFailed(String)
    case sessionStopTimedOut
    case missingServerIp
    case missingSession(context: String)
    case requestFailed(context: String, message: String)
    case apiStatus(context: String, statusCode: Int, description: String?)

    var isSessionConflict: Bool {
        let message: String
        switch self {
        case let .sessionCreateFailed(raw):
            message = raw
        case let .apiStatus(context, _, description) where context == "createSession":
            message = description ?? ""
        default:
            return false
        }
        return message.contains("SESSION_LIMIT_EXCEEDED_STATUS")
            || message.contains("REQUEST_LIMIT_EXCEEDED_STATUS")
    }

    var errorDescription: String? {
        switch self {
        case let .sessionCreateFailed(msg): "Session creation failed: \(msg)"
        case .sessionStopTimedOut: "Previous session is still stopping. Please try again."
        case .missingServerIp: "CloudMatch response missing server IP."
        case let .missingSession(context): "\(context) missing session data."
        case let .requestFailed(context, message): "\(context) failed: \(message)"
        case let .apiStatus(context, statusCode, description):
            "\(context) rejected by CloudMatch: statusCode=\(statusCode) \(description ?? "")"
        }
    }
}
