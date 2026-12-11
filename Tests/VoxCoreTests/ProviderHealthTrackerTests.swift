import XCTest
@testable import VoxCore

final class ProviderHealthTrackerTests: XCTestCase {
    func testFailuresAreOrderedAfterHealthyProvidersUntilCooldown() async {
        let now = LockedDate(Date(timeIntervalSince1970: 100))
        let tracker = ProviderHealthTracker(clock: .init(now: { now.value }), cooldown: 1)
        await tracker.recordFailure(for: .apple)
        let coolingOrder = await tracker.ordered([.apple, .whisper])
        XCTAssertEqual(coolingOrder, [.whisper, .apple])
        now.value = Date(timeIntervalSince1970: 102)
        let recoveredOrder = await tracker.ordered([.apple, .whisper])
        XCTAssertEqual(recoveredOrder, [.apple, .whisper])
    }

    func testSuccessClearsFailure() async {
        let tracker = ProviderHealthTracker()
        await tracker.recordFailure(for: .whisper)
        await tracker.recordSuccess(for: .whisper)
        let order = await tracker.ordered([.whisper])
        XCTAssertEqual(order, [.whisper])
    }
}

private final class LockedDate: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Date
    init(_ value: Date) { storage = value }
    var value: Date {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); storage = newValue; lock.unlock() }
    }
}
