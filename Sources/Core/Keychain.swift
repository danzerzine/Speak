import Foundation
import Security

/// The outcome of reading one Keychain item. A denied or cancelled password prompt
/// is `failed`, not `notFound`.
public enum KeychainRead: Equatable, Sendable {
    case found(String)
    case notFound
    case failed(OSStatus)
}

/// The Keychain operations API key storage needs, so tests can use a fake.
public protocol KeychainStoring: Sendable {
    func readStatus(_ account: String) -> KeychainRead
    func set(_ value: String, for account: String) -> Bool
    /// True when the item is gone afterwards, including when there was none.
    func delete(_ account: String) -> Bool
}

/// The real Keychain, service `com.timmal.push-to-talk`.
public struct SystemKeychain: KeychainStoring {
    public init() {}
    public func readStatus(_ account: String) -> KeychainRead { Keychain.readStatus(account) }
    public func set(_ value: String, for account: String) -> Bool { Keychain.set(value, for: account) }
    public func delete(_ account: String) -> Bool { Keychain.delete(account) }
}

/// Generic-password items for this app's secrets.
public enum Keychain {
    private static let service = "com.timmal.push-to-talk"

    private static func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    public static func string(for account: String) -> String? {
        if case .found(let value) = readStatus(account) { return value }
        return nil
    }

    public static func readStatus(_ account: String) -> KeychainRead {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
                pttLog("Keychain read \(account): unreadable data")
                return .failed(errSecDecode)
            }
            return .found(value)
        case errSecItemNotFound:
            return .notFound
        default:
            pttLog("Keychain read \(account) failed: \(status)")
            return .failed(status)
        }
    }

    /// The stored value, nil when there is none; throws the status when the Keychain
    /// can't answer (locked, access denied), so callers don't take that for "no key".
    public static func read(_ account: String) throws -> String? {
        switch readStatus(account) {
        case .found(let value): return value
        case .notFound:         return nil
        case .failed(let status): throw KeychainError(status: status)
        }
    }

    @discardableResult
    public static func set(_ value: String, for account: String) -> Bool {
        let data = Data(value.utf8)
        let status = SecItemUpdate(query(account) as CFDictionary,
                                   [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else {
            pttLog("Keychain update failed: \(status)")
            return false
        }
        var add = query(account)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let added = SecItemAdd(add as CFDictionary, nil)
        if added != errSecSuccess { pttLog("Keychain add failed: \(added)") }
        return added == errSecSuccess
    }

    @discardableResult
    public static func delete(_ account: String) -> Bool {
        let status = SecItemDelete(query(account) as CFDictionary)
        if status != errSecSuccess, status != errSecItemNotFound {
            pttLog("Keychain delete failed: \(status)")
            return false
        }
        return true
    }
}

public struct KeychainError: Error, Equatable {
    public let status: OSStatus
}

/// Thread-safe, non-blocking cache for a single Keychain secret.
///
/// The Keychain read runs off the main thread in state `.loading` so a password prompt
/// never stalls the main run loop or the hotkey event tap on it (HS-54). Only one read
/// runs at a time; concurrent callers wait for its outcome instead of triggering a second prompt.
public final class GeminiKeyStore: @unchecked Sendable {
    public enum Availability: Equatable, Sendable {
        case notLoaded
        case loading
        case loaded
        case unavailable
    }

    private let account: String
    private let keychain: KeychainStoring
    private let condition = NSCondition()
    private var key: String?
    private var state: Availability = .notLoaded

    public init(account: String = "gemini-api-key", keychain: KeychainStoring = SystemKeychain()) {
        self.account = account
        self.key = nil
        self.keychain = keychain
    }

    public var availability: Availability {
        condition.lock(); defer { condition.unlock() }
        return state
    }

    /// The key if already loaded, else nil — also while a read is running.
    /// Never reads the Keychain and never waits: safe for SwiftUI view bodies on main.
    public func loadedKey() -> String? {
        condition.lock(); defer { condition.unlock() }
        return state == .loaded ? key : nil
    }

    /// Reads the Keychain off the calling thread on first call; suspends instead of
    /// blocking main while a password prompt is up. Doesn't prompt again after a failed read.
    public func keyLoadingInBackground() async -> String? {
        let fast = cachedIfLoaded()
        if fast.loaded { return fast.key }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            loadInBackground(retry: false) { _ in done.resume() }
        }
        return loadedKey()
    }

    private func cachedIfLoaded() -> (loaded: Bool, key: String?) {
        condition.lock(); defer { condition.unlock() }
        return (state == .loaded, state == .loaded ? key : nil)
    }

    /// Reads the Keychain on a background queue and calls `completion` on the main queue.
    public func loadInBackground(retry: Bool, completion: @escaping @Sendable (Availability) -> Void) {
        condition.lock()
        let claimed = Self.needsLoad(state, retry: retry)
        if claimed { state = .loading }
        condition.unlock()
        DispatchQueue.global(qos: .userInitiated).async {
            if claimed { self.runLoad() }
            self.condition.lock()
            while self.state == .loading { self.condition.wait() }
            let outcome = self.state
            self.condition.unlock()
            DispatchQueue.main.async { completion(outcome) }
        }
    }

    /// nil or empty removes the key. False when the Keychain is unavailable or the write failed.
    @discardableResult
    public func setKey(_ newValue: String?) -> Bool {
        condition.lock(); defer { condition.unlock() }
        guard state == .loaded else {
            pttLog("Keychain: API key unavailable, not saved")
            return false
        }
        let saved: Bool
        let nextKey: String?
        if let newValue, !newValue.isEmpty {
            saved = keychain.set(newValue, for: account)
            nextKey = newValue
        } else {
            saved = keychain.delete(account)
            nextKey = nil
        }
        guard saved else { return false }
        key = nextKey
        return true
    }

    private static func needsLoad(_ state: Availability, retry: Bool) -> Bool {
        state == .notLoaded || (retry && state == .unavailable)
    }

    private func runLoad() {
        let outcome = keychain.readStatus(account)
        condition.lock()
        switch outcome {
        case .found(let value):
            key = value
            state = .loaded
        case .notFound:
            key = nil
            state = .loaded
        case .failed:
            state = .unavailable
        }
        condition.broadcast()
        condition.unlock()
    }
}
