import VoxCore
import Foundation

/// 仅隔离外部 WebSocket I/O，允许测试使用可控的事件流。
protocol RealtimeTranscriptionTransport: Sendable {
    func connect(request: URLRequest) async throws
    func send(_ data: Data) async throws
    func send(_ frame: RealtimeWireFrame) async throws
    func receive() async throws -> Data
    func close() async
}

extension RealtimeTranscriptionTransport {
    func send(_ frame: RealtimeWireFrame) async throws {
        switch frame {
        case .text(let data), .binary(let data): try await send(data)
        }
    }
}

protocol RealtimeWebSocket: Sendable {
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func receive() async throws -> URLSessionWebSocketTask.Message
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
}

extension URLSessionWebSocketTask: RealtimeWebSocket {}

actor DefaultRealtimeTranscriptionTransport: RealtimeTranscriptionTransport {
    private var socket: (any RealtimeWebSocket)?
    private let session: URLSession

    init(socket: (any RealtimeWebSocket)? = nil) {
        self.socket = socket
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 8
        session = URLSession(configuration: configuration)
    }

    func connect(request: URLRequest) async throws {
        guard socket == nil else { throw RealtimeTranscriptionError.protocolRejected }
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = 1_048_576
        socket = task
        task.resume()
    }

    func send(_ data: Data) async throws {
        guard String(data: data, encoding: .utf8) != nil else {
            throw RealtimeTranscriptionError.connectionFailed
        }
        try await send(.text(data))
    }

    func send(_ frame: RealtimeWireFrame) async throws {
        guard let socket else { throw RealtimeTranscriptionError.connectionFailed }
        do {
            switch frame {
            case .text(let data):
                guard let text = String(data: data, encoding: .utf8) else { throw RealtimeTranscriptionError.connectionFailed }
                try await socket.send(.string(text))
            case .binary(let data):
                try await socket.send(.data(data))
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch { throw RealtimeTranscriptionError.connectionFailed }
    }

    func receive() async throws -> Data {
        guard let socket else { throw RealtimeTranscriptionError.connectionFailed }
        do {
            switch try await socket.receive() {
            case .data(let data): return data
            case .string(let text): return Data(text.utf8)
            @unknown default: throw RealtimeTranscriptionError.invalidEvent
            }
        } catch { throw RealtimeTranscriptionError.connectionFailed }
    }

    func close() async {
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        session.invalidateAndCancel()
    }
}
