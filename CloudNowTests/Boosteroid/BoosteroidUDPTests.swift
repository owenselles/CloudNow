@testable import CloudNow
import Darwin
import Foundation
import Network
import Synchronization
import Testing

extension BoosteroidIntegrationTests {
    @Test func repeatedReceiveCompletionsDeliverOnlyOneDatagramOrError() async throws {
        let first = Data([1])
        let data = try await BoosteroidDatagramFlow.receiveDatagram { reply in
            reply(first, nil)
            reply(nil, .posix(.ECANCELED))
            reply(Data([2]), nil)
        }
        #expect(data == first)
        await #expect(throws: NWError.posix(.ECANCELED)) {
            try await BoosteroidDatagramFlow.receiveDatagram { reply in
                reply(nil, .posix(.ECANCELED))
                reply(first, nil)
            }
        }
    }

    @Test func cancellingSilentDatagramReadFinishesBeforeTheNetworkCallback() async throws {
        typealias Reply = @Sendable (Data?, NWError?) -> Void
        let (installed, callback) = AsyncStream<Reply>.makeStream()
        let receiving = Task {
            try await BoosteroidDatagramFlow.receiveDatagram { callback.yield($0) }
        }
        var iterator = installed.makeAsyncIterator()
        let reply = try #require(await iterator.next())
        receiving.cancel()
        let fallback = Task {
            try await Task.sleep(for: .seconds(1))
            reply(Data([1]), nil)
        }
        defer { fallback.cancel(); callback.finish() }
        await #expect(throws: CancellationError.self) { try await receiving.value }
        reply(Data([2]), nil)
        reply(nil, .posix(.ECANCELED))
    }

    @MainActor @Test func bothLoopbackDatagramFlowsAssociateAndKeepAliveIndependently() async throws {
        let control = FixtureSocket([])
        async let video: Void = exerciseMediaPort(channel: "video", control: control)
        async let audio: Void = exerciseMediaPort(channel: "audio", control: control)
        _ = try await (video, audio)
        #expect(control.messages.compactMap { $0["value"] as? String }.sorted() == ["audio", "video"])
    }

    @MainActor private func exerciseMediaPort(channel: String, control: FixtureSocket) async throws {
        let server = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        try #require(server >= 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(address.sin_len)
        let port = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { endpoint -> UInt16? in
                guard bind(server, endpoint, length) == 0, getsockname(server, endpoint, &length) == 0 else { return nil }
                return UInt16(bigEndian: pointer.pointee.sin_port)
            }
        }
        guard let port else { close(server); throw POSIXError(.EADDRNOTAVAIL) }
        let source = DispatchSource.makeReadSource(fileDescriptor: server, queue: DispatchQueue(label: "BoosteroidTests.UDP"))
        let association = #"{"type":"settings","action":"udp","value":"\#(channel)"}"#
        let picture = Data([1, 2, 3])
        let datagrams = Mutex<[String]>([])
        source.setEventHandler {
            var peer = sockaddr()
            var length = socklen_t(MemoryLayout<sockaddr>.size)
            var bytes = [UInt8](repeating: 0, count: 64)
            let count = recvfrom(server, &bytes, bytes.count, MSG_DONTWAIT, &peer, &length)
            guard count > 0 else { return }
            guard let message = String(bytes: bytes.prefix(count), encoding: .utf8) else { return }
            let first = datagrams.withLock { $0.append(message); return $0.count == 1 }
            guard first, message == "ping" else { return }
            for data in [Data(association.utf8), picture] {
                _ = data.withUnsafeBytes { sendto(server, $0.baseAddress, $0.count, 0, &peer, length) }
            }
        }
        source.setCancelHandler { close(server) }
        source.resume()
        defer { source.cancel() }
        let delays = Mutex<[Duration]>([])
        let flow = try BoosteroidDatagramFlow(host: "127.0.0.1", port: port) { duration in
            let done = delays.withLock { $0.append(duration); return $0.count >= 12 }
            try await Task.sleep(for: done ? .seconds(60) : .milliseconds(2))
        }
        let packets = Mutex<[Data]>([])
        let task = Task {
            try await flow.run(socket: control) { packet in packets.withLock { $0.append(packet) } }
        }
        defer { task.cancel() }
        try await waitUntil { packets.withLock { $0.contains(picture) } }
        try await waitUntil { datagrams.withLock { $0.count == 12 } }
        #expect(datagrams.withLock { $0 } == Array(repeating: "ping", count: 10) + Array(repeating: #"{"type":"keepalive"}"#, count: 2))
        #expect(delays.withLock { $0 } == Array(repeating: .milliseconds(100), count: 9) + Array(repeating: .seconds(10), count: 3))
        task.cancel()
        _ = await task.result
    }
}
