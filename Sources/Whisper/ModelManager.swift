import Foundation
import WhisperKit
import FluidAudio

/// A load was asked for a model that isn't on disk. Loading never downloads: the
/// download runs from Settings or onboarding (`ModelsViewModel.download`), with progress.
public struct ModelNotDownloadedError: LocalizedError {
    public let model: String
    public var errorDescription: String? { "\(model) is not downloaded" }
}

public final class ModelManager: Sendable {
    public static let shared = ModelManager()
    private init() {}

    public func managedDirectory() -> URL {
        AppPaths.support.appendingPathComponent("models")
    }

    public func downloadCacheDirectory() -> URL {
        AppPaths.support.appendingPathComponent("hf-cache")
    }

    public func macWhisperDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("MacWhisper/models/whisperkit/models/argmaxinc/whisperkit-coreml")
    }

    /// Default download base used by `swift-transformers` / WhisperKit when no
    /// `downloadBase` is supplied. Other WhisperKit-powered apps (and older
    /// builds of this app) drop CoreML models here, so we probe it to avoid
    /// re-downloading gigabytes the user already has.
    public func externalWhisperKitDirectory() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("huggingface/models/argmaxinc/whisperkit-coreml")
    }

    /// A complete copy of `id`: the app's own folder, else MacWhisper's, else ~/Documents/huggingface.
    /// A partial folder anywhere is skipped so it reads as "Not downloaded" and can be downloaded again.
    public func locateModel(_ id: WhisperModelID) -> URL? {
        if id.isParakeet { return locateParakeet() }
        let candidates = [managedDirectory(), macWhisperDirectory(), externalWhisperKitDirectory()]
            .map { $0.appendingPathComponent(id.rawValue) }
        return ModelFolders.firstComplete(candidates) { WhisperSupport.modelExists(in: $0) }
    }

    /// Parakeet: the app's own folder, then FluidAudio's default cache (other
    /// FluidAudio apps). A folder only counts once every model file is in it.
    private func locateParakeet() -> URL? {
        let managed = managedDirectory().appendingPathComponent(WhisperModelID.parakeetUltra.rawValue)
        for dir in [managed, AsrModels.defaultCacheDirectory(for: .ultra)]
        where AsrModels.modelsExist(at: dir, version: .ultra) {
            return dir
        }
        return nil
    }

    /// True when the app itself has downloaded at least one model (older versions
    /// fetched one automatically on first launch).
    public func hasManagedModels() -> Bool {
        let items = try? FileManager.default.contentsOfDirectory(atPath: managedDirectory().path)
        return items?.contains { !$0.hasPrefix(".") } == true
    }

    /// Bytes on disk in the folders the app downloads into. Models found in
    /// MacWhisper's or ~/Documents' folders belong to other apps and are not counted.
    public func managedBytes() -> Int64 {
        [managedDirectory(), downloadCacheDirectory()].reduce(0) { $0 + Self.size(of: $1) }
    }

    /// Deletes everything the app downloaded; other apps' models are left alone.
    public func deleteManagedModels() throws {
        let fm = FileManager.default
        for dir in [managedDirectory(), downloadCacheDirectory()] where fm.fileExists(atPath: dir.path) {
            try fm.removeItem(at: dir)
        }
    }

    private static func size(of dir: URL) -> Int64 {
        guard let walker = FileManager.default.enumerator(
            at: dir, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true { total += Int64(values?.totalFileAllocatedSize ?? 0) }
        }
        return total
    }

    /// Downloads in flight, one per model. `ModelsViewModel` watches it (`onChange`).
    @MainActor public let downloads = SingleFlight<WhisperModelID, URL>()

    /// Downloads `id` into the app's folder. A second call for a model already downloading
    /// joins that download instead of writing the same files concurrently.
    @MainActor
    public func download(_ id: WhisperModelID,
                         progress: @escaping @MainActor (Double) -> Void) async throws -> URL {
        try await downloads.run(id, progress: progress) { [self] report in
            try await fetch(id, progress: report)
        }
    }

    private func fetch(_ id: WhisperModelID,
                       progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        try FileManager.default.createDirectory(at: managedDirectory(), withIntermediateDirectories: true)
        if id.isParakeet {
            let dir = managedDirectory().appendingPathComponent(id.rawValue)
            let url = try await AsrModels.download(
                to: dir,
                version: .ultra,
                progressHandler: { p in progress(p.fractionCompleted) }
            )
            guard AsrModels.modelsExist(at: url, version: .ultra) else {
                throw ModelInstallError.incomplete
            }
            return url
        }
        try FileManager.default.createDirectory(at: downloadCacheDirectory(), withIntermediateDirectories: true)
        let downloaded = try await WhisperKit.download(
            variant: id.rawValue,
            downloadBase: downloadCacheDirectory(),
            from: "argmaxinc/whisperkit-coreml",
            progressCallback: { p in progress(p.fractionCompleted) }
        )
        return try ModelFolders.install(downloaded, at: managedDirectory().appendingPathComponent(id.rawValue),
                                        isComplete: { WhisperSupport.modelExists(in: $0) })
    }
}
