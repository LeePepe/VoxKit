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
    case invalidManifest
    case downloadFailed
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
    func subdirectories(at url: URL) -> [URL]
    func atomicallyInstallImmutable(model: URL, tokens: URL, in directory: URL, modelFileName: String, tokensFileName: String,
                                    modelSHA256: String, tokensSHA256: String) throws -> URL
    func sha256(of url: URL) throws -> String
}

public struct SystemSenseVoiceFileSystem: SenseVoiceFileSystem, Sendable {
    private static let activationLock = Mutex<Void>(())
    public init() {}

    private func sanitize(_ error: Error) -> Error {
        switch error {
        case is CancellationError, is SenseVoiceModelStoreError:
            return error
        default:
            return SenseVoiceModelStoreError.unavailable
        }
    }

    public func fileExists(at url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    public func createDirectory(at url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw sanitize(error)
        }
    }

    public func removeItem(at url: URL) throws {
        guard fileExists(at: url) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            throw sanitize(error)
        }
    }

    public func subdirectories(at url: URL) -> [URL] {
        var result: [URL] = []
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey]) else { return result }
        for case let candidate as URL in enumerator {
            if (try? candidate.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { result.append(candidate) }
        }
        return result
    }

    private static func isValidInstallFileName(_ name: String, in directory: URL) -> Bool {
        guard !name.isEmpty,
              name != ".",
              name != "..",
              !name.unicodeScalars.contains(where: { $0 == "/" || $0 == "\\" || $0.value < 0x20 || $0.value == 0x7f }) else {
            return false
        }
        let probe = directory.appendingPathComponent(".probe", isDirectory: true)
        let candidate = probe.appendingPathComponent(name)
        return candidate.lastPathComponent == name &&
            candidate.standardizedFileURL.deletingLastPathComponent() == probe.standardizedFileURL
    }

    private static func isContainedRegularFile(_ child: URL, in directory: URL) -> Bool {
        guard let values = try? child.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey]),
              values.isSymbolicLink != true,
              values.isRegularFile == true else {
            return false
        }
        let root = directory.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = child.standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return candidate.path.hasPrefix(rootPath)
    }

    public func atomicallyInstallImmutable(model: URL, tokens: URL, in directory: URL, modelFileName: String, tokensFileName: String,
                                           modelSHA256: String, tokensSHA256: String) throws -> URL {
        guard modelFileName != tokensFileName,
              Self.isValidInstallFileName(modelFileName, in: directory),
              Self.isValidInstallFileName(tokensFileName, in: directory) else {
            throw SenseVoiceModelStoreError.invalidManifest
        }
        do {
            return try Self.activationLock.withLock { _ in
                try createDirectory(at: directory)
                for generation in subdirectories(at: directory) where !generation.lastPathComponent.hasPrefix(".") {
                    let installedModel = generation.appendingPathComponent(modelFileName)
                    let installedTokens = generation.appendingPathComponent(tokensFileName)
                    if Self.isContainedRegularFile(installedModel, in: generation),
                       Self.isContainedRegularFile(installedTokens, in: generation),
                       fileExists(at: installedModel), fileExists(at: installedTokens),
                       (try? sha256(of: installedModel)) == modelSHA256,
                       (try? sha256(of: installedTokens)) == tokensSHA256 { return generation }
                }
                let generation = directory.appendingPathComponent("generation-\(UUID().uuidString)", isDirectory: true)
                let staging = directory.appendingPathComponent(".generation-staging-\(UUID().uuidString)", isDirectory: true)
                guard staging.appendingPathComponent(modelFileName).standardizedFileURL.deletingLastPathComponent() == staging.standardizedFileURL,
                      staging.appendingPathComponent(tokensFileName).standardizedFileURL.deletingLastPathComponent() == staging.standardizedFileURL else {
                    throw SenseVoiceModelStoreError.invalidManifest
                }
                do {
                    try createDirectory(at: staging)
                    let stagedModel = staging.appendingPathComponent(modelFileName)
                    let stagedTokens = staging.appendingPathComponent(tokensFileName)
                    try FileManager.default.copyItem(at: model, to: stagedModel)
                    try FileManager.default.copyItem(at: tokens, to: stagedTokens)
                    guard Self.isContainedRegularFile(stagedModel, in: staging) else {
                        throw SenseVoiceModelStoreError.missingInstalledFile(file: .model)
                    }
                    guard Self.isContainedRegularFile(stagedTokens, in: staging) else {
                        throw SenseVoiceModelStoreError.missingInstalledFile(file: .tokens)
                    }
                    guard try sha256(of: stagedModel) == modelSHA256 else {
                        throw SenseVoiceModelStoreError.invalidChecksum(file: .model)
                    }
                    guard try sha256(of: stagedTokens) == tokensSHA256 else {
                        throw SenseVoiceModelStoreError.invalidChecksum(file: .tokens)
                    }
                    try FileManager.default.moveItem(at: staging, to: generation)
                    return generation
                } catch {
                    try? removeItem(at: staging)
                    try? removeItem(at: generation)
                    throw error
                }
            }
        } catch {
            throw sanitize(error)
        }
    }

    public func sha256(of url: URL) throws -> String {
        do {
            let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
            guard descriptor >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            defer { close(descriptor) }
            var fileStat = stat()
            guard fstat(descriptor, &fileStat) == 0, (fileStat.st_mode & S_IFMT) == S_IFREG else {
                throw SenseVoiceModelStoreError.unavailable
            }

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
        } catch {
            throw sanitize(error)
        }
    }
}

package protocol SenseVoiceModelDownloadTransport: Sendable {
    func download(from source: URL, using session: URLSession) async throws -> (URL, URLResponse)
}

extension SenseVoiceModelDownloadTransport {
    package func download(from source: URL, using session: URLSession) async throws -> (URL, URLResponse) {
        try await session.download(from: source)
    }
}

package struct URLSessionSenseVoiceModelDownloadTransport: SenseVoiceModelDownloadTransport, Sendable {
    package init() {}
}

public struct URLSessionSenseVoiceModelDownloader: SenseVoiceModelDownloading, Sendable {
    private let session: URLSession
    private let transport: any SenseVoiceModelDownloadTransport

    public init(session: URLSession = .shared) {
        self.session = session
        self.transport = URLSessionSenseVoiceModelDownloadTransport()
    }

    package init(session: URLSession, transport: any SenseVoiceModelDownloadTransport) {
        self.session = session
        self.transport = transport
    }

    public func download(
        from source: URL,
        to destination: URL,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        let temporary: URL
        let response: URLResponse
        do {
            (temporary, response) = try await transport.download(from: source, using: session)
        } catch let error as CancellationError {
            throw error
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as NSError {
            _ = error.domain
            throw SenseVoiceModelStoreError.downloadFailed
        } catch {
            throw SenseVoiceModelStoreError.downloadFailed
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: temporary)
            throw SenseVoiceModelStoreError.downloadFailed
        }
        let total = response.expectedContentLength
        progress(total > 0 ? total : 1, total)
        do {
            try FileManager.default.moveItem(at: temporary, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw SenseVoiceModelStoreError.downloadFailed
        }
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
        guard let names = try? validatedFileNames() else { return nil }
        return paths(for: names)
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
            throw sanitizedSenseVoiceError(error)
        }
    }

    public func cancel() {
        let task = state.withLock { $0.task }
        task?.cancel()
    }

    private func validatedFileNames() throws -> (model: String, tokens: String) {
        func valid(_ name: String) -> Bool {
            !name.isEmpty && name != "." && name != ".." &&
            !name.unicodeScalars.contains(where: { $0 == "/" || $0 == "\\" || $0.value < 0x20 || $0.value == 0x7f })
        }
        guard valid(manifest.modelFileName), valid(manifest.tokensFileName),
              manifest.modelFileName != manifest.tokensFileName else { throw SenseVoiceModelStoreError.invalidManifest }
        return (manifest.modelFileName, manifest.tokensFileName)
    }

    private func isDirectoryWithoutSymlinkAncestors(_ directory: URL, under root: URL) -> URL? {
        let resolvedRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let standardizedRoot = root.standardizedFileURL
        let standardizedDir = directory.standardizedFileURL
        let rootPrefix = standardizedRoot.path.hasSuffix("/") ? standardizedRoot.path : standardizedRoot.path + "/"
        guard standardizedDir.path == standardizedRoot.path || standardizedDir.path.hasPrefix(rootPrefix) else {
            return nil
        }
        let relative = standardizedDir.path == standardizedRoot.path
            ? ""
            : String(standardizedDir.path.dropFirst(rootPrefix.count))
        var cursor = standardizedRoot
        for component in relative.split(separator: "/") {
            cursor = cursor.appendingPathComponent(String(component), isDirectory: true)
            guard let values = try? cursor.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]),
                  values.isSymbolicLink != true,
                  values.isDirectory == true else {
                return nil
            }
        }
        return contained(directory, in: resolvedRoot)
    }

    private func ensureDirectoryWithoutSymlinkAncestors(_ directory: URL, under root: URL) throws {
        let standardizedRoot = root.standardizedFileURL
        let standardizedDir = directory.standardizedFileURL
        let rootPrefix = standardizedRoot.path.hasSuffix("/") ? standardizedRoot.path : standardizedRoot.path + "/"
        guard standardizedDir.path == standardizedRoot.path || standardizedDir.path.hasPrefix(rootPrefix) else {
            throw SenseVoiceModelStoreError.unavailable
        }
        let relative = standardizedDir.path == standardizedRoot.path
            ? ""
            : String(standardizedDir.path.dropFirst(rootPrefix.count))
        var cursor = standardizedRoot
        for component in relative.split(separator: "/") {
            cursor = cursor.appendingPathComponent(String(component), isDirectory: true)
            var fileStat = stat()
            if lstat(cursor.path, &fileStat) == 0 {
                let kind = fileStat.st_mode & S_IFMT
                guard kind == S_IFDIR else {
                    throw SenseVoiceModelStoreError.unavailable
                }
            } else {
                try fileSystem.createDirectory(at: cursor)
            }
        }
        guard isDirectoryWithoutSymlinkAncestors(directory, under: root) != nil else {
            throw SenseVoiceModelStoreError.unavailable
        }
    }

    private func isRegularContained(_ child: URL, in directory: URL) -> URL? {
        guard isDirectoryWithoutSymlinkAncestors(directory, under: cacheDirectory) != nil,
              let values = try? child.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey]),
              values.isSymbolicLink != true,
              values.isRegularFile == true,
              let resolved = contained(child, in: directory),
              contained(resolved, in: cacheDirectory) != nil else {
            return nil
        }
        return resolved
    }

    private func contained(_ child: URL, in directory: URL) -> URL? {
        let root = directory.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = child.standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return candidate.path.hasPrefix(rootPath) ? candidate : nil
    }

    private var installationDirectory: URL {
        let identity = "\(manifest.modelFileName)\0\(manifest.tokensFileName)\0\(manifest.modelSHA256)\0\(manifest.tokensSHA256)"
        let key = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        return cacheDirectory.appendingPathComponent("installations", isDirectory: true).appendingPathComponent(key, isDirectory: true)
    }

    private func paths(for names: (model: String, tokens: String)) -> SenseVoiceModelPaths? {
        let root = installationDirectory
        if fileSystem is SystemSenseVoiceFileSystem,
           isDirectoryWithoutSymlinkAncestors(root, under: cacheDirectory) == nil {
            return nil
        }
        for generation in fileSystem.subdirectories(at: root).sorted(by: { $0.path < $1.path }) where !generation.lastPathComponent.hasPrefix(".") {
            let rawModel = generation.appendingPathComponent(names.model)
            let rawTokens = generation.appendingPathComponent(names.tokens)
            let model: URL?
            let tokens: URL?
            if fileSystem is SystemSenseVoiceFileSystem {
                model = isRegularContained(rawModel, in: generation)
                tokens = isRegularContained(rawTokens, in: generation)
            } else {
                model = contained(rawModel, in: generation)
                tokens = contained(rawTokens, in: generation)
            }
            guard let model, let tokens,
                  fileSystem.fileExists(at: model), fileSystem.fileExists(at: tokens),
                  (try? fileSystem.sha256(of: model)) == manifest.modelSHA256,
                  (try? fileSystem.sha256(of: tokens)) == manifest.tokensSHA256 else { continue }
            return SenseVoiceModelPaths(modelURL: model, tokensURL: tokens)
        }
        return nil
    }

    private var paths: SenseVoiceModelPaths {
        let names = (try? validatedFileNames()) ?? (manifest.modelFileName, manifest.tokensFileName)
        return paths(for: names) ?? SenseVoiceModelPaths(modelURL: cacheDirectory, tokensURL: cacheDirectory)
    }

    private func install() async throws -> SenseVoiceModelPaths {
        try Task.checkCancellation()
        let names = try validatedFileNames()
        try fileSystem.createDirectory(at: cacheDirectory)
        let staging = cacheDirectory.appendingPathComponent(".sensevoice-staging-\(UUID().uuidString)", isDirectory: true)
        let model = staging.appendingPathComponent(names.model)
        let tokens = staging.appendingPathComponent(names.tokens)
        guard model.standardizedFileURL.deletingLastPathComponent() == staging.standardizedFileURL,
              tokens.standardizedFileURL.deletingLastPathComponent() == staging.standardizedFileURL else {
            throw SenseVoiceModelStoreError.invalidManifest
        }
        try fileSystem.createDirectory(at: staging)

        publishState(.downloading(progress: 0))
        defer { try? fileSystem.removeItem(at: staging) }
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
        if fileSystem is SystemSenseVoiceFileSystem, isRegularContained(model, in: staging) == nil {
            try? fileSystem.removeItem(at: model)
            throw SenseVoiceModelStoreError.unavailable
        }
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
        if fileSystem is SystemSenseVoiceFileSystem, isRegularContained(tokens, in: staging) == nil {
            try? fileSystem.removeItem(at: model)
            try? fileSystem.removeItem(at: tokens)
            throw SenseVoiceModelStoreError.unavailable
        }
        guard try fileSystem.sha256(of: tokens) == manifest.tokensSHA256 else {
            try? fileSystem.removeItem(at: model)
            try? fileSystem.removeItem(at: tokens)
            throw SenseVoiceModelStoreError.invalidChecksum(file: .tokens)
        }
        guard try fileSystem.sha256(of: model) == manifest.modelSHA256 else {
            try? fileSystem.removeItem(at: model)
            try? fileSystem.removeItem(at: tokens)
            throw SenseVoiceModelStoreError.invalidChecksum(file: .model)
        }

        publishState(.loading)
        try Task.checkCancellation()
        let installation = installationDirectory
        if fileSystem is SystemSenseVoiceFileSystem {
            try ensureDirectoryWithoutSymlinkAncestors(installation, under: cacheDirectory)
        } else {
            try fileSystem.createDirectory(at: installation)
        }
        let generation = try fileSystem.atomicallyInstallImmutable(model: model, tokens: tokens, in: installation,
                                                                     modelFileName: names.model,
                                                                     tokensFileName: names.tokens,
                                                                     modelSHA256: manifest.modelSHA256,
                                                                     tokensSHA256: manifest.tokensSHA256)
        let rawInstalledModel = generation.appendingPathComponent(names.model)
        let rawInstalledTokens = generation.appendingPathComponent(names.tokens)
        let installedModel: URL?
        let installedTokens: URL?
        if fileSystem is SystemSenseVoiceFileSystem {
            installedModel = isRegularContained(rawInstalledModel, in: generation)
            installedTokens = isRegularContained(rawInstalledTokens, in: generation)
        } else {
            installedModel = contained(rawInstalledModel, in: generation)
            installedTokens = contained(rawInstalledTokens, in: generation)
        }
        guard let installedModel, let installedTokens,
              fileSystem.fileExists(at: installedModel), fileSystem.fileExists(at: installedTokens) else {
            throw SenseVoiceModelStoreError.missingInstalledFile(file: .model)
        }
        guard try fileSystem.sha256(of: installedModel) == manifest.modelSHA256 else {
            throw SenseVoiceModelStoreError.invalidChecksum(file: .model)
        }
        guard try fileSystem.sha256(of: installedTokens) == manifest.tokensSHA256 else {
            throw SenseVoiceModelStoreError.invalidChecksum(file: .tokens)
        }
        return SenseVoiceModelPaths(modelURL: installedModel, tokensURL: installedTokens)
    }

    private func publishState(_ value: ModelLoadingState) {
        state.withLock { $0.loading = value }
        loadingRelay.send(value)
    }
}
