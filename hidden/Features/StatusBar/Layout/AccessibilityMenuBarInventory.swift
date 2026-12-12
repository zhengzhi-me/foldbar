//
//  AccessibilityMenuBarInventory.swift
//  Hidden Bar
//
//  Copyright © 2026 Dwarves Foundation. All rights reserved.
//

import AppKit
import ApplicationServices

// Lists other apps' status items through public Accessibility API: every running
// app's AXExtrasMenuBar children, with the owning bundle from the process.
// Needs the Accessibility permission, and does not work inside the App Sandbox
// (the sandbox denies the mach-lookup to com.apple.axserver even when the
// permission is granted), so only the non-sandboxed direct build uses it.
final class AccessibilityMenuBarInventory: MenuBarInventoryProviding {
    private static let messagingTimeout: Float = 0.1

    private var hasRequestedAuthorization = false

    var isAuthorized: Bool {
        return AXIsProcessTrusted()
    }

    // Shows the system prompt once per launch; asking on every collapse would
    // nag while the user is still in System Settings.
    func requestAuthorization() {
        guard !hasRequestedAuthorization else { return }
        hasRequestedAuthorization = true
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    // Accessibility round-trips to every app take about a second in total, so the
    // walk runs off the main thread.
    func snapshot(completion: @escaping ([MenuBarInventoryItem]) -> Void) {
        // Only app bundles own status items. Skipping the rest (dozens of WebKit
        // and XPC helpers, each of which would sit out the timeout) cuts the walk
        // from ~2.8s to ~1s.
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.processIdentifier != ownPID && $0.bundleURL?.pathExtension == "app" }
            .map { (pid: $0.processIdentifier, bundleIdentifier: $0.bundleIdentifier) }
        DispatchQueue.global(qos: .userInitiated).async {
            let items = Self.statusItems(of: apps)
            DispatchQueue.main.async { completion(items) }
        }
    }

    private static func statusItems(of apps: [(pid: pid_t, bundleIdentifier: String?)]) -> [MenuBarInventoryItem] {
        var items: [MenuBarInventoryItem] = []
        for app in apps {
            let element = AXUIElementCreateApplication(app.pid)
            // The default timeout is several seconds per app, and one busy or hung
            // app then stalls the collapse (measured: ~18s on a normal session).
            AXUIElementSetMessagingTimeout(element, messagingTimeout)
            var barValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, "AXExtrasMenuBar" as CFString, &barValue) == .success,
                  let bar = barValue else { continue }
            var childrenValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(bar as! AXUIElement, kAXChildrenAttribute as CFString, &childrenValue) == .success,
                  let children = childrenValue as? [AXUIElement] else { continue }
            for child in children {
                guard let frame = frame(of: child) else { continue }
                items.append(MenuBarInventoryItem(bundleIdentifier: app.bundleIdentifier, frame: frame))
            }
        }
        return items
    }

    // Accessibility frames use a top-left origin, AppKit's bottom-left. Only the
    // horizontal position matters for sections, and x is the same in both.
    private static func frame(of element: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(positionValue as! AXValue, .cgPoint, &position)
        AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        return CGRect(origin: position, size: size)
    }
}

// The system owns overflow; use its accessibility action rather than posting
// mouse events or guessing a position. The expanded identifier is deliberately
// excluded so opening FoldBar never toggles an already-open overflow closed.
enum SystemMenuBarOverflow {
    static let collapsedIdentifier = "menu-bar-overflow-indicator"
    static let expandedIdentifier = "menu-bar-overflow-indicator-expanded"

    static func isCollapsedIndicator(_ identifier: String) -> Bool {
        identifier == collapsedIdentifier
    }

    static func open(on screen: CGRect, ifStillExpanded: @escaping () -> Bool,
                     completion: @escaping (Bool) -> Void) {
        guard AXIsProcessTrusted() else { return completion(true) }
        let pids = NSWorkspace.shared.runningApplications
            .filter { $0.bundleIdentifier == "com.apple.MenuBarAgent" }
            .map(\.processIdentifier)
        DispatchQueue.global(qos: .userInitiated).async {
            var indicator: AXUIElement?
            var alreadyExpanded = false
            for pid in pids {
                let app = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(app, 0.1)
                var queue: [(AXUIElement, Int)] = [(app, 0)]
                var visited = 0
                while !queue.isEmpty && visited < 256 {
                    let (element, depth) = queue.removeFirst()
                    visited += 1
                    let identifier = value(kAXIdentifierAttribute, of: element) as? String
                    if identifier == collapsedIdentifier || identifier == expandedIdentifier,
                       let positionValue = value(kAXPositionAttribute, of: element),
                       CFGetTypeID(positionValue) == AXValueGetTypeID() {
                        var position = CGPoint.zero
                        AXValueGetValue(positionValue as! AXValue, .cgPoint, &position)
                        if screen.contains(position) {
                            if identifier == expandedIdentifier { alreadyExpanded = true }
                            else { indicator = element }
                            break
                        }
                    }
                    guard depth < 5 else { continue }
                    // AXMenuBar / AXExtrasMenuBar can be separate from AXChildren.
                    for attribute in [kAXChildrenAttribute, kAXMenuBarAttribute, "AXExtrasMenuBar", kAXWindowsAttribute] {
                        if let children = value(attribute, of: element) as? [AXUIElement] {
                            queue.append(contentsOf: children.map { ($0, depth + 1) })
                        } else if let child = value(attribute, of: element),
                                  CFGetTypeID(child) == AXUIElementGetTypeID() {
                            queue.append((child as! AXUIElement, depth + 1))
                        }
                    }
                }
                if indicator != nil || alreadyExpanded { break }
            }
            DispatchQueue.main.async {
                guard ifStillExpanded() else { return completion(true) }
                if alreadyExpanded { return completion(true) }
                guard let indicator = indicator else { return completion(false) }
                AXUIElementSetMessagingTimeout(indicator, 0.1)
                // Re-check the identifier: the user may have opened it during
                // the AX walk. Never turn an open overflow into a close action.
                guard let identifier = value(kAXIdentifierAttribute, of: indicator) as? String else {
                    return completion(false)
                }
                guard isCollapsedIndicator(identifier) else { return completion(identifier == expandedIdentifier) }
                let result = AXUIElementPerformAction(indicator, kAXPressAction as CFString)
                if result != .success { NSLog("SystemOverflow: AXPress failed (%d)", result.rawValue) }
                completion(result == .success)
            }
        }
    }

    private static func value(_ attribute: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }
}
