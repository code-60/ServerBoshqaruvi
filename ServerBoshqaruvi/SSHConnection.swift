import CryptoKit
import Foundation
import NIOCore
import NIOPosix
import NIOSSH

enum SSHFailure: LocalizedError {
    case unknownHost(String)
    case changedHost(expected: String, actual: String)
    case invalidHostKey
    case passwordUnavailable
    case rejectedPassword
    case unreachable
    case timedOut
    case connectionLost
    case commandFailed
    case invalidOverview
    case panelUnavailable

    var errorDescription: String? {
        switch self {
        case .unknownHost(let fingerprint):
            "Сверьте отпечаток ключа сервера: \(fingerprint)"
        case .changedHost(let expected, let actual):
            "Ключ сервера изменился. Сохранённый отпечаток: \(expected). Текущий: \(actual). Проверьте ключ через доверенный доступ к серверу."
        case .invalidHostKey:
            "Не удалось прочитать ключ SSH-сервера."
        case .passwordUnavailable:
            "Сервер не предлагает вход по паролю."
        case .rejectedPassword:
            "Сервер отклонил пароль для root."
        case .unreachable:
            "Не удалось подключиться. Проверьте адрес, порт SSH и доступность сервера."
        case .timedOut:
            "Сервер не ответил вовремя."
        case .connectionLost:
            "SSH-соединение прервано или сервер отклонил соединение."
        case .commandFailed:
            "Сервер не смог выполнить команду."
        case .panelUnavailable:
            "Не удалось получить ответ панели. Проверьте Python 3.11 или новее на сервере и обновите список перед повтором."
        case .invalidOverview:
            "Сервер вернул неполные или неподдерживаемые данные обзора."
        }
    }
}

struct SSHConnection: Sendable {
    private let channel: Channel

    var isActive: Bool { channel.isActive }

    func waitForClose() async {
        _ = try? await channel.closeFuture.get()
    }

    func openSFTP() async throws -> SFTPClient {
        try await SFTPClient.open(on: channel)
    }

    static func connect(address: String, port: Int, password: String, trustedFingerprint: String?) async throws -> SSHConnection {
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let authenticated = loop.makePromise(of: Void.self)
        let channel: Channel

        do {
            channel = try await ClientBootstrap(group: loop)
                .connectTimeout(.seconds(8))
                .channelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        let client = SSHClientConfiguration(
                            userAuthDelegate: PasswordAuthentication(password: password),
                            serverAuthDelegate: VerifyHostKey(trustedFingerprint: trustedFingerprint)
                        )
                        let ssh = NIOSSHHandler(role: .client(client), allocator: channel.allocator) { inbound, _ in
                            inbound.eventLoop.makeFailedFuture(SSHFailure.commandFailed)
                        }
                        try channel.pipeline.syncOperations.addHandlers(ssh, AuthenticationHandler(authenticated))
                    }
                }
                .connect(host: address, port: port)
                .get()
        } catch {
            authenticated.fail(error)
            try Task.checkCancellation()
            throw SSHFailure.unreachable
        }

        do {
            try await withTaskCancellationHandler {
                try await authenticated.futureResult.get()
                try Task.checkCancellation()
            } onCancel: {
                channel.close(promise: nil)
            }
            return SSHConnection(channel: channel)
        } catch {
            channel.close(promise: nil)
            try Task.checkCancellation()
            throw (error as? SSHFailure) ?? SSHFailure.connectionLost
        }
    }

    func loadOverview() async throws -> ServerOverview {
        let output = try await execute(ServerOverview.command, timeoutSeconds: 12)
        return try ServerOverview(output: output)
    }

    func manage(_ request: HostingRequest) async throws -> HostingResponse {
        guard let url = Bundle.main.url(forResource: "Hosting", withExtension: "py") else {
            throw SSHFailure.panelUnavailable
        }
        var input = try Data(contentsOf: url)
        // Only the bundled program length enters the shell. All form values travel via stdin.
        let command = "python3 -IB -c 'import sys; exec(sys.stdin.buffer.read(\(input.count)))'"
        input.append(try JSONEncoder().encode(request))
        input.append(10)
        let output: String
        do {
            output = try await execute(command, input: input, timeoutSeconds: request.timeout)
        } catch SSHFailure.commandFailed {
            throw SSHFailure.panelUnavailable
        }
        guard let response = try? JSONDecoder().decode(HostingResponse.self, from: Data(output.utf8)) else {
            throw SSHFailure.panelUnavailable
        }
        if let error = response.error { throw HostingError(message: error, unconfirmed: response.unconfirmed == true) }
        return response
    }

    private func execute(_ command: String, input: Data? = nil, timeoutSeconds: Int64) async throws -> String {
        let loop = channel.eventLoop
        let result = loop.makePromise(of: String.self)
        let timeout = loop.scheduleTask(in: .seconds(timeoutSeconds)) {
            result.fail(SSHFailure.timedOut)
        }
        defer { timeout.cancel() }

        loop.execute {
            do {
                let ssh = try channel.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                let child = loop.makePromise(of: Channel.self)
                ssh.createChannel(child) { channel, _ in
                    channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandler(CommandHandler(command, input, result))
                    }
                }
                child.futureResult.whenSuccess { child in
                    result.futureResult.whenFailure { _ in child.close(promise: nil) }
                }
                child.futureResult.cascadeFailure(to: result)
            } catch {
                result.fail(error)
            }
        }

        do {
            let output = try await withTaskCancellationHandler {
                try await result.futureResult.get()
            } onCancel: {
                result.fail(CancellationError())
            }
            try Task.checkCancellation()
            return output
        } catch {
            try Task.checkCancellation()
            throw (error as? SSHFailure) ?? SSHFailure.connectionLost
        }
    }

    func close() {
        channel.close(promise: nil)
    }
}

private final class PasswordAuthentication: NIOSSHClientUserAuthenticationDelegate {
    private var password: String?

    init(password: String) {
        self.password = password
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        guard let password else {
            nextChallengePromise.fail(SSHFailure.rejectedPassword)
            return
        }
        self.password = nil
        guard availableMethods.contains(.password) else {
            nextChallengePromise.fail(SSHFailure.passwordUnavailable)
            return
        }
        nextChallengePromise.succeed(.init(
            username: "root",
            serviceName: "",
            offer: .password(.init(password: password))
        ))
    }
}

private struct VerifyHostKey: NIOSSHClientServerAuthenticationDelegate {
    let trustedFingerprint: String?

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let keyParts = String(openSSHPublicKey: hostKey).split(separator: " ")
        guard keyParts.count >= 2, let bytes = Data(base64Encoded: String(keyParts[1])) else {
            validationCompletePromise.fail(SSHFailure.invalidHostKey)
            return
        }
        let digest = Data(SHA256.hash(data: bytes)).base64EncodedString().replacingOccurrences(of: "=", with: "")
        let fingerprint = "SHA256:" + digest
        guard let trustedFingerprint else {
            validationCompletePromise.fail(SSHFailure.unknownHost(fingerprint))
            return
        }
        guard fingerprint == trustedFingerprint else {
            validationCompletePromise.fail(SSHFailure.changedHost(expected: trustedFingerprint, actual: fingerprint))
            return
        }
        validationCompletePromise.succeed(())
    }
}

private final class AuthenticationHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    private var result: EventLoopPromise<Void>?
    private var timeout: Scheduled<Void>?

    init(_ result: EventLoopPromise<Void>) {
        self.result = result
    }

    func channelActive(context: ChannelHandlerContext) {
        let channel = context.channel
        timeout = context.eventLoop.scheduleTask(in: .seconds(12)) {
            channel.pipeline.fireErrorCaught(SSHFailure.timedOut)
        }
        context.fireChannelActive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent {
            finish(.success(()))
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        finish(.failure(error))
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish(.failure(SSHFailure.connectionLost))
        context.fireChannelInactive()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        finish(.failure(SSHFailure.connectionLost))
    }

    private func finish(_ outcome: Result<Void, Error>) {
        timeout?.cancel()
        result?.completeWith(outcome)
        result = nil
    }
}

private final class CommandHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData
    private var result: EventLoopPromise<String>?
    private var buffer = ByteBuffer()
    private var exitStatus: Int?

    private let command: String
    private var input: Data?

    init(_ command: String, _ input: Data?, _ result: EventLoopPromise<String>) {
        self.command = command
        self.input = input
        self.result = result
    }

    func channelActive(context: ChannelHandlerContext) {
        let channel = context.channel
        let request = SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true)
        context.triggerUserOutboundEvent(request).whenFailure { _ in
            channel.pipeline.fireErrorCaught(SSHFailure.commandFailed)
        }
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let data = unwrapInboundIn(data)
        guard data.type == .channel, case .byteBuffer(let bytes) = data.data else { return }
        guard buffer.readableBytes + bytes.readableBytes <= 4 * 1024 * 1024 else {
            errorCaught(context: context, error: SSHFailure.commandFailed)
            return
        }
        buffer.writeImmutableBuffer(bytes)
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case is ChannelSuccessEvent:
            guard let input else { return }
            self.input = nil
            let channel = context.channel
            let payload = SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(bytes: input)))
            channel.writeAndFlush(payload).whenFailure { _ in
                channel.pipeline.fireErrorCaught(SSHFailure.commandFailed)
            }
        case let status as SSHChannelRequestEvent.ExitStatus:
            exitStatus = status.exitStatus
        case is ChannelFailureEvent:
            errorCaught(context: context, error: SSHFailure.commandFailed)
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if exitStatus == 0 {
            result?.succeed(String(decoding: buffer.readableBytesView, as: UTF8.self))
        } else {
            result?.fail(exitStatus == nil ? SSHFailure.connectionLost : SSHFailure.commandFailed)
        }
        result = nil
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        result?.fail(error)
        result = nil
        context.close(promise: nil)
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        result?.fail(SSHFailure.connectionLost)
        result = nil
    }
}
