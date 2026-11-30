import Security
import XCTest
@testable import HoldSpeakCore

final class GeminiKeyStoreTests: XCTestCase {
    private final class FakeKeychain: KeychainStoring, @unchecked Sendable {
        let lock = NSLock()
        var items: [String: String] = [:]
        var failStatus: OSStatus?
        var reads: [String] = []
        var readsOnMain: [Bool] = []
        let readStarted = DispatchSemaphore(value: 0)
        var gate: DispatchSemaphore?

        func readStatus(_ account: String) -> KeychainRead {
            lock.lock()
            reads.append(account)
            readsOnMain.append(Thread.isMainThread)
            let gate = self.gate
            lock.unlock()

            readStarted.signal()
            gate?.wait()

            lock.lock()
            defer { lock.unlock() }
            if let failStatus { return .failed(failStatus) }
            if let v = items[account] { return .found(v) }
            return .notFound
        }

        func set(_ value: String, for account: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard failStatus == nil else { return false }
            items[account] = value
            return true
        }

        func delete(_ account: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard failStatus == nil else { return false }
            items[account] = nil
            return true
        }
    }

    func test_loadedKey_notLoaded_neverTouchesKeychain() {
        let kc = FakeKeychain()
        kc.items["gemini-api-key"] = "g-key"
        let store = GeminiKeyStore(keychain: kc)
        XCTAssertNil(store.loadedKey())
        XCTAssertTrue(kc.reads.isEmpty)
        XCTAssertEqual(store.availability, .notLoaded)
    }

    func test_loadedKey_whileLoading_returnsImmediatelyThenKey() {
        let kc = FakeKeychain()
        kc.items["gemini-api-key"] = "g-key"
        let gate = DispatchSemaphore(value: 0)
        kc.gate = gate
        let store = GeminiKeyStore(keychain: kc)

        let done = expectation(description: "loaded")
        store.loadInBackground(retry: false) { _ in done.fulfill() }
        XCTAssertEqual(kc.readStarted.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(store.availability, .loading)
        XCTAssertNil(store.loadedKey())

        kc.gate = nil
        gate.signal()
        wait(for: [done], timeout: 5)
        XCTAssertEqual(store.loadedKey(), "g-key")
        XCTAssertEqual(kc.readsOnMain, [false])
    }

    func test_keyLoadingInBackground_readsOffMainAndCachesResult() {
        let kc = FakeKeychain()
        kc.items["gemini-api-key"] = "g-key"
        let store = GeminiKeyStore(keychain: kc)

        let first = expectation(description: "first")
        Task { @MainActor in
            let key = await store.keyLoadingInBackground()
            XCTAssertEqual(key, "g-key")
            first.fulfill()
        }
        wait(for: [first], timeout: 5)
        XCTAssertEqual(kc.readsOnMain, [false])

        let second = expectation(description: "second")
        Task { @MainActor in
            let key = await store.keyLoadingInBackground()
            XCTAssertEqual(key, "g-key")
            second.fulfill()
        }
        wait(for: [second], timeout: 5)
        XCTAssertEqual(kc.reads.count, 1)
    }

    func test_deniedRead_doesNotPromptAgainUntilRetry_andBlocksSave() {
        let kc = FakeKeychain()
        kc.items["gemini-api-key"] = "g-key"
        kc.failStatus = errSecUserCanceled
        let store = GeminiKeyStore(keychain: kc)

        for _ in 0..<2 {
            let done = expectation(description: "denied")
            Task { @MainActor in
                let key = await store.keyLoadingInBackground()
                XCTAssertNil(key)
                done.fulfill()
            }
            wait(for: [done], timeout: 5)
        }
        XCTAssertEqual(kc.reads.count, 1)
        XCTAssertEqual(store.availability, .unavailable)
        XCTAssertFalse(store.setKey("new-key"))
        XCTAssertEqual(kc.items["gemini-api-key"], "g-key")

        // Explicit retry after user unlocks/allows succeeds.
        kc.failStatus = nil
        let retried = expectation(description: "retried")
        store.loadInBackground(retry: true) { availability in
            XCTAssertEqual(availability, .loaded)
            retried.fulfill()
        }
        wait(for: [retried], timeout: 5)
        XCTAssertEqual(store.loadedKey(), "g-key")
        XCTAssertTrue(store.setKey("updated-key"))
        XCTAssertEqual(store.loadedKey(), "updated-key")
    }
}
