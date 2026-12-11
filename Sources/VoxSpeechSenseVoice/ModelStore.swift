import CryptoKit
import Foundation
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

    public func sha256(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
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

public final class SenseVoiceModelStore: ModelLoadingStateProviding, @unchecked Sendable {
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
            setState(.ready)
            return installed
        }
        if let task = state.withLock({ $0.task }) { return try await task.value }

        let task = Task { [self] in try await install() }
        state.withLock { $0.task = task }
        defer { state.withLock { $0.task = nil } }
        do {
            let result = try await task.value
            setState(.ready)
            return result
        } catch is CancellationError {
            setState(.idle)
            throw CancellationError()
        } catch {
            setState(.failed("model_preparation"))
            throw error
        }
    }

    public func cancel() {
        state.withLock { $0.task?.cancel() }
    }

    private var paths: SenseVoiceModelPaths {
        SenseVoiceModelPaths(
            modelURL: cacheDirectory.appendingPathComponent(manifest.modelFileName),
            tokensURL: cacheDirectory.appendingPathComponent(manifest.tokensFileName)
        )
    }

    private func install() async throws -> SenseVoiceModelPaths {
        try Task.checkCancellation()
        try fileSystem.createDirectory(at: cacheDirectory)
        let model = paths.modelURL
        let tokens = paths.tokensURL
        let modelPart = model.appendingPathExtension("part")
        let tokensPart = tokens.appendingPathExtension("part")
        try? fileSystem.removeItem(at: modelPart)
        try? fileSystem.removeItem(at: tokensPart)

        setState(.downloading(progress: 0))
        try await downloader.download(from: manifest.modelURL, to: modelPart) { [weak self] completed, total in
            guard let self else { return }
            let fraction = total > 0 ? Double(completed) / Double(total) : 0
            self.setState(.downloading(progress: min(0.5, max(0, fraction * 0.5))))
        }
        try Task.checkCancellation()
        guard try fileSystem.sha256(of: modelPart) == manifest.modelSHA256 else {
            try? fileSystem.removeItem(at: modelPart)
            throw SenseVoiceModelStoreError.invalidChecksum(file: .model)
        }

        try await downloader.download(from: manifest.tokensURL, to: tokensPart) { [weak self] completed, total in
            guard let self else { return }
            let fraction = total > 0 ? Double(completed) / Double(total) : 0
            self.setState(.downloading(progress: 0.5 + min(0.5, max(0, fraction * 0.5))))
        }
        try Task.checkCancellation()
        guard try fileSystem.sha256(of: tokensPart) == manifest.tokensSHA256 else {
            try? fileSystem.removeItem(at: modelPart)
            try? fileSystem.removeItem(at: tokensPart)
            throw SenseVoiceModelStoreError.invalidChecksum(file: .tokens)
        }

        setState(.loading)
        try Task.checkCancellation()
        try fileSystem.replaceItem(at: model, with: modelPart)
        try fileSystem.replaceItem(at: tokens, with: tokensPart)
        return paths
    }

    private func setState(_ value: ModelLoadingState) {
        state.withLock { $0.loading = value }
        loadingRelay.send(value)
    }
}
