import AVFAudio
@testable import CloudNow
import CoreVideo
import Foundation
import Synchronization
import Testing
import VideoToolbox

struct BoosteroidIntegrationTests {
    let tokens = BoosteroidTokens(accessToken: "fixture-access", refreshToken: "fixture-refresh", userData: "fixture-data")

    @Test func socketOpenHandlesDuplicatePongAndCloseCallbacks() async throws {
        try await BoosteroidSocket.waitForPong { reply in
            reply(nil)
            reply(URLError(.networkConnectionLost))
            reply(nil)
        }
        await #expect(throws: URLError(.networkConnectionLost)) {
            try await BoosteroidSocket.waitForPong { reply in
                reply(URLError(.networkConnectionLost))
                reply(nil)
            }
        }
    }

    @Test func qrApprovalAndPagedLibrary() async throws {
        let code = UUID()
        let transport = RecordingHTTPTransport { request, index in
            switch index {
            case 0:
                #expect(request.url?.path == "/api/v1/auth/login/qr-code/sync")
                #expect(request.httpMethod == "POST")
                let body = try JSONSerialization.jsonObject(with: #require(request.httpBody)) as? [String: Any]
                #expect(body?["auth-code"] as? String == code.uuidString.lowercased())
                #expect(body?["clientId"] as? Int == 6)
                return .init(statusCode: 404)
            case 1: return .init(json: #"{"data":{"access_token":"fixture-access","refresh_token":"fixture-refresh","user_data":"fixture-data"}}"#)
            case 2:
                #expect(request.value(forHTTPHeaderField: "Authorization-Data") == "fixture-data")
                return .init(json: #"{"data":{"id":7,"name":"Test Player"}}"#)
            case 3: return .init(json: #"{"data":[{"id":4,"name":"One"}],"meta":{"current_page":1,"last_page":2}}"#)
            default:
                #expect(request.url?.query == "page=2")
                return .init(json: #"{"data":[{"id":4,"name":"Duplicate"},{"id":5,"name":"Two"}],"meta":{"current_page":2,"last_page":2}}"#)
            }
        }
        let api = BoosteroidAPI(transport: transport)
        #expect(BoosteroidAPI.validationURL(code: code).query == "auth-code=\(code.uuidString.lowercased())")
        #expect(try await api.poll(code: code) == nil)
        let result = try #require(await api.poll(code: code))
        #expect(try await api.account(tokens: result).id == "7")
        #expect(try await api.library(tokens: result).map(\.id) == [4, 5])
    }

    @Test func malformedLibraryDiffersFromEmpty() async throws {
        let transport = RecordingHTTPTransport { _, index in
            .init(json: index == 0 ? #"{"data":[]}"# : #"{"data":[{"id":0}]}"#)
        }
        let api = BoosteroidAPI(transport: transport)
        #expect(try await api.library(tokens: tokens).isEmpty)
        await #expect(throws: BoosteroidError.invalidResponse) { try await api.library(tokens: tokens) }
    }

    @Test func librarySeparatesCardAndDetailArtAndRetainsTitleRestrictions() throws {
        let icon = "https://images.example/tile"
        let banner = "https://images.example/banner"
        let fields: [String: Any] = ["id": 9, "name": "One", "icon": icon]
        let game = try #require(BoosteroidGame(object: fields.merging(["bannerImage": banner, "publisher": "Studio", "underEula": true, "maintenance": true, "controller": false]) { $1 }))
        #expect(game.posterURL?.absoluteString == icon)
        #expect(game.heroURL?.absoluteString == banner)
        #expect(game.publisher == "Studio")
        #expect(game.installToPlay && game.inMaintenance)
        #expect(game.supportsController == false)
        for invalid in [NSNull(), "http://images.example/unsafe"] as [Any] {
            let fallback = try #require(BoosteroidGame(object: fields.merging(["bannerImage": invalid]) { $1 }))
            #expect(fallback.heroURL == fallback.posterURL)
            #expect(fallback.heroURL?.absoluteString == icon)
            #expect(fallback.supportsController == nil)
        }
        #expect(BoosteroidMode.ultraHD.available(in: [.fullHD]) == .fullHD)
        #expect(BoosteroidMode.quadHD.available(in: [.fullHD, .quadHD]) == .quadHD)
    }

    @Test func v2AllocationAndScopedEnd() async throws {
        let transport = RecordingHTTPTransport { request, index in
            switch index {
            case 0:
                #expect(request.url?.path.hasSuffix("/enqueue") == true)
                let body = try JSONDecoder().decode([String: Int].self, from: #require(request.httpBody))
                #expect(body == ["appId": 9])
                return .init(statusCode: 204)
            case 1:
                #expect(request.url?.path == "/api/v2/streaming/session/start")
                let body = try JSONDecoder().decode([String: String].self, from: #require(request.httpBody))
                #expect(body == ["sessionToken": "fixture-admit"])
                return .init(statusCode: 201, json: #"{"data":{"sessionId":"owned"}}"#)
            case 2:
                #expect(request.url?.query == "session=owned")
                #expect(request.httpMethod == "POST" && request.httpBody == nil)
                return .init(json: #"{"data":{"gw":"https://node.example:8443","queryString":"?s=abc%2Bdef%3D"}}"#)
            case 3: return .init(json: #"{"data":{"sessionId":"other","appId":9,"status":"EN"}}"#)
            case 4: return .init(json: #"{"data":{"sessionId":"owned","appId":9,"status":"EN"}}"#)
            case 5: return .init(json: #"{"data":{"active_sessions":0}}"#)
            default:
                #expect(request.url?.path.hasSuffix("/dequeue") == true)
                return .init(statusCode: 204)
            }
        }
        let allocation = BoosteroidAllocation(api: .init(transport: transport), tokens: tokens, accountID: "7", gameID: 9, probeGateway: { url in
            #expect(url.absoluteString == "wss://node.example:8443/?s=abc%2Bdef%3D&ping=1")
        })
        try await allocation.enqueue()
        let start = try await allocation.start(token: "fixture-admit")
        let url = try await allocation.controlURL(for: start, width: 1920, height: 1080)
        #expect(url.scheme == "wss")
        #expect(url.port == 8443 && url.path == "/native")
        #expect(url.absoluteString.contains("s=abc%2Bdef%3D&x=1920&y=1080"))
        #expect(try await !allocation.confirmedEnd(sessionID: "owned"))
        #expect(try await allocation.confirmedEnd(sessionID: "owned"))
        try await allocation.dequeue()
    }

    @Test func gatewaySelectionTriesValidPriorityCandidatesBeforeFallback() async throws {
        let rest = RecordingHTTPTransport { _, _ in .init(json: #"{"data":{"queryString":"s=a%2Bb%3D"}}"#) }
        let probes = Mutex<[String]>([])
        let allocation = BoosteroidAllocation(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9, probeGateway: { url in
            probes.withLock { $0.append(url.absoluteString) }
            if url.host != "reachable.invalid" {
                throw URLError(.cannotConnectToHost)
            }
        })
        let wire = """
        {"sessionId":"owned","gateways":[null,{"address":null},{"address":42},
          {"address":"reachable.invalid:443","priority":false},
          {"address":"http://insecure.invalid","priority":true},
          {"address":"https://user@unsafe.invalid","priority":true},
          {"address":"https://unsafe.invalid/path","priority":true},
          {"address":"https://failed.invalid:8443","priority":true}]}
        """
        let start = try JSONDecoder().decode(BoosteroidAllocation.Start.self, from: Data(wire.utf8))
        let native = try await allocation.controlURL(for: start, width: 1920, height: 1080)
        #expect(native.host == "reachable.invalid")
        #expect(probes.withLock { $0 } == ["wss://failed.invalid:8443/?s=a%2Bb%3D&ping=1", "wss://reachable.invalid:443/?s=a%2Bb%3D&ping=1"])
    }

    @Test func queueTokenIsScopedToGame() throws {
        let data = Data(#"{"type":"queues","action":"start","value":{"appId":42,"token":"fixture-start"}}"#.utf8)
        #expect(try BoosteroidQueueEvent(data: data, gameID: 42) == .admitted("fixture-start"))
        #expect(try BoosteroidQueueEvent(data: data, gameID: 43) == .unrelated)
        let wrapped = Data(#"{"type":"queues","action":"start","value":"{\"appId\":42,\"token\":\"fixture-start\"}"}"#.utf8)
        #expect(try BoosteroidQueueEvent(data: wrapped, gameID: 42) == .admitted("fixture-start"))
        #expect(try BoosteroidQueueEvent(data: wrapped, gameID: 43) == .unrelated)
        let malformed = Data(#"{"type":"queues","action":"start","value":"{"}"#.utf8)
        #expect(try BoosteroidQueueEvent(data: malformed, gameID: 42) == .unrelated)
        let absent = Data(#"{"type":"queues","action":"start","value":{"appId":42,"token":"00000000-0000-0000-0000-000000000000"}}"#.utf8)
        let unscoped = Data(#"{"type":"queues","action":"start","value":{"token":"fixture-start"}}"#.utf8)
        #expect(try BoosteroidQueueEvent(data: absent, gameID: 42) == .unrelated)
        #expect(try BoosteroidQueueEvent(data: unscoped, gameID: 42) == .unrelated)
    }

    @Test func onlyDocumentedHTTPStatusesAndNonSentinelSessionsCanAdvance() async throws {
        let zero = "00000000-0000-0000-0000-000000000000"
        let rest = RecordingHTTPTransport { _, index in
            switch index {
            case 0: .init(statusCode: 201)
            case 1, 2, 3: .init(statusCode: 202)
            default: .init(json: #"{"data":{"sessionId":"\#(zero)"}}"#)
            }
        }
        let allocation = BoosteroidAllocation(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9)
        await #expect(throws: BoosteroidError.status(201, code: nil)) { try await allocation.enqueue() }
        await #expect(throws: BoosteroidError.status(202, code: nil)) { try await allocation.start(token: nil) }
        await #expect(throws: BoosteroidError.status(202, code: nil)) { try await allocation.start(token: "admitted") }
        await #expect(throws: BoosteroidError.status(202, code: nil)) {
            try await allocation.controlURL(for: .init(sessionId: "owned", gateways: nil), width: 1920, height: 1080)
        }
        await #expect(throws: BoosteroidError.invalidResponse) { try await allocation.start(token: "admitted") }
        await #expect(throws: BoosteroidError.invalidResponse) { try await allocation.start(token: zero) }
        #expect(await rest.requests().count == 5)
    }

    @Test func gatewayProbeSendsTimestampAndWaitsForReply() async throws {
        let socket = FixtureSocket([#"{"type":"settings","action":"pong"}"#])
        try await BoosteroidSocket.probe(socket: socket)
        let ping = try #require(socket.messages.first)
        #expect(ping["type"] as? String == "settings")
        #expect(ping["action"] as? String == "ping")
        #expect((ping["value"] as? Int64 ?? 0) > 0)
        #expect(socket.messages.count == 1)
    }

    @Test func redundantAudioWrapAndDuplicate() throws {
        var receiver = BoosteroidAudioPackets()
        let key = try BoosteroidMediaKey(hex: String(repeating: "00", count: 16))
        let first = Data([1, 0x22, 255, 255, 255, 254, 0, 0, 1, 1])
        #expect(try receiver.receive(first, version: 5, key: key) == [.packet(Data([1]))])
        let next = Data([1, 0x42, 0, 0, 0, 1, 1, 0, 1, 3, 0, 0, 1, 4])
        #expect(try receiver.receive(next, version: 5, key: key) == [.conceal(960), .packet(Data([3]), recovered: true), .packet(Data([4]))])
        #expect(try receiver.receive(next, version: 5, key: key).isEmpty)
        #expect(try receiver.receive(first, version: 5, key: key).isEmpty)
    }

    @Test func fixedRTPHeaderRecoversShortGapAcrossSequenceWrap() throws {
        var receiver = BoosteroidAudioPackets()
        let key = try BoosteroidMediaKey(hex: String(repeating: "00", count: 16))
        func packet(sequence: UInt16) -> Data {
            Data([0x80, 97, UInt8(sequence >> 8), UInt8(truncatingIfNeeded: sequence)] + Array(repeating: 0, count: 8) + [0xFC])
        }
        #expect(try receiver.receive(packet(sequence: 65535), version: 2, key: key) == [.packet(Data([0xFC]))])
        #expect(try receiver.receive(packet(sequence: 1), version: 2, key: key) == [.conceal(960), .packet(Data([0xFC]))])
        #expect(try receiver.receive(packet(sequence: 1), version: 2, key: key).isEmpty)
    }

    @Test func acceptedSubmissionWithFailedOutputRequestsKeyframe() async throws {
        let source = try TestFixture.data("boosteroid-avc-shards.bin", subdirectory: "Boosteroid")
        let key = try BoosteroidMediaKey(hex: String(repeating: "00", count: 16))
        let callbacks = Mutex(0)
        let decoder = BoosteroidVideoDecoder(codec: .avc, submitFrame: { _, _, output in
            callbacks.withLock { $0 += 1 }
            output(kVTVideoDecoderBadDataErr, [], nil, .invalid, .invalid)
            return noErr
        }, present: { _ in Issue.record("Corrupt output reached the surface") })
        var requested = false
        for offset in stride(from: 0, to: source.count, by: 1420) {
            if await decoder.receive(source.subdata(in: offset ..< offset + 1420), key: key) {
                requested = true
            }
        }
        #expect(callbacks.withLock { $0 } > 0 && requested)
        await decoder.stop()
    }

    @Test func shuffledEncryptedVideoDeliversTwoDifferentDecodedPictures() async throws {
        let source = try TestFixture.data("boosteroid-avc-shards.bin", subdirectory: "Boosteroid")
        let key = try BoosteroidMediaKey(hex: String(repeating: "00", count: 16))
        let samples = Mutex<[UInt8]>([])
        let decoder = BoosteroidVideoDecoder(codec: .avc) { buffer in
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            // The white square in picture two spans x=500...699 and y=300...499.
            let planar = CVPixelBufferIsPlanar(buffer)
            let address = planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : CVPixelBufferGetBaseAddress(buffer)
            let stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer)
            if let address {
                let offset = 400 * stride + 600 * max(1, stride / CVPixelBufferGetWidth(buffer))
                samples.withLock { $0.append(address.load(fromByteOffset: offset, as: UInt8.self)) }
            }
        }
        for offset in stride(from: 0, to: source.count, by: 1420) {
            _ = await decoder.receive(source.subdata(in: offset ..< offset + 1420), key: key)
        }
        let pixels = samples.withLock { $0 }
        #expect(pixels.count == 2)
        #expect(Set(pixels).count == 2)
        await decoder.stop()
    }

    @Test func encryptedGroupedAudioUsesSequenceIVAndOriginalLength() throws {
        // Independent OpenSSL AES-CBC vector for sequence 17, flags 3, and seven payload bytes.
        let ciphertext: [UInt8] = [0x89, 0xC6, 0x28, 0x7F, 0xD5, 0xE4, 0x28, 0xA3, 0x2E, 0xDE, 0xB9, 0xDD, 0xFC, 0x41, 0x71, 0x51]
        let datagram = Data([1, 0x23, 0, 0, 0, 17, 0, 0, 7] + ciphertext)
        let key = try BoosteroidMediaKey(hex: String(repeating: "00", count: 16))
        var receiver = BoosteroidAudioPackets()
        #expect(try receiver.receive(datagram, version: 5, key: key) == [.packet(Data("fixture".utf8))])
    }

    @Test func avcSizeChangesReachTheSameDecoder() async throws {
        let sizes = Mutex<[Int]>([])
        let decoder = BoosteroidVideoDecoder(codec: .avc) { buffer in
            sizes.withLock { $0.append(CVPixelBufferGetWidth(buffer)) }
        }
        for name in ["boosteroid-1080p.h264", "boosteroid-2160p.h264", "boosteroid-1080p.h264"] {
            let picture = try TestFixture.data(name, subdirectory: "Boosteroid")
            try await decoder.decode(picture)
        }
        #expect(sizes.withLock { $0 } == [1920, 3840, 1920])
        await decoder.stop()
    }

    @Test func cauchyParityRecoversMissingData() {
        // In GF(256)/0x11d the row is [1, 0x8e]. Multiplying 2 by 0x8e yields 1.
        #expect(BoosteroidShardRepair.dataShards([0: [0x10], 2: [0x11]], dataCount: 2, total: 3) == [[0x10], [2]])
    }

    @Test func higherModesRequireDisplaySizeRateAndHardwareDecoder() {
        #expect(BoosteroidMode.supported(width: 3840, height: 2160, refreshRate: 60, hardwareHEVC: true) == [.fullHD, .quadHD, .ultraHD])
        #expect(BoosteroidMode.supported(width: 2560, height: 1440, refreshRate: 60, hardwareHEVC: true) == [.fullHD, .quadHD])
        #expect(BoosteroidMode.supported(width: 3840, height: 2160, refreshRate: 30, hardwareHEVC: true) == [.fullHD])
        #expect(BoosteroidMode.supported(width: 3840, height: 2160, refreshRate: 60, hardwareHEVC: false) == [.fullHD])
    }

    @Test func padRetainsNeutralAndSeparateTriggers() {
        var state = BoosteroidPadState()
        let buttons = Array(repeating: false, count: 10)
        let initial = state.update(id: 7, buttons: buttons, axes: [0.2, 0, 0.5, 0, 0, 1], hat: 3)
        #expect(initial.compactMap { $0["value"] as? Int } == [6553, 0, 32767])
        #expect(initial.last?["hat"] as? Int == 3)
        _ = state.update(id: 7, buttons: buttons, axes: [0.01, 0, 0, 0, 0, 0], hat: 3)
        let neutral = state.update(id: 7, buttons: buttons, axes: [0, 0, 0, 0, 0, 0], hat: 0)
        #expect(neutral.first?["value"] as? Int == 0)
        #expect(neutral.last?["hat"] as? Int == 0)
    }

    @Test func decodesStereoOpusAndLossWithoutStaleTails() throws {
        let packet = try TestFixture.data("boosteroid-stereo.opuspacket", subdirectory: "Boosteroid")
        let decoder = try BoosteroidOpusDecoder()
        let priming = try #require(decoder.decode(packet))
        #expect((1 ... 960).contains(priming.frameLength))
        let result = try #require(decoder.decode(packet))
        #expect(result.format.sampleRate == 48000)
        #expect(result.format.channelCount == 2)
        #expect(result.frameLength == 960)
        let channels = try #require(result.floatChannelData)
        let left = UnsafeBufferPointer(start: channels[0], count: Int(result.frameLength))
        let right = UnsafeBufferPointer(start: channels[1], count: Int(result.frameLength))
        #expect(left.reduce(0) { $0 + abs($1) } > right.reduce(0) { $0 + abs($1) })
        #expect(decoder.decode(Data()) == nil)
        let loss = try #require(BoosteroidOpusDecoder.concealmentPackets(frames: 960).first)
        #expect(decoder.decode(loss)?.frameLength == 960)
        #expect(decoder.decode(Data([0xE4]))?.frameLength == 120)
    }

    @Test(arguments: [BoosteroidVideoCodec.avc, .hevc], [3, 5])
    func decodesGeneratedPicture(codec: BoosteroidVideoCodec, version: Int) async throws {
        let decision = try BoosteroidSessionDecision(value: ["codec": codec.rawValue, "proto": version], offered: codec)
        #expect(decision.version == version)
        let hevc = codec == .hevc
        let input = try TestFixture.data(hevc ? "boosteroid-2160p.hevc" : "boosteroid-1080p.h264", subdirectory: "Boosteroid")
        let size = Mutex<[Int]>([])
        let decoder = BoosteroidVideoDecoder(codec: decision.codec) { buffer in
            size.withLock { $0 = [CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer)] }
        }
        try await decoder.decode(input)
        #expect(size.withLock { $0 } == (hevc ? [3840, 2160] : [1920, 1080]))
        await decoder.stop()
    }
}
