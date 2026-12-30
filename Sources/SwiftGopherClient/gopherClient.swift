//
//  gopherClient.swift
//
//
//  Created by Navan Chauhan on 12/12/23.
//

import Foundation
import GopherHelpers
import Logging

#if os(Windows)
import WinSDK
#else
import NIO
import NIOTransportServices
#endif

/// Why a request failed.
public enum GopherClientError: Error, Equatable, Sendable {
    case invalidPort
    case resolveFailed(Int32)
    case socketFailed(Int32)
    case connectFailed(Int32)
    case sendFailed(Int32)
    case receiveFailed(Int32)
    case invalidResponse
    /// The server could not be reached.
    case cannotConnect(host: String)
    /// The connection broke before the server finished.
    case connectionLost
    case timedOut
    case responseTooLarge(limit: Int)
}

extension GopherClientError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidPort: return "The port is not between 1 and 65535."
        case .resolveFailed: return "The server's address could not be found."
        case .socketFailed, .connectFailed: return "Could not connect to the server."
        case .cannotConnect(let host): return "Could not connect to \(host)."
        case .sendFailed, .receiveFailed, .connectionLost: return "The connection was interrupted."
        case .invalidResponse: return "The server sent an unexpected response."
        case .timedOut: return "The server took too long to respond."
        case .responseTooLarge(let limit): return "The response is larger than \(limit) bytes."
        }
    }
}

/// How long to wait for a server and how much to accept from it. `nil` means no limit.
public struct GopherRequestLimits: Equatable, Sendable {
    /// Seconds a whole request may take, from connecting to the last byte.
    public var timeout: TimeInterval?
    /// Seconds to wait for a connection, or for more data. Unlike `timeout`, this does not
    /// stop a large download that is slow but still arriving.
    public var idleTimeout: TimeInterval?
    /// Bytes accepted in one response.
    public var maxResponseSize: Int?

    public init(timeout: TimeInterval? = nil, idleTimeout: TimeInterval? = nil, maxResponseSize: Int? = nil) {
        self.timeout = timeout
        self.idleTimeout = idleTimeout
        self.maxResponseSize = maxResponseSize
    }

    var connectTimeout: TimeInterval? { [timeout, idleTimeout].compactMap { $0 }.min() }
}

public enum GopherResponseKind: Sendable {
    case menu
    case text
    case data
}

public enum GopherClientResponse: Sendable {
    case menu([GopherItem])
    case text(String)
    case data(Data)
}

final class SingleResultCompletion<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var didComplete = false
    private let completion: (Result<Value, Error>) -> Void

    init(_ completion: @escaping (Result<Value, Error>) -> Void) {
        self.completion = completion
    }

    func complete(_ result: Result<Value, Error>) {
        lock.lock()
        guard !didComplete else {
            lock.unlock()
            return
        }
        didComplete = true
        lock.unlock()

        completion(result)
    }
}

/// Lets a task cancel a request that may not have started yet.
private final class RunningRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var isCancelled = false
    private var stop: (@Sendable () -> Void)?

    func started(_ stop: @escaping @Sendable () -> Void) {
        lock.lock()
        let isCancelled = self.isCancelled
        if !isCancelled { self.stop = stop }
        lock.unlock()
        if isCancelled { stop() }
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let stop = self.stop
        self.stop = nil
        lock.unlock()
        stop?()
    }
}

#if !os(Windows)
/// The channels a request has opened, so that cancelling can close them.
private final class OpenConnection: @unchecked Sendable {
    private let lock = NSLock()
    private var channels: [Channel]? = []

    func add(_ channel: Channel) throws {
        lock.lock()
        defer { lock.unlock() }
        guard channels != nil else { throw CancellationError() }
        channels?.append(channel)
    }

    func close() {
        lock.lock()
        let open = channels
        channels = nil
        lock.unlock()
        for channel in open ?? [] { channel.close(promise: nil) }
    }
}
#endif

/// `GopherClient` is a class for handling network connections and requests to Gopher servers.
///
/// This client utilizes Swift NIO for efficient, non-blocking network operations. It automatically
/// chooses the appropriate `EventLoopGroup` based on the running platform:
/// - On iOS/macOS 10.14+, it uses `NIOTSEventLoopGroup` for optimal performance.
/// - On Linux or older Apple platforms, it falls back to `MultiThreadedEventLoopGroup`.
///
/// The client supports both synchronous (completion handler-based) and asynchronous (Swift concurrency) APIs
/// for sending requests to Gopher servers.
public class GopherClient {
    private let logger = Logger(label: "com.navanchauhan.gopher.client")

    /// The limits for requests that do not bring their own.
    public let limits: GopherRequestLimits

    /// Maximum time a single request may take, from connecting to receiving the last byte.
    /// `nil` means no limit.
    public var timeout: TimeInterval? { limits.timeout }

    /// Maximum number of bytes accepted in a single response. `nil` means no limit.
    public var maxResponseSize: Int? { limits.maxResponseSize }

    #if !os(Windows)
    /// The event loop group used for managing network operations.
    private let group: EventLoopGroup
    #endif

    /// Initializes a new instance of `GopherClient`.
    ///
    /// This initializer automatically selects the appropriate `EventLoopGroup` based on the running platform.
    ///
    /// - Parameters:
    ///   - timeout: Maximum time a request may take before failing. Defaults to no limit.
    ///   - maxResponseSize: Maximum response size in bytes before failing. Defaults to no limit.
    public convenience init(timeout: TimeInterval? = nil, maxResponseSize: Int? = nil) {
        self.init(limits: GopherRequestLimits(timeout: timeout, maxResponseSize: maxResponseSize))
    }

    /// Initializes a client whose requests all use the given limits by default.
    public init(limits: GopherRequestLimits) {
        self.limits = limits
        #if os(Windows)
            _ = WindowsSockets.initialize()
        #else
        #if os(Linux)
            self.group = MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount)
        #else
            if #available(macOS 10.14, iOS 12.0, tvOS 12.0, watchOS 6.0, visionOS 1.0, *) {
                self.group = NIOTSEventLoopGroup()
            } else {
                self.group = MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount)
            }
        #endif
        #endif
    }

    /// Cleans up resources when the instance is deinitialized.
    deinit {
        #if !os(Windows)
        self.shutdownEventLoopGroup()
        #endif
    }

    /// Sends a request to a Gopher server using a completion handler.
    ///
    /// This method asynchronously establishes a connection, sends the request, and calls the completion
    /// handler with the result.
    ///
    /// - Parameters:
    ///   - host: The host address of the Gopher server.
    ///   - port: The port of the Gopher server. Defaults to 70.
    ///   - message: The message to be sent to the server.
    ///   - completion: A closure that handles the result of the request. It takes a `Result` type
    ///     which either contains an array of `GopherItem` on success or an `Error` on failure.
    public func sendRequest(
        to host: String,
        port: Int = 70,
        message: String,
        completion: @escaping (Result<[GopherItem], Error>) -> Void
    ) {
        sendResponse(to: host, port: port, message: message, as: .menu) { result in
            completion(result.flatMap { response in
                guard case .menu(let items) = response else {
                    return .failure(GopherClientError.invalidResponse)
                }
                return .success(items)
            })
        }
    }

    public func sendResponse(
        to host: String,
        port: Int = 70,
        message: String,
        as responseKind: GopherResponseKind = .menu,
        completion: @escaping (Result<GopherClientResponse, Error>) -> Void
    ) {
        start(to: host, port: port, message: message, limits: limits) { result in
            completion(result.map { Self.response(from: $0, as: responseKind) })
        }
    }

    /// Starts a request and returns a closure that stops it.
    @discardableResult
    private func start(
        to host: String,
        port: Int,
        message: String,
        limits: GopherRequestLimits,
        completion: @escaping (Result<Data, Error>) -> Void
    ) -> @Sendable () -> Void {
        guard (0...Int(UInt16.max)).contains(port) else {
            completion(.failure(GopherClientError.invalidPort))
            return {}
        }

        #if os(Windows)
            completion(Result {
                try self.sendRawRequestSynchronously(to: host, port: port, message: message, limits: limits)
            })
            return {}
        #else
        let completionBox = SingleResultCompletion(completion)
        let connection = OpenConnection()
        var bootstrap = self.createDataBootstrap(message: message, limits: limits, connection: connection) {
            completionBox.complete($0)
        }
        if let timeout = limits.connectTimeout {
            // Bounds the connect attempt; the handler bounds the rest of the request.
            bootstrap = bootstrap.connectTimeout(.nanoseconds(Int64(timeout * 1_000_000_000)))
        }
        let logger = self.logger
        bootstrap.connect(host: host, port: port).whenComplete { result in
            switch result {
            case .success(let channel):
                channel.closeFuture.whenComplete { _ in
                    logger.info("Connection closed")
                }
            case .failure(let error):
                logger.info("Could not connect: \(error)")
                if case ChannelError.connectTimeout = error {
                    completionBox.complete(.failure(GopherClientError.timedOut))
                } else {
                    completionBox.complete(.failure(GopherClientError.cannotConnect(host: host)))
                }
            }
        }
        return {
            completionBox.complete(.failure(CancellationError()))
            connection.close()
        }
        #endif
    }

    public func sendRawRequest(
        to host: String,
        port: Int = 70,
        message: String,
        completion: @escaping (Result<Data, Error>) -> Void
    ) {
        sendResponse(to: host, port: port, message: message, as: .data) { result in
            completion(result.flatMap { response in
                guard case .data(let data) = response else {
                    return .failure(GopherClientError.invalidResponse)
                }
                return .success(data)
            })
        }
    }

    /// Sends a request to a Gopher server using Swift concurrency.
    ///
    /// This method asynchronously establishes a connection and sends the request,
    /// returning the result as an array of `GopherItem`.
    ///
    /// - Parameters:
    ///   - host: The host address of the Gopher server.
    ///   - port: The port of the Gopher server. Defaults to 70.
    ///   - message: The message to be sent to the server.
    ///
    /// - Returns: An array of `GopherItem` representing the server's response.
    ///
    /// - Throws: An error if the connection fails or the server returns an invalid response.
    @available(macOS 10.15, iOS 13.0, tvOS 12.0, watchOS 6.0, visionOS 1.0, * )
    public func sendRequest(to host: String, port: Int = 70, message: String) async throws
        -> [GopherItem]
    {
        return try await withCheckedThrowingContinuation { continuation in
            sendRequest(to: host, port: port, message: message) { result in
                switch result {
                case .success(let items):
                    continuation.resume(returning: items)
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    @available(macOS 10.15, iOS 13.0, tvOS 12.0, watchOS 6.0, visionOS 1.0, * )
    public func sendResponse(
        to host: String,
        port: Int = 70,
        message: String,
        as responseKind: GopherResponseKind = .menu
    ) async throws -> GopherClientResponse {
        try await withCheckedThrowingContinuation { continuation in
            sendResponse(to: host, port: port, message: message, as: responseKind) { result in
                switch result {
                case .success(let response):
                    continuation.resume(returning: response)
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    @available(macOS 10.15, iOS 13.0, tvOS 12.0, watchOS 6.0, visionOS 1.0, * )
    public func sendRawRequest(to host: String, port: Int = 70, message: String) async throws -> Data {
        try await sendRawRequest(to: host, port: port, message: message, limits: limits)
    }

    /// Fetches the exact bytes a server sends, with limits for this request only.
    ///
    /// Cancelling the task closes the connection and throws `CancellationError`. On Windows
    /// the request runs to its end first.
    @available(macOS 10.15, iOS 13.0, tvOS 12.0, watchOS 6.0, visionOS 1.0, * )
    public func sendRawRequest(
        to host: String,
        port: Int = 70,
        message: String,
        limits: GopherRequestLimits
    ) async throws -> Data {
        let request = RunningRequest()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let stop = start(to: host, port: port, message: message, limits: limits) { result in
                    continuation.resume(with: result)
                }
                request.started(stop)
            }
        } onCancel: {
            request.cancel()
        }
    }

    private static func response(from data: Data, as responseKind: GopherResponseKind) -> GopherClientResponse {
        switch responseKind {
        case .menu:
            return .menu(GopherResponseParser.parse(data: data))
        case .text:
            return .text(String(data: data, encoding: .utf8) ?? "")
        case .data:
            return .data(data)
        }
    }

    #if os(Windows)
    private func sendRawRequestSynchronously(
        to host: String, port: Int, message: String, limits: GopherRequestLimits
    ) throws -> Data {
        guard (0...Int(UInt16.max)).contains(port) else {
            throw GopherClientError.invalidPort
        }

        let deadline = limits.timeout.map { Date().addingTimeInterval($0) }
        let socket = try WindowsSockets.connect(host: host, port: port)
        defer { closesocket(socket) }
        if let timeout = limits.connectTimeout {
            WindowsSockets.setTimeout(socket, seconds: timeout)
        }

        var request = Array(message.utf8)
        try request.withUnsafeMutableBufferPointer { buffer in
            var sent = 0
            while sent < buffer.count {
                let result = send(socket, buffer.baseAddress! + sent, Int32(buffer.count - sent), 0)
                if result == SOCKET_ERROR {
                    throw GopherClientError.sendFailed(WSAGetLastError())
                }
                sent += Int(result)
            }
        }

        var response = Data()
        var receiveBuffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let received = receiveBuffer.withUnsafeMutableBufferPointer { buffer in
                recv(socket, buffer.baseAddress!, Int32(buffer.count), 0)
            }
            if received == 0 {
                break
            }
            if received == SOCKET_ERROR {
                let error = WSAGetLastError()
                if error == WSAETIMEDOUT {
                    throw GopherClientError.timedOut
                }
                throw GopherClientError.receiveFailed(error)
            }
            response.append(receiveBuffer, count: Int(received))
            if let maxResponseSize = limits.maxResponseSize, response.count > maxResponseSize {
                throw GopherClientError.responseTooLarge(limit: maxResponseSize)
            }
            if let deadline, Date() > deadline {
                throw GopherClientError.timedOut
            }
        }

        return response
    }
    #else
    private func createDataBootstrap(
        message: String,
        limits: GopherRequestLimits,
        connection: OpenConnection,
        completion: @escaping @Sendable (Result<Data, Error>) -> Void
    ) -> NIOClientTCPBootstrapProtocol {
        // Connecting can open one channel per address, so each one gets its own handler.
        let initialize: @Sendable (Channel) -> EventLoopFuture<Void> = { channel in
            channel.eventLoop.makeCompletedFuture {
                try connection.add(channel)
                try channel.pipeline.syncOperations.addHandler(
                    GopherDataResponseHandler(message: message, limits: limits, completion: completion))
            }
        }

        #if !os(Linux)
            if #available(macOS 10.14, iOS 12.0, tvOS 12.0, watchOS 6.0, visionOS 1.0, *) {
                return NIOTSConnectionBootstrap(group: group)
                    .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                    // Fail at once when the network is down or the server refuses, instead of
                    // waiting for that to change until the timeout.
                    .channelOption(NIOTSChannelOptions.waitForActivity, value: false)
                    .channelInitializer(initialize)
            }
        #endif
        return ClientBootstrap(group: group)
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .channelInitializer(initialize)
    }

    private func shutdownEventLoopGroup() {
        do {
            try group.syncShutdownGracefully()
        } catch {
            logger.info("Failed to shutdown event loop group: \(error)")
        }
    }
    #endif
}

#if os(Windows)
enum WindowsSockets {
    static func initialize() -> Bool {
        var data = WSADATA()
        return WSAStartup(0x0202, &data) == 0
    }

    static func connect(host: String, port: Int) throws -> SOCKET {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP.rawValue

        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &result)
        guard status == 0, let first = result else {
            throw GopherClientError.resolveFailed(status)
        }
        defer { freeaddrinfo(first) }

        var current: UnsafeMutablePointer<addrinfo>? = first
        while let info = current {
            let socketHandle = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if socketHandle != INVALID_SOCKET {
                if WinSDK.connect(socketHandle, info.pointee.ai_addr, Int32(info.pointee.ai_addrlen)) == 0 {
                    return socketHandle
                }
                closesocket(socketHandle)
            }
            current = info.pointee.ai_next
        }

        throw GopherClientError.connectFailed(WSAGetLastError())
    }

    static func setTimeout(_ socket: SOCKET, seconds: TimeInterval) {
        var milliseconds = DWORD(max(1, min(seconds * 1000, Double(DWORD.max))))
        for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
            withUnsafePointer(to: &milliseconds) {
                _ = setsockopt(
                    socket,
                    SOL_SOCKET,
                    option,
                    UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self),
                    Int32(MemoryLayout<DWORD>.size)
                )
            }
        }
    }
}
#endif
