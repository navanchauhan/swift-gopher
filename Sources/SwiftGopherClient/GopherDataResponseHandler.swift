import Foundation

#if !os(Windows)
import Logging
import NIO

final class GopherDataResponseHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private var accumulatedData = ByteBuffer()
    private var didComplete = false
    private var timeoutTask: Scheduled<Void>?
    private var idleTask: Scheduled<Void>?
    private let message: String
    private let limits: GopherRequestLimits
    private let completion: (Result<Data, Error>) -> Void
    private let logger = Logger(label: "com.navanchauhan.gopher.client.data-handler")

    init(
        message: String,
        limits: GopherRequestLimits = GopherRequestLimits(),
        completion: @escaping (Result<Data, Error>) -> Void
    ) {
        self.message = message
        self.limits = limits
        self.completion = completion
    }

    func channelActive(context: ChannelHandlerContext) {
        timeoutTask = fail(context: context, after: limits.timeout)
        idleTask = fail(context: context, after: limits.idleTimeout)

        var buffer = context.channel.allocator.buffer(capacity: message.utf8.count)
        buffer.writeString(message)
        context.writeAndFlush(wrapOutboundOut(buffer), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !didComplete else { return }
        var buffer = unwrapInboundIn(data)
        accumulatedData.writeBuffer(&buffer)

        idleTask?.cancel()
        idleTask = fail(context: context, after: limits.idleTimeout)

        if let maxResponseSize = limits.maxResponseSize, accumulatedData.readableBytes > maxResponseSize {
            fail(context: context, error: GopherClientError.responseTooLarge(limit: maxResponseSize))
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        timeoutTask?.cancel()
        idleTask?.cancel()
        guard !didComplete else { return }
        didComplete = true
        var copy = accumulatedData
        completion(.success(Data(copy.readBytes(length: copy.readableBytes) ?? [])))
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        logger.info("Error: \(error)")
        fail(context: context, error: GopherClientError.connectionLost)
    }

    private func fail(context: ChannelHandlerContext, after seconds: TimeInterval?) -> Scheduled<Void>? {
        guard let seconds else { return nil }
        let loopBoundContext = NIOLoopBound(context, eventLoop: context.eventLoop)
        let loopBoundSelf = NIOLoopBound(self, eventLoop: context.eventLoop)
        return context.eventLoop.scheduleTask(in: .nanoseconds(Int64(seconds * 1_000_000_000))) {
            loopBoundSelf.value.fail(context: loopBoundContext.value, error: GopherClientError.timedOut)
        }
    }

    private func fail(context: ChannelHandlerContext, error: Error) {
        timeoutTask?.cancel()
        idleTask?.cancel()
        guard !didComplete else {
            context.close(promise: nil)
            return
        }
        didComplete = true
        completion(.failure(error))
        context.close(promise: nil)
    }
}
#endif
