import SwiftUI

@MainActor
@Observable
final class ModelsViewModel {
    var downloading = false
    var progress: Double = 0
    /// Disk used by models the app downloaded itself (not other apps' copies).
    var managedBytes: Int64 = 0
    /// Called on main after a successful download, so the engine can load the model.
    @ObservationIgnored var onDownloaded: ((WhisperModelID) -> Void)?
    /// Called on main after the downloaded models were deleted.
    @ObservationIgnored var onDeleted: (() -> Void)?

    /// Bumped when the disk changes behind `isLocated(_:)`; reading it there makes views re-evaluate.
    private(set) var locatedRevision = 0

    func isLocated(_ id: WhisperModelID) -> Bool {
        _ = locatedRevision
        return ModelManager.shared.locateModel(id) != nil
    }

    func status(for id: WhisperModelID) -> String {
        isLocated(id) ? "Downloaded" : "Not downloaded"
    }

    init() {
        ModelManager.shared.downloads.onChange = { [weak self] in self?.syncDownloads() }
        syncDownloads()
    }

    private func syncDownloads() {
        let downloads = ModelManager.shared.downloads
        let latest = downloads.running.last
        downloading = latest != nil
        progress = latest.flatMap(downloads.progress(of:)) ?? 0
    }

    func download(_ id: WhisperModelID) async {
        // One model at a time; asking again for the one downloading joins it.
        if let running = ModelManager.shared.downloads.running.first, running != id { return }
        do {
            _ = try await ModelManager.shared.download(id) { _ in }
            locatedRevision += 1
            onDownloaded?(id)
        } catch {
            pttLog("Model download failed: \(error)")
        }
        refreshManagedSize()
    }

    func refreshManagedSize() {
        Task {
            managedBytes = await Task.detached(priority: .utility) { ModelManager.shared.managedBytes() }.value
        }
    }

    func deleteManagedModels() {
        do {
            try ModelManager.shared.deleteManagedModels()
            pttLog("Deleted downloaded Whisper models")
        } catch {
            pttLog("Deleting models failed: \(error)")
        }
        locatedRevision += 1 // isLocated(_:) answers differently now
        onDeleted?()
        refreshManagedSize()
    }
}
