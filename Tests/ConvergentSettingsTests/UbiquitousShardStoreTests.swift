#if canImport(Darwin)
import Foundation
import XCTest
@testable import ConvergentSettings

/// A monotonic instant the test moves by hand.
final class ManualInstant: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now

    var now: ContinuousClock.Instant {
        lock.lock(); defer { lock.unlock() }
        return instant
    }

    func advance(by duration: Duration) {
        lock.lock(); defer { lock.unlock() }
        instant = instant.advanced(by: duration)
    }
}

/// The freshness signal that gates retirement on real iCloud storage. These tests never read
/// or write keys, so they need no iCloud entitlement.
final class UbiquitousFreshnessTests: XCTestCase {
    private func change(_ reason: ExternalChange.Reason) -> ExternalChange {
        ExternalChange(reason: reason, changedKeys: [])
    }

    func testTheViewIsNotCurrentBeforeAnyDownloadNotification() async {
        let store = UbiquitousShardStore(freshnessWindow: .seconds(60), now: { ContinuousClock.now })
        let current = await store.viewIsCurrent()
        XCTAssertFalse(current)
    }

    func testADownloadMakesTheViewCurrentOnlyWithinTheWindow() async {
        let clock = ManualInstant()
        let store = UbiquitousShardStore(freshnessWindow: .seconds(60), now: { clock.now })
        await store.record(change(.serverChange))
        let fresh = await store.viewIsCurrent()
        XCTAssertTrue(fresh)
        clock.advance(by: .seconds(61))
        let stale = await store.viewIsCurrent()
        XCTAssertFalse(stale)
    }

    func testAnAccountChangeClearsTheSignalUntilTheNextDownload() async {
        let clock = ManualInstant()
        let store = UbiquitousShardStore(freshnessWindow: .seconds(60), now: { clock.now })
        await store.record(change(.initialSync))
        await store.record(change(.accountChange))
        let afterSwitch = await store.viewIsCurrent()
        XCTAssertFalse(afterSwitch)
        await store.record(change(.serverChange))
        let afterDownload = await store.viewIsCurrent()
        XCTAssertTrue(afterDownload)
    }

    func testNotificationsAreRecordedInArrivalOrderBeforeTheAppSeesThem() async throws {
        let store = UbiquitousShardStore(freshnessWindow: .seconds(60), now: { ContinuousClock.now })
        let stream = store.externalChanges()
        let center = NotificationCenter.default
        let name = NSUbiquitousKeyValueStore.didChangeExternallyNotification
        let object = NSUbiquitousKeyValueStore.default
        center.post(name: name, object: object,
                    userInfo: [NSUbiquitousKeyValueStoreChangeReasonKey: NSUbiquitousKeyValueStoreServerChange])
        center.post(name: name, object: object,
                    userInfo: [NSUbiquitousKeyValueStoreChangeReasonKey: NSUbiquitousKeyValueStoreAccountChange])
        var received: [ExternalChange.Reason] = []
        for await change in stream {
            received.append(change.reason)
            if received.count == 2 { break }
        }
        XCTAssertEqual(received, [.serverChange, .accountChange])
        let afterSwitch = await store.viewIsCurrent()
        XCTAssertFalse(afterSwitch, "the account change came last, so the view is not current")
    }
}
#endif

#if canImport(Darwin)
/// Guards against the protocol extension's defaults silently becoming the adapter's witnesses.
final class UbiquitousWitnessTests: XCTestCase {
    func testCallsThroughShardStoreReachTheAdaptersFreshnessSignal() async {
        let store = UbiquitousShardStore(freshnessWindow: .seconds(60), now: { ContinuousClock.now })
        await store.record(ExternalChange(reason: .serverChange, changedKeys: []))
        let existential: any ShardStore = store
        let current = await existential.viewIsCurrent()
        XCTAssertTrue(current)
    }
}
#endif
