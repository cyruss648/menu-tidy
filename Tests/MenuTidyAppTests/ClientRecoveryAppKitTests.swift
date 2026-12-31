import AppKit
import MenuTidyCore
import XCTest
@testable import MenuTidy

/// Run the production reconnect and quit delegates in a real AppKit event
/// loop. Only the isolated child may terminate. No production stores, helper
/// process, status items, or update checks are used by the fixture.
@MainActor
final class ClientRecoveryAppKitTests: XCTestCase {
    func testAppKitQuitAndRecovery() throws {
        let environment = ProcessInfo.processInfo.environment
        let key = "MenuTidyReconnectChild"
        if let name = environment[key], let scenario = Scenario(rawValue: name) {
            guard let id = environment["MenuTidyQuitSuite"], UUID(uuidString: id) != nil else {
                return XCTFail("Missing child suite identifier")
            }
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            let delegate = try QuitDelegate(scenario: scenario, suite: Self.suite(id))
            app.delegate = delegate
            DispatchQueue.global().asyncAfter(deadline: .now() + 8) { _exit(42) }
            withExtendedLifetime(delegate) { app.run() }
            return XCTFail("Expected AppKit to exit")
        }
        for scenario in Scenario.allCases {
            let id = UUID().uuidString
            defer { UserDefaults.standard.removePersistentDomain(forName: Self.suite(id)) }
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            child.arguments = ["xctest", "-XCTest",
                "MenuTidyAppTests.ClientRecoveryAppKitTests/testAppKitQuitAndRecovery",
                Bundle(for: Self.self).bundlePath]
            child.environment = environment.merging([key: scenario.rawValue, "MenuTidyQuitSuite": id]) { _, new in new }
            let output = Pipe()
            child.standardOutput = output
            child.standardError = FileHandle.nullDevice
            let ended = DispatchSemaphore(value: 0)
            child.terminationHandler = { _ in ended.signal() }
            try child.run()
            guard ended.wait(timeout: .now() + 20) == .success else {
                child.terminate()
                return XCTFail("Timed out waiting for the isolated AppKit process: \(scenario)")
            }
            let log = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let events = log.split(separator: "\n").filter { $0.hasPrefix("event ") }.map { String($0.dropFirst(6)) }
            XCTAssertEqual(child.terminationStatus, 0, "\(scenario): \(events)")
            XCTAssertEqual(events, scenario.expected, scenario.rawValue)
        }
    }

    private static func suite(_ id: String) -> String { "dev.hdh.MenuTidy.tests.quit.\(id)" }
}

private enum Scenario: String, CaseIterable {
    case automatic, explicit, refused, launchFailure, normal, immediate
    case ownerReplaced, locked, settingsOpened, permissionRevoked

    var expected: [String] {
        switch self {
        case .automatic: ["probe", "deferred", "cleanup", "background", "exit"]
        case .explicit: ["probe", "deferred", "cleanup", "settings", "exit"]
        case .refused: ["probe", "deferred", "cleanup", "recovered", "deferred", "cleanup", "exit"]
        case .launchFailure: ["probe", "deferred", "cleanup", "background", "recovered", "immediate", "exit"]
        case .locked: ["probe", "deferred", "cleanup", "recovered", "probe", "deferred", "background", "exit"]
        case .ownerReplaced, .settingsOpened, .permissionRevoked:
            ["probe", "deferred", "cleanup", "recovered", "immediate", "exit"]
        case .normal: ["deferred", "cleanup", "exit"]
        case .immediate: ["immediate", "exit"]
        }
    }
}

@MainActor
private final class QuitDelegate: NSObject, NSApplicationDelegate {
    private let delegate = AppDelegate()
    private let model: MenuTidyModel
    private let defaults: UserDefaults
    private let system = MenuTidyTestEnvironment()
    private let scenario: Scenario
    private let budget = "menuBarClientRecoveryBoot.v1"

    init(scenario: Scenario, suite: String) throws {
        self.scenario = scenario
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: "hasCompletedSetup")
        for key in ["startupApplyPending", "periodicApplyPending", "shortcutEnabled", "autoCollapse"] {
            defaults.set(false, forKey: key)
        }
        let bundle = "org.example.QuitFixture"
        defaults.set(try JSONEncoder().encode(NativeTrayChoices(existing: [bundle: .collapsible])),
                     forKey: "nativeTrayChoices.v1")
        system.uptime = 100
        system.runningBundles = [bundle]
        system.identities["owner"] = .init(id: "owner", pid: 10001, bundleIdentifier: bundle, launchTime: 100)
        system.ownerReadFailures = [.init(owner: MenuBarOwner(pid: 10001, bundleIdentifier: bundle,
            name: "Fixture", launchTime: 100), error: MenuBarClientRecoveryPolicy.apiDisabledError)]
        system.probeFreshMenuBarClient = { _ in
            try? await Task.sleep(for: .milliseconds(10))
            mark("probe")
            return true
        }
        model = MenuTidyModel(testing: system, defaults: defaults)
        super.init()
        delegate.connectModel(model) { [weak self] showSettings in
            guard let self, self.system.managedBundles.isEmpty,
                  self.defaults.string(forKey: self.budget) == self.system.clientRecoveryBootIdentifier else {
                mark("invalid-handoff")
                return false
            }
            mark(showSettings ? "settings" : "background")
            return scenario != .launchFailure
        }
        if scenario != .immediate {
            system.managedBundles = [bundle]
            system.allowed[bundle] = false
        }
        var refuse = scenario == .refused
        system.beforeRestore = { [weak self] in
            mark("cleanup")
            switch scenario {
            case .ownerReplaced:
                self?.system.identities["owner"] = .init(id: "owner", pid: 10001,
                    bundleIdentifier: bundle, launchTime: 101)
            case .locked: self?.model.setDesktopSessionAvailableForTesting(false)
            case .settingsOpened: self?.model.settingsVisible = true
            case .permissionRevoked:
                self?.system.accessibilityGranted = false
                self?.system.beforeScan = { mark("unauthorized-scan") }
            default: break
            }
            if refuse {
                refuse = false
                self?.model.quit()
                throw MenuBarAccessError.rejected
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            if scenario == .normal || scenario == .immediate {
                model.quit()
                model.quit()
                return
            }
            model.settingsVisible = scenario == .explicit
            for _ in 0..<3 {
                model.refreshMenuItems()
                await model.waitForTestingOperations()
            }
            if scenario == .explicit, let row = model.managementItems.first {
                model.reconnectMenuBarClient(id: row.id)
                await model.waitForTestingOperations()
            }
            // A refused quit returns to the same process. A subsequent
            // ordinary quit may not inherit a stale relaunch request.
            guard !model.isReconnectingMenuBarClient, !model.isRecoveringPositions,
                  !model.isRefreshing, defaults.string(forKey: budget) == nil else {
                mark("stuck")
                return
            }
            if scenario == .permissionRevoked && model.accessibilityGranted { mark("stale-permission") }
            mark("recovered")
            if scenario == .locked {
                model.setDesktopSessionAvailableForTesting(true)
                system.uptime += 3
                system.maintenanceTimer?.fire()
                await model.waitForTestingOperations()
                for _ in 0..<3 {
                    model.refreshMenuItems()
                    await model.waitForTestingOperations()
                }
            }
            model.quit()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let reply = delegate.applicationShouldTerminate(sender)
        mark(reply == .terminateLater ? "deferred" : "immediate")
        return reply
    }

    func applicationWillTerminate(_ notification: Notification) {
        delegate.applicationWillTerminate(notification)
        mark("exit")
    }
}

private func mark(_ stage: String) {
    FileHandle.standardOutput.write(Data("event \(stage)\n".utf8))
}
