import ApplicationServices
import Darwin
import Foundation

/// A point-in-time diagnostic for one denied owner. Only a real AX read can
/// establish whether that owner's current process accepts the request.
struct MenuBarAccessibilityTrust: Sendable {
    let general: Bool
    let allApplications: Bool?
    let target: Bool?

    // One specific owner may be allowed without all-applications access.
    // Older systems have no target query and still require a real AX read.
    var permitsRecheck: Bool { general && target != false }

    static func read(bundleIdentifier: String) -> Self {
        read(bundleIdentifier: bundleIdentifier, general: AXIsProcessTrusted(), options: targetOptions()) {
            AXIsProcessTrustedWithOptions($0 as CFDictionary)
        }
    }

    static func read(bundleIdentifier: String, general: Bool, options: (key: String, all: CFString)?,
                     query: ([String: CFString]) -> Bool) -> Self {
        guard let options, !bundleIdentifier.isEmpty else {
            return Self(general: general, allApplications: nil, target: nil)
        }
        // Omit the prompt option entirely. Each scope has its own advisory
        // result, including when authorization changes between requests.
        let all = query([options.key: options.all])
        let target = query([options.key: bundleIdentifier as CFString])
        return Self(general: general, allApplications: all, target: target)
    }

    private static func targetOptions() -> (key: String, all: CFString)? {
        // The public constants were added in macOS 27.3. Resolve the exported
        // CFStringRef variables so builds with earlier SDKs can use them too.
        guard #available(macOS 27.3, *), let handle = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(handle) }
        func constant(_ name: String) -> CFString? {
            guard let symbol = dlsym(handle, name),
                  let pointer = symbol.load(as: UnsafeRawPointer?.self) else { return nil }
            return Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue()
        }
        guard let key = constant("kAXTrustedCheckOptionTargetBundleIdentifier"),
              let all = constant("kAXTrustedCheckTargetAllApplications") else { return nil }
        return (key as String, all)
    }
}

/// Only a second, live denial from this process can confirm that recycling
/// the client is still warranted. Readability alone never proves visibility.
enum MenuBarDeniedOwnerCheck: String, Equatable, Sendable {
    case stillDenied, readable, unconfirmed

    static func evaluate(trust: MenuBarAccessibilityTrust, ownerCurrent: Bool, withinBudget: Bool,
                         cancelled: Bool, extras: AXError?, children: AXError?) -> Self {
        guard trust.permitsRecheck, ownerCurrent, withinBudget, !cancelled else { return .unconfirmed }
        if extras == .apiDisabled { return .stillDenied }
        guard extras == .success else { return .unconfirmed }
        if children == .apiDisabled { return .stillDenied }
        return children == .success ? .readable : .unconfirmed
    }
}
