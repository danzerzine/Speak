import Foundation

public enum WhisperSupport {
    /// Compiled Core ML bundles `WhisperKit.loadModels` opens: it throws when any is missing.
    public static let requiredBundles = ["MelSpectrogram", "AudioEncoder", "TextDecoder"]

    /// What Core ML needs inside each compiled ML Program bundle; all three are in every
    /// bundle of the Hugging Face folder. A bundle without them is a cut-off download.
    public static let requiredBundleFiles = ["coremldata.bin", "model.mil", "weights/weight.bin"]

    /// Paths relative to the model folder.
    public static var requiredFiles: [String] {
        requiredBundles.flatMap { bundle in requiredBundleFiles.map { "\(bundle).mlmodelc/\($0)" } }
    }

    /// True when `folder` holds a complete Whisper model WhisperKit can load.
    public static func modelExists(in folder: URL, fileManager: FileManager = .default) -> Bool {
        requiredFiles.allSatisfy { fileManager.fileExists(atPath: folder.appendingPathComponent($0).path) }
    }
}

public enum ModelInstallError: LocalizedError, Equatable {
    /// The download finished but the folder misses files a model needs.
    case incomplete

    public var errorDescription: String? { "The downloaded model is incomplete" }
}

/// Where models are looked up and how a finished download takes its place.
public enum ModelFolders {
    /// The first of `candidates` (in the caller's order of preference) that holds a
    /// complete model. A partial folder is skipped, so the model reads as not downloaded
    /// and can be downloaded again.
    public static func firstComplete(_ candidates: [URL], isComplete: (URL) -> Bool) -> URL? {
        candidates.first(where: isComplete)
    }

    /// Puts the finished download `downloaded` at `destination` and returns where the
    /// model is now. A complete download replaces whatever is there. An incomplete one is
    /// never moved in: a complete `destination` is kept, otherwise `.incomplete` is thrown
    /// and both folders stay as they were (the download cache resumes from its files).
    public static func install(_ downloaded: URL, at destination: URL,
                               isComplete: (URL) -> Bool,
                               fileManager fm: FileManager = .default) throws -> URL {
        if downloaded.standardizedFileURL.path == destination.standardizedFileURL.path {
            guard isComplete(destination) else { throw ModelInstallError.incomplete }
            return destination
        }
        guard isComplete(downloaded) else {
            if isComplete(destination) { return destination }
            throw ModelInstallError.incomplete
        }
        guard fm.fileExists(atPath: destination.path) else {
            try fm.moveItem(at: downloaded, to: destination)
            return destination
        }
        // Set the old folder aside first, so a failed move leaves it in place.
        let aside = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).replaced-\(UUID().uuidString)")
        try fm.moveItem(at: destination, to: aside)
        do {
            try fm.moveItem(at: downloaded, to: destination)
        } catch {
            try? fm.moveItem(at: aside, to: destination)
            throw error
        }
        try? fm.removeItem(at: aside)
        return destination
    }
}
