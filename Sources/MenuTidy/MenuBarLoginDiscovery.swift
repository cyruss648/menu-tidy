import Foundation

/// A login can invalidate per-application access while the desktop is starting.
/// A menu host restart on an established desktop should never postpone discovery.
enum MenuBarLoginDiscovery {
    private static let settlingTime: TimeInterval = 20
    private static let maximumLaunchSkew: TimeInterval = 5
    private static let maximumDelay: TimeInterval = 8

    // Failure to identify a login pair is not evidence of a settled desktop.
    // A wholly optional pre-read must stay out of both login and host churn.
    static func permitsEarlyInventory(owners: [MenuBarOwner], now: TimeInterval) -> Bool {
        guard now.isFinite, now > 0 else { return false }
        var menuHosts = Set<pid_t>()
        var desktopHosts = Set<pid_t>()
        for owner in owners {
            switch owner.bundleIdentifier {
            case "com.apple.MenuBarAgent", "com.apple.controlcenter": menuHosts.insert(owner.pid)
            case "com.apple.dock", "com.apple.finder", "com.apple.systemuiserver": desktopHosts.insert(owner.pid)
            default: continue
            }
            guard owner.pid > 0, owner.launchTime.isFinite, owner.launchTime > 0,
                  now - owner.launchTime >= 60 else { return false }
        }
        return !menuHosts.isEmpty && !desktopHosts.isEmpty && menuHosts.isDisjoint(with: desktopHosts)
    }

    static func initialDelay(owners: [MenuBarOwner], now: TimeInterval,
                             supportsTargetAccess: Bool) -> TimeInterval? {
        guard supportsTargetAccess, now.isFinite, now > 0 else { return nil }
        var menuHosts: [MenuBarOwner] = []
        var desktopHosts: [MenuBarOwner] = []
        for owner in owners {
            guard owner.pid > 0, owner.launchTime.isFinite, owner.launchTime > 0,
                  (0...settlingTime).contains(now - owner.launchTime) else { continue }
            switch owner.bundleIdentifier {
            case "com.apple.MenuBarAgent", "com.apple.controlcenter":
                menuHosts.append(owner)
            case "com.apple.dock", "com.apple.finder", "com.apple.systemuiserver":
                desktopHosts.append(owner)
            default:
                continue
            }
        }

        // Only matched hosts can extend the window. An unrelated later restart
        // must not move the deadline of an earlier, valid login pair.
        var latestLaunch: TimeInterval?
        for menu in menuHosts {
            for desktop in desktopHosts where menu.pid != desktop.pid &&
                abs(menu.launchTime - desktop.launchTime) <= maximumLaunchSkew {
                latestLaunch = max(latestLaunch ?? 0, max(menu.launchTime, desktop.launchTime))
            }
        }
        guard let latestLaunch else { return nil }
        let remaining = settlingTime - (now - latestLaunch)
        // Leave time for the separate ten-second startup recovery timer.
        return remaining > 0 ? min(remaining, maximumDelay) : nil
    }
}
