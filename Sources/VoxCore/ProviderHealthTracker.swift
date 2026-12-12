import Foundation

/// Tracks transient provider failures without persisting credentials, endpoints, or payloads.
public actor ProviderHealthTracker {
    public struct Clock: Sendable {
        package let now: @Sendable () -> Date
        public init() { self.now = Date.init }
        package init(now: @escaping @Sendable () -> Date) { self.now = now }
    }

    private let clock: Clock
    private let cooldown: TimeInterval
    private var failures: [ASRProviderID: Date] = [:]

    public init(clock: Clock = .init(), cooldown: TimeInterval = 30 * 60) {
        self.clock = clock
        self.cooldown = max(0, cooldown)
    }

    public func recordFailure(for provider: ASRProviderID) {
        failures[provider] = clock.now()
    }

    public func recordSuccess(for provider: ASRProviderID) {
        failures.removeValue(forKey: provider)
    }

    public func isHealthy(_ provider: ASRProviderID) -> Bool {
        guard let failure = failures[provider] else { return true }
        if clock.now().timeIntervalSince(failure) >= cooldown {
            failures.removeValue(forKey: provider)
            return true
        }
        return false
    }

    public func ordered(_ chain: [ASRProviderID]) -> [ASRProviderID] {
        let current = clock.now()
        var healthy: [ASRProviderID] = []
        var cooling: [ASRProviderID] = []
        var seen = Set<ASRProviderID>()
        for provider in chain where seen.insert(provider).inserted {
            if let failure = failures[provider], current.timeIntervalSince(failure) < cooldown {
                cooling.append(provider)
            } else {
                if failures[provider] != nil { failures.removeValue(forKey: provider) }
                healthy.append(provider)
            }
        }
        return healthy + cooling
    }
}
