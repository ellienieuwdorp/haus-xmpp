import XCTest
import os
@testable import HausXMPP

// Throwaway preference domains, named from a small set that every test reuses. The simulator's cfprefsd keeps a folder
// handle for each domain name it has seen, and with 256 open it refuses every write until the simulator restarts.
enum TestPreferences {
    private static let taken = OSAllocatedUnfairLock(initialState: Set<String>())

    static func take() -> PreUpgradeSnapshot.DefaultsDomain {
        let name = taken.withLock { taken in
            var slot = 0
            while !taken.insert("haus.xmpp.tests.preferences-\(slot)").inserted { slot += 1 }
            return "haus.xmpp.tests.preferences-\(slot)"
        }
        guard let defaults = UserDefaults(suiteName: name) else { preconditionFailure("\(name) cannot name a domain") }
        let domain = PreUpgradeSnapshot.DefaultsDomain(defaults: defaults, name: name)
        domain.defaults.removePersistentDomain(forName: name)
        return domain
    }

    static func giveBack(_ domain: PreUpgradeSnapshot.DefaultsDomain) {
        domain.defaults.removePersistentDomain(forName: domain.name)
        domain.defaults.synchronize()
        taken.withLock { _ = $0.remove(domain.name) }
    }
}

extension XCTestCase {
    // Empty at first, and cleared again after the test.
    func temporaryPreferences() -> PreUpgradeSnapshot.DefaultsDomain {
        let domain = TestPreferences.take()
        addTeardownBlock { TestPreferences.giveBack(domain) }
        return domain
    }
}
