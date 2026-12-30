#if !os(Windows)
import NIO
import XCTest

@testable import SwiftGopherClient

/// Runs requests against small local servers that misbehave in one way each.
final class GopherRequestLimitsTests: XCTestCase {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private var servers: [Channel] = []

    override func tearDown() async throws {
        for server in servers { try? await server.close() }
        servers = []
        try await group.shutdownGracefully()
    }

    /// Sends each part after its delay, then closes if asked to.
    private func serve(_ parts: [(after: Int64, text: String)], closes: Bool = true) async throws -> Int {
        let server = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                var delay: Int64 = 0
                for part in parts {
                    delay += part.after
                    channel.eventLoop.scheduleTask(in: .milliseconds(delay)) {
                        channel.writeAndFlush(ByteBuffer(string: part.text), promise: nil)
                    }
                }
                if closes {
                    channel.eventLoop.scheduleTask(in: .milliseconds(delay + 20)) { channel.close(promise: nil) }
                }
                return channel.eventLoop.makeSucceededVoidFuture()
            }
            .bind(host: "127.0.0.1", port: 0).get()
        servers.append(server)
        return server.localAddress!.port!
    }

    private func assertFails(
        with expected: GopherClientError, port: Int, limits: GopherRequestLimits,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            _ = try await GopherClient().sendRawRequest(to: "127.0.0.1", port: port, message: "\r\n", limits: limits)
            XCTFail("The request should fail", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? GopherClientError, expected, file: file, line: line)
        }
    }

    func testSilentServerTimesOut() async throws {
        let port = try await serve([], closes: false)
        await assertFails(with: .timedOut, port: port, limits: .init(idleTimeout: 0.3))
        await assertFails(with: .timedOut, port: port, limits: .init(timeout: 0.3))
    }

    func testServerThatStallsPartwayTimesOut() async throws {
        let port = try await serve([(0, "iHello")], closes: false)
        await assertFails(with: .timedOut, port: port, limits: .init(idleTimeout: 0.3))
    }

    func testSlowServerThatKeepsSendingFinishes() async throws {
        let port = try await serve(Array(repeating: (after: 200, text: "x"), count: 6))
        let data = try await GopherClient().sendRawRequest(
            to: "127.0.0.1", port: port, message: "\r\n", limits: .init(idleTimeout: 0.8))
        XCTAssertEqual(data, Data("xxxxxx".utf8))
        await assertFails(with: .timedOut, port: port, limits: .init(timeout: 0.6, idleTimeout: 0.8))
    }

    func testLargeResponseIsRefused() async throws {
        let port = try await serve([(0, String(repeating: "x", count: 5_000))])
        await assertFails(with: .responseTooLarge(limit: 1_000), port: port, limits: .init(maxResponseSize: 1_000))
    }

    func testRefusedConnectionFailsAtOnce() async throws {
        let port = try await serve([])
        try await servers.removeLast().close()
        let start = Date()
        await assertFails(with: .cannotConnect(host: "127.0.0.1"), port: port, limits: .init(timeout: 8))
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    func testCancellingStopsTheRequest() async throws {
        let port = try await serve([], closes: false)
        let request = Task {
            try await GopherClient().sendRawRequest(to: "127.0.0.1", port: port, message: "\r\n")
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        let start = Date()
        request.cancel()
        let result = await request.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    func testErrorsHaveReadableDescriptions() {
        XCTAssertEqual(
            GopherClientError.cannotConnect(host: "sdf.org").localizedDescription, "Could not connect to sdf.org.")
        XCTAssertEqual(
            GopherClientError.timedOut.localizedDescription, "The server took too long to respond.")
    }
}
#endif
