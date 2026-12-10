import Foundation

public enum GeminiModelID: String, CaseIterable, Identifiable, Sendable {
    case transcribe = "gemini-3.5-transcribe"
    case flashLite = "gemini-3.5-flash-lite"
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .transcribe: return "3.5 Transcribe — fast (~2 s, recommended)"
        case .flashLite:  return "3.5 Flash-Lite — better with terms, slower"
        }
    }
    public var shortLabel: String {
        switch self {
        case .transcribe: return "3.5 Transcribe"
        case .flashLite:  return "3.5 Flash-Lite"
        }
    }
    /// The dedicated transcription model rejects thinking settings; Flash-Lite needs
    /// minimal thinking or a reply takes 5–10 s.
    public var supportsThinkingConfig: Bool { self != .transcribe }
}

/// Why a dictation produced no text, worded for a user notification.
public enum TranscriptionFailure: Error, Equatable {
    case whisperModelNotReady
    /// The on-device model threw (CoreML error, memory pressure…), not silence.
    case localEngineFailed
    /// A held take ended with zero captured audio samples.
    case noAudioCaptured
    /// The whole take was exact zeros; no engine was asked.
    case noMicSignal
    /// Nothing was recorded: see `InputRoute.lidClosedNoMic`.
    case lidClosedNoMic
    case missingAPIKey
    case invalidAPIKey
    case quotaExceeded(daily: Bool, retryAfterSeconds: Int?)
    case unreachable
    /// The request got no answer in time (`URLError.timedOut`).
    case timedOut
    /// The take is over Gemini's 20 MB upload limit: caught before uploading, or HTTP 413.
    case audioTooLong
    /// Gemini answered HTTP 200 but withheld the transcript (safety, recitation, prohibited content).
    case blocked
    case serviceError(status: Int)

    /// Both lines are shown in the HUD pill, so keep them short.
    public var title: String {
        switch self {
        case .whisperModelNotReady:  return "Local model not ready"
        case .localEngineFailed:     return "Local model failed"
        case .noAudioCaptured:       return "No audio captured"
        case .noMicSignal:           return "Microphone gave no signal"
        case .lidClosedNoMic:        return "Lid closed · built-in mic is off"
        case .missingAPIKey:         return "No Gemini API key"
        case .invalidAPIKey:         return "Gemini rejected the API key"
        case .quotaExceeded(let daily, _):
            return daily ? "Gemini daily limit reached" : "Gemini rate limit reached"
        case .unreachable:           return "Gemini unreachable"
        case .timedOut:              return "Gemini took too long"
        case .audioTooLong:          return "Take too long for Gemini"
        case .blocked:               return "Gemini blocked this take"
        case .serviceError(let status): return "Gemini error (HTTP \(status))"
        }
    }

    /// Says what to do next; when the audio is kept for a retry, says that too.
    public var body: String {
        switch self {
        case .whisperModelNotReady: return "Still loading, or download it in Settings → Recognition"
        case .localEngineFailed:    return "Audio is kept. Retry from the menu"
        case .noAudioCaptured:      return "Check the microphone in Settings → Recognition"
        case .noMicSignal:          return "Check the microphone in Settings → Recognition"
        case .lidClosedNoMic:       return "Connect a wired mic"
        case .missingAPIKey:        return "Audio is kept. Add the key in Settings → Recognition"
        case .invalidAPIKey:        return "Audio is kept. Check the key in Settings → Recognition"
        // A key without billing runs on the free tier: a couple dozen requests a day.
        case .quotaExceeded(let daily, let retry):
            if daily { return "Audio is kept. Set up billing for the key, or switch to On this Mac" }
            if let retry { return "Audio is kept. Retry in \(retry) s, or set up billing in AI Studio" }
            return "Audio is kept. Set up billing for the key in Google AI Studio"
        case .unreachable:          return "Audio is kept. Check your connection and retry from the menu"
        case .timedOut:             return "Audio is kept. Retry from the menu, or dictate in shorter takes"
        case .audioTooLong:         return "Dictate in shorter takes"
        case .blocked:              return "Flagged by its content filter"
        case .serviceError:         return "Audio is kept. Retry from the menu in a moment"
        }
    }

    /// A request that threw before any HTTP response: only a timeout is told apart,
    /// everything else (no route, DNS, TLS, dropped connection) counts as unreachable.
    public static func transport(_ error: Error) -> TranscriptionFailure {
        if let urlError = error as? URLError, urlError.code == .timedOut { return .timedOut }
        return .unreachable
    }

    /// How long the HUD keeps the message up.
    public var displaySeconds: Double {
        if case .quotaExceeded = self { return 6 }
        return 4
    }
}

/// Request limits for Gemini cloud transcription.
public enum CloudLimits {
    /// 20 s for a take of up to 20 s, then 0.5 s more per extra second of audio, capped at 90 s.
    public static func requestTimeout(durationMs: Int) -> TimeInterval {
        let seconds = Double(max(0, durationMs)) / 1000
        return min(90, 20 + max(0, seconds - 20) * 0.5)
    }

    /// Gemini inline JSON request cap (20 MB decimal, safely below 20 MiB).
    public static let maxGeminiUploadBytes = 20_000_000
}

/// Scrubs API keys (`sk-…`, `AIza…`) out of text bound for the log file.
public enum LogRedaction {
    private static let keyPattern = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])(?:sk-|AIza)(?:[A-Za-z0-9_*\-]|…|\\u2026|\.\.\.)+"#)

    public static func apiKeys(_ text: String) -> String {
        keyPattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                            withTemplate: "<redacted>")
    }
}

/// Pure request/response helpers for the Gemini API — no networking, so `swift test` covers them.
public enum GeminiAPI {
    public static let baseURL = URL(string: "https://generativelanguage.googleapis.com/v1beta/")!
    public static let sampleRate = 16_000

    /// 16 kHz mono 16-bit PCM WAV.
    public static func wav(_ samples: [Float]) -> Data {
        let dataSize = samples.count * 2
        var d = Data(capacity: 44 + dataSize)
        func u32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataSize)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1)
        u32(sampleRate); u32(sampleRate * 2); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(dataSize)
        for s in samples {
            let v = Int16(max(-1, min(1, s)) * Float(Int16.max))
            withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) }
        }
        return d
    }

    /// `language` is a two-letter code, nil for auto-detect. `terms` are canonical
    /// spellings from the terminology dictionary.
    public static func prompt(language: String?, terms: [String], removeFillers: Bool = false) -> String {
        var lines = [
            removeFillers
                ? "Transcribe this speech with natural punctuation. Drop filler words and hesitations "
                    + "(э, эм, ну, типа, короче, как бы, вот, um, uh, like, you know) where they carry no meaning, "
                    + "but keep them where they do (\"объект типа Promise\", \"I like it\"). Otherwise keep the wording as spoken."
                : "Transcribe this speech verbatim, with natural punctuation.",
            "Output only the transcript — no comments, no quotes.",
            "If the audio has no clear speech (silence, background noise, clicks), output nothing. Never guess or invent words.",
            "Keep technical terms, product names and English words in their original Latin spelling.",
        ]
        if let language, let name = Locale(identifier: "en").localizedString(forLanguageCode: language) {
            lines.append("The speech is mostly in \(name).")
        }
        if !terms.isEmpty {
            lines.append("Spelling reference — use only for words actually spoken, never output on its own: "
                + terms.joined(separator: ", ") + ".")
        }
        return lines.joined(separator: "\n")
    }

    public static func requestBody(model: GeminiModelID, prompt: String, wav: Data) throws -> Data {
        var generationConfig: [String: Any] = ["temperature": 0]
        if model.supportsThinkingConfig {
            generationConfig["thinkingConfig"] = ["thinkingLevel": "minimal"]
        }
        let body: [String: Any] = [
            "contents": [[
                "parts": [
                    ["text": prompt],
                    ["inline_data": ["mime_type": "audio/wav", "data": wav.base64EncodedString()]],
                ],
            ]],
            "generationConfig": generationConfig,
        ]
        return try JSONSerialization.data(withJSONObject: body)
    }

    /// Regular models answer with `text` parts; gemini-*-transcribe with
    /// `audioTranscription`. Thought parts are skipped.
    public static func extractText(_ data: Data) -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = json["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            return ""
        }
        return parts.compactMap { part -> String? in
            if part["thought"] as? Bool == true { return nil }
            if let text = part["text"] as? String { return text }
            return (part["audioTranscription"] as? [String: Any])?["text"] as? String
        }.joined()
    }

    /// Momentary overload ("model is experiencing high demand"). A 429 is not
    /// retried: when the daily quota is gone a retry only burns time.
    public static func isRetryable(status: Int) -> Bool { status >= 500 }

    public static func failure(status: Int, body: Data) -> TranscriptionFailure {
        let error = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["error"] as? [String: Any]
        let details = error?["details"] as? [[String: Any]] ?? []
        switch status {
        case 401, 403:
            return .invalidAPIKey
        case 400:
            let reasons = details.compactMap { $0["reason"] as? String }
            let message = error?["message"] as? String ?? ""
            if reasons.contains("API_KEY_INVALID") || message.contains("API key not valid") {
                return .invalidAPIKey
            }
            if message.contains("payload size exceeds") {
                return .audioTooLong
            }
            return .serviceError(status: status)
        case 413:
            return .audioTooLong
        case 429:
            let quotaIDs = details
                .flatMap { $0["violations"] as? [[String: Any]] ?? [] }
                .compactMap { $0["quotaId"] as? String }
            let daily = quotaIDs.contains { $0.contains("PerDay") }
            let retry = details
                .compactMap { $0["retryDelay"] as? String }
                .first
                .flatMap { Double($0.trimmingCharacters(in: CharacterSet(charactersIn: "s"))) }
                .map { Int($0.rounded(.up)) }
            return .quotaExceeded(daily: daily, retryAfterSeconds: retry)
        default:
            return .serviceError(status: status)
        }
    }

    /// Candidate `finishReason`s that mean the answer was withheld rather than finished.
    static let blockingFinishReasons: Set<String> = [
        "SAFETY", "RECITATION", "BLOCKLIST", "PROHIBITED_CONTENT", "SPII", "IMAGE_SAFETY",
    ]

    /// Why an HTTP 200 carries no transcript, if it was blocked; nil for a normal stop (e.g. silence).
    public static func blockReason(_ data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let reason = (json["promptFeedback"] as? [String: Any])?["blockReason"] as? String,
           reason != "BLOCK_REASON_UNSPECIFIED" {
            return reason
        }
        let finish = (json["candidates"] as? [[String: Any]])?.first?["finishReason"] as? String
        return finish.flatMap { blockingFinishReasons.contains($0) ? $0 : nil }
    }

    /// The transcript of an HTTP 200. Empty means silence; throws `.blocked` when Gemini withheld it.
    public static func transcript(_ data: Data) throws -> String {
        let text = extractText(data)
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let reason = blockReason(data) {
            pttLog("gemini response blocked: \(reason)")
            throw TranscriptionFailure.blocked
        }
        return text
    }
}

public enum GeminiKeyCheck: Equatable {
    case valid, invalid, unreachable
}

public struct GeminiClient: Sendable {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    /// Throws `TranscriptionFailure`. `durationMs` is the length of the audio in `wav`.
    public func transcribe(wav: Data, model: GeminiModelID, prompt: String, apiKey: String,
                           durationMs: Int = 0) async throws -> String {
        var request = URLRequest(url: GeminiAPI.baseURL.appendingPathComponent("models/\(model.rawValue):generateContent"))
        request.httpMethod = "POST"
        request.timeoutInterval = CloudLimits.requestTimeout(durationMs: durationMs)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        let body = try GeminiAPI.requestBody(model: model, prompt: prompt, wav: wav)
        guard body.count <= CloudLimits.maxGeminiUploadBytes else {
            pttLog("gemini request too large: \(body.count) bytes, not sent")
            throw TranscriptionFailure.audioTooLong
        }
        request.httpBody = body

        for attempt in 0..<2 {
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch {
                pttLog("gemini request failed: \(LogRedaction.apiKeys("\(error)"))")
                throw TranscriptionFailure.transport(error)
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200 { return try GeminiAPI.transcript(data) }
            pttLog("gemini HTTP \(status): \(LogRedaction.apiKeys(String(decoding: data.prefix(300), as: UTF8.self)))")
            guard attempt == 0, GeminiAPI.isRetryable(status: status) else {
                throw GeminiAPI.failure(status: status, body: data)
            }
        }
        throw TranscriptionFailure.unreachable
    }

    /// Cheapest authenticated call: list one model.
    public func check(apiKey: String) async -> GeminiKeyCheck {
        var components = URLComponents(url: GeminiAPI.baseURL.appendingPathComponent("models"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "pageSize", value: "1")]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 10
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        do {
            let (_, response) = try await session.data(for: request)
            switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
            case 200:           return .valid
            case 400, 401, 403: return .invalid
            default:            return .unreachable
            }
        } catch {
            return .unreachable
        }
    }
}
