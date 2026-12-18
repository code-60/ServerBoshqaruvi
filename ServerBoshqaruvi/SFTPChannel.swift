import Foundation
import NIOCore
import NIOSSH

enum SFTPError: LocalizedError {
    case unavailable
    case closed
    case timedOut
    case invalidReply
    case unsupportedVersion
    case status(UInt32)
    case unsupportedFile
    case alreadyExists
    case changedFile
    case replacementUnavailable
    case invalidName
    case invalidText
    case textTooLarge
    case folderNotEmpty

    var errorDescription: String? {
        switch self {
        case .unavailable: "SSH-сервер отклонил открытие SFTP."
        case .closed: "Соединение для передачи файлов закрылось."
        case .timedOut: "SFTP-сервер не ответил вовремя."
        case .invalidReply: "SFTP-сервер вернул неподдерживаемый ответ."
        case .unsupportedVersion: "Сервер не поддерживает SFTP версии 3."
        case .status(2): "Файл или папка больше не существует."
        case .status(3): "Сервер отказал в доступе к файлу или папке."
        case .status(8): "SFTP-сервер не поддерживает эту операцию."
        case .status(let code): "SFTP-сервер отклонил операцию. Код ошибки \(code)."
        case .unsupportedFile: "Для передачи выберите обычный файл."
        case .alreadyExists: "Это имя уже занято. Выберите другое."
        case .changedFile: "Данные на сервере изменились. Скопируйте нужные правки и обновите список."
        case .replacementUnavailable: "Сервер не поддерживает безопасную замену этого файла."
        case .invalidName: "Введите имя без косой черты и управляющих символов. Точки «.» и «..» недопустимы."
        case .invalidText: "Редактор открывает только текст UTF-8 без нулевых байтов."
        case .textTooLarge: "Для редактора выберите текстовый файл размером до 1 МиБ."
        case .folderNotEmpty: "Не удалось удалить папку. Убедитесь, что она пуста и доступна для удаления."
        }
    }
}

// SFTP v3 message types used by this client.
enum SFTPMessage: UInt8, Sendable {
    case initialize = 1, version, open, close, read, write, lstat
    case setHandleAttributes = 10, openDirectory, readDirectory, remove, makeDirectory, removeDirectory
    case realPath = 16, rename = 18
    case status = 101, handle, data, name, attributes
    case extended = 200
}

struct SFTPReply: Sendable {
    let type: SFTPMessage
    var payload: ByteBuffer

    func status() throws -> UInt32 {
        guard type == .status, let code: UInt32 = payload.getInteger(at: payload.readerIndex) else { throw SFTPError.invalidReply }
        return code
    }

    func requireSuccess() throws {
        let code = try status()
        if code != 0 { throw SFTPError.status(code) }
    }

    func require(_ expected: SFTPMessage) throws {
        if type == .status { throw SFTPError.status(try status()) }
        guard type == expected else { throw SFTPError.invalidReply }
    }
}

extension ByteBuffer {
    mutating func writeSFTPString(_ string: String) {
        writeInteger(UInt32(string.utf8.count))
        writeString(string)
    }

    mutating func writeSFTPBytes(_ bytes: ByteBuffer) {
        writeInteger(UInt32(bytes.readableBytes))
        writeImmutableBuffer(bytes)
    }

    mutating func readSFTPBytes() throws -> ByteBuffer {
        guard let length: UInt32 = readInteger(), let bytes = readSlice(length: Int(length)) else {
            throw SFTPError.invalidReply
        }
        return bytes
    }

    mutating func readSFTPString() throws -> String {
        let bytes = try readSFTPBytes()
        guard let string = String(bytes: bytes.readableBytesView, encoding: .utf8) else {
            throw SFTPError.invalidReply
        }
        return string
    }
}

final class SFTPChannelHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData

    private struct Pending {
        let id: UInt32
        let result: EventLoopPromise<SFTPReply>
        let timeout: Scheduled<Void>
    }

    private var ready: EventLoopPromise<SFTPClient>?
    private var context: ChannelHandlerContext?
    private var incoming = ByteBuffer()
    private var nextID: UInt32 = 0
    private var pending: Pending?

    init(ready: EventLoopPromise<SFTPClient>) {
        self.ready = ready
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func channelActive(context: ChannelHandlerContext) {
        let channel = context.channel
        let request = SSHChannelRequestEvent.SubsystemRequest(subsystem: "sftp", wantReply: true)
        context.triggerUserOutboundEvent(request).whenFailure { _ in
            channel.pipeline.fireErrorCaught(SFTPError.unavailable)
        }
        context.fireChannelActive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case is ChannelSuccessEvent:
            guard ready != nil else { return }
            var version = ByteBuffer()
            version.writeInteger(UInt32(3))
            send(.initialize, id: nil, payload: version, through: context.channel)
        case is ChannelFailureEvent:
            errorCaught(context: context, error: SFTPError.unavailable)
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func request(_ type: SFTPMessage, payload: ByteBuffer) throws -> EventLoopFuture<SFTPReply> {
        guard let context, context.channel.isActive, ready == nil, pending == nil else { throw SFTPError.closed }
        let channel = context.channel
        nextID &+= 1
        let result = context.eventLoop.makePromise(of: SFTPReply.self)
        let timeout = context.eventLoop.scheduleTask(in: .seconds(20)) {
            channel.pipeline.fireErrorCaught(SFTPError.timedOut)
        }
        pending = Pending(id: nextID, result: result, timeout: timeout)
        send(type, id: nextID, payload: payload, through: channel)
        return result.futureResult
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let ssh = unwrapInboundIn(data)
        guard ssh.type == .channel, case .byteBuffer(let bytes) = ssh.data else { return }
        incoming.writeImmutableBuffer(bytes)

        do {
            while let length: UInt32 = incoming.getInteger(at: incoming.readerIndex) {
                guard (1...1_048_576).contains(length) else { throw SFTPError.invalidReply }
                guard incoming.readableBytes >= 4 + Int(length) else { break }
                incoming.moveReaderIndex(forwardBy: 4)
                guard var packet = incoming.readSlice(length: Int(length)),
                      let code: UInt8 = packet.readInteger(),
                      let type = SFTPMessage(rawValue: code) else { throw SFTPError.invalidReply }

                if let ready {
                    guard type == .version, let version: UInt32 = packet.readInteger() else {
                        throw SFTPError.invalidReply
                    }
                    guard version == 3 else { throw SFTPError.unsupportedVersion }
                    var atomicReplace = false
                    while packet.readableBytes > 0 {
                        let name = try packet.readSFTPString()
                        let value = try packet.readSFTPBytes()
                        if name == "posix-rename@openssh.com", String(bytes: value.readableBytesView, encoding: .ascii) == "1" {
                            atomicReplace = true
                        }
                    }
                    self.ready = nil
                    ready.succeed(SFTPClient(channel: context.channel, atomicReplace: atomicReplace))
                } else {
                    guard let pending, let id: UInt32 = packet.readInteger(), id == pending.id else {
                        throw SFTPError.invalidReply
                    }
                    self.pending = nil
                    pending.timeout.cancel()
                    pending.result.succeed(SFTPReply(type: type, payload: packet))
                }
            }
            incoming.discardReadBytes()
        } catch {
            errorCaught(context: context, error: error)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish(SFTPError.closed)
        context.fireChannelInactive()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        finish(SFTPError.closed)
        self.context = nil
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        finish(error)
        context.close(promise: nil)
    }

    private func send(_ type: SFTPMessage, id: UInt32?, payload: ByteBuffer, through channel: Channel) {
        var frame = ByteBuffer()
        frame.writeInteger(UInt32(1 + (id == nil ? 0 : 4) + payload.readableBytes))
        frame.writeInteger(type.rawValue)
        if let id { frame.writeInteger(id) }
        frame.writeImmutableBuffer(payload)
        channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(frame))).whenFailure { _ in
            channel.pipeline.fireErrorCaught(SFTPError.closed)
        }
    }

    private func finish(_ error: Error) {
        ready?.fail(error)
        ready = nil
        pending?.timeout.cancel()
        pending?.result.fail(error)
        pending = nil
    }
}
