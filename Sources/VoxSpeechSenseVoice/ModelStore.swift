import CryptoKit
import Foundation
import Darwin
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization
import VoxCore

public struct SenseVoiceModelManifest: Sendable, Equatable {
    public let modelFileName: String
    public let tokensFileName: String
    public let modelURL: URL
    public let tokensURL: URL
    public let modelSHA256: String
    public let tokensSHA256: String

    public init(
        modelFileName: String = "sensevoice-small-int8.onnx",
        tokensFileName: String = "tokens.txt",
        modelURL: URL,
        tokensURL: URL,
        modelSHA256: String,
        tokensSHA256: String
    ) {
        self.modelFileName = modelFileName
        self.tokensFileName = tokensFileName
        self.modelURL = modelURL
        self.tokensURL = tokensURL
        self.modelSHA256 = modelSHA256.lowercased()
        self.tokensSHA256 = tokensSHA256.lowercased()
    }
}

public struct SenseVoiceModelPaths: Sendable, Equatable {
    public let modelURL: URL
    public let tokensURL: URL

    public init(modelURL: URL, tokensURL: URL) {
        self.modelURL = modelURL
        self.tokensURL = tokensURL
    }
}

public enum SenseVoiceModelStoreError: Error, Sendable, Equatable {
    case invalidChecksum(file: SenseVoiceModelFile)
    case missingInstalledFile(file: SenseVoiceModelFile)
    case unavailable
}

public enum SenseVoiceModelFile: String, Sendable, Equatable {
    case model
    case tokens
}

public protocol SenseVoiceModelDownloading: Sendable {
    func download(
        from source: URL,
        to destination: URL,
        progress: @escaping @Sendable (_ completed: Int64, _ total: Int64) -> Void
    ) async throws
}

public protocol SenseVoiceFileSystem: Sendable {
    func fileExists(at url: URL) -> Bool
    func createDirectory(at url: URL) throws
    func removeItem(at url: URL) throws
    func replaceItem(at destination: URL, with source: URL) throws
    func atomicallyActivate(model: URL, tokens: URL, in directory: URL, modelFileName: String, tokensFileName: String) throws
    func sha256(of url: URL) throws -> String
}

public struct SystemSenseVoiceFileSystem: SenseVoiceFileSystem, Sendable {
    public init() {}

    public func fileExists(at url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    public func createDirectory(at url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    public func removeItem(at url: URL) throws {
        guard fileExists(at: url) else { return }
        try FileManager.default.removeItem(at: url)
    }

    public func replaceItem(at destination: URL, with source: URL) throws {
        if fileExists(at: destination) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: source)
        } else {
            try FileManager.default.moveItem(at: source, to: destination)
        }
    }

    public func atomicallyActivate(model: URL, tokens: URL, in directory: URL, modelFileName: String, tokensFileName: String) throws {
        let activation = directory.appendingPathComponent(".sensevoice-activation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: activation) }
        try createDirectory(at: activation)
        try FileManager.default.moveItem(at: model, to: activation.appendingPathComponent(modelFileName))
        try FileManager.default.moveItem(at: tokens, to: activation.appendingPathComponent(tokensFileName))
        let active = directory.appendingPathComponent("active")
        if fileExists(at: active) {
            _ = try FileManager.default.replaceItemAt(active, withItemAt: activation)
        } else {
            try FileManager.default.moveItem(at: activation, to: active)
        }
    }

    public func sha256(of url: URL) throws -> String {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(descriptor) }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { bytes in
                read(descriptor, bytes.baseAddress, bytes.count)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if count == 0 { break }
            hasher.update(data: Data(bytes: buffer, count: count))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

public struct URLSessionSenseVoiceModelDownloader: SenseVoiceModelDownloading, Sendable {
    public init() {}

    public func download(
        from source: URL,
        to destination: URL,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        let (temporary, response) = try await URLSession.shared.download(from: source)
        let total = response.expectedContentLength
        progress(total > 0 ? total : 1, total)
        try FileManager.default.moveItem(at: temporary, to: destination)
    }
}

public final class SenseVoiceModelStore: ModelLoadingStateProviding, Sendable {
    private struct State: Sendable {
        var loading: ModelLoadingState = .idle
        var task: Task<SenseVoiceModelPaths, Error>?
    }

    public let manifest: SenseVoiceModelManifest
    public let cacheDirectory: URL
    private let downloader: any SenseVoiceModelDownloading
    private let fileSystem: any SenseVoiceFileSystem
    private let state = Mutex(State())
    private let loadingRelay = AsyncValueRelay<ModelLoadingState>(.idle)

    public init(
        manifest: SenseVoiceModelManifest,
        cacheDirectory: URL,
        downloader: any SenseVoiceModelDownloading = URLSessionSenseVoiceModelDownloader(),
        fileSystem: any SenseVoiceFileSystem = SystemSenseVoiceFileSystem()
    ) {
        self.manifest = manifest
        self.cacheDirectory = cacheDirectory
        self.downloader = downloader
        self.fileSystem = fileSystem
    }

    public var modelLoadingState: ModelLoadingState { loadingRelay.value }
    public func modelLoadingStates() -> AsyncStream<ModelLoadingState> { loadingRelay.stream() }

    public func installedPaths() -> SenseVoiceModelPaths? {
        let paths = paths
        guard fileSystem.fileExists(at: paths.modelURL), fileSystem.fileExists(at: paths.tokensURL),
              (try? fileSystem.sha256(of: paths.modelURL)) == manifest.modelSHA256,
              (try? fileSystem.sha256(of: paths.tokensURL)) == manifest.tokensSHA256 else { return nil }
        return paths
    }

    @discardableResult
    public func prepare() async throws -> SenseVoiceModelPaths {
        if let installed = installedPaths() {
            publishState(.ready)
            return installed
        }
        let (task, owner) = state.withLock { state -> (Task<SenseVoiceModelPaths, Error>, Bool) in
            if let task = state.task { return (task, false) }
            let task = Task { [self] in try await install() }
            state.task = task
            return (task, true)
        }
        defer {
            if owner { state.withLock { $0.task = nil } }
        }
        do {
            let result = try await task.value
            if owner { publishState(.ready) }
            return result
        } catch is CancellationError {
            if owner { publishState(.idle) }
            throw CancellationError()
        } catch {
            if owner { publishState(.failed("model_preparation")) }
            throw error
        }
    }

    public func cancel() {
        state.withLock { $0.task?.cancel() }
    }

    private var paths: SenseVoiceModelPaths {
        let active = cacheDirectory.appendingPathComponent("active", isDirectory: true)
        return SenseVoiceModelPaths(
            modelURL: active.appendingPathComponent(manifest.modelFileName),
            tokensURL: active.appendingPathComponent(manifest.tokensFileName)
        )
    }

    private func install() async throws -> SenseVoiceModelPaths {
        try Task.checkCancellation()
        try fileSystem.createDirectory(at: cacheDirectory)
        let model = cacheDirectory.appendingPathComponent(".sensevoice-model.part")
        let tokens = cacheDirectory.appendingPathComponent(".sensevoice-tokens.part")
        try? fileSystem.removeItem(at: model)
        try? fileSystem.removeItem(at: tokens)

        publishState(.downloading(progress: 0))
        defer {
            try? fileSystem.removeItem(at: model)
            try? fileSystem.removeItem(at: tokens)
        }
        try await withTaskCancellationHandler {
            try await downloader.download(from: manifest.modelURL, to: model) { [weak self] completed, total in
            guard let self else { return }
            let fraction = total > 0 ? Double(completed) / Double(total) : 0
            self.publishState(.downloading(progress: min(0.5, max(0, fraction * 0.5))))
            }
        } onCancel: { [fileSystem, model] in
            try? fileSystem.removeItem(at: model)
        }
        try Task.checkCancellation()
        guard try fileSystem.sha256(of: model) == manifest.modelSHA256 else {
            try? fileSystem.removeItem(at: model)
            throw SenseVoiceModelStoreError.invalidChecksum(file: .model)
        }

        try await withTaskCancellationHandler {
            try await downloader.download(from: manifest.tokensURL, to: tokens) { [weak self] completed, total in
            guard let self else { return }
            let fraction = total > 0 ? Double(completed) / Double(total) : 0
            self.publishState(.downloading(progress: 0.5 + min(0.5, max(0, fraction * 0.5))))
            }
        } onCancel: { [fileSystem, tokens] in
            try? fileSystem.removeItem(at: tokens)
        }
        try Task.checkCancellation()
        guard try fileSystem.sha256(of: tokens) == manifest.tokensSHA256 else {
            try? fileSystem.removeItem(at: model)
            try? fileSystem.removeItem(at: tokens)
            throw SenseVoiceModelStoreError.invalidChecksum(file: .tokens)
        }

        publishState(.loading)
        try Task.checkCancellation()
        try fileSystem.atomicallyActivate(model: model, tokens: tokens, in: cacheDirectory,
                                          modelFileName: manifest.modelFileName,
                                          tokensFileName: manifest.tokensFileName)
        return paths
    }

    private func publishState(_ value: ModelLoadingState) {
        state.withLock { $0.loading = value }
        loadingRelay.send(value)
    }
}
