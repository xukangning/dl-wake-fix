import AppKit
import ApplicationServices
import IOKit

private let panelNames: Set<String> = ["FlipGo-D1", "FlipGo-D2"]
private let fullScreenAttribute = "AXFullScreen"
private let args = Set(CommandLine.arguments.dropFirst())
private let observeOnly = args.contains("--observe-only")
private let allowFullScreen = args.contains("--restore-full-screen")
private let directory = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Scripts/dl-wake-fix/event-layout", isDirectory: true)

private func log(_ line: String) {
    print("\(ISO8601DateFormatter().string(from: Date())) \(line)")
    fflush(stdout)
}

private struct Panel: Equatable {
    let bounds: CGRect
    let id: CGDirectDisplayID
}

/// Coordinate space matches the global AX window frame (not AppKit's Y-up space).
private func panels() -> [String: Panel] {
    var query = IOServiceMatching("IOUSBHostDevice") as? [String: Any] ?? [:]
    query["idVendor"] = 0x17e9
    query["idProduct"] = 0x6000
    let device = IOServiceGetMatchingService(kIOMainPortDefault, query as CFDictionary)
    guard device != 0 else { return [:] }
    IOObjectRelease(device)
    var result: [String: Panel] = [:]
    for screen in NSScreen.screens where panelNames.contains(screen.localizedName) {
        guard let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              CGDisplayIsActive(n.uint32Value) != 0 else { continue }
        guard result[screen.localizedName] == nil else { return [:] }
        result[screen.localizedName] = Panel(bounds: CGDisplayBounds(n.uint32Value), id: n.uint32Value)
    }
    return result
}

private func locked() -> Bool {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
    return session["CGSSessionScreenIsLocked"] as? Bool == true
}

private func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
    return result as? T
}

private func frame(_ element: AXUIElement) -> CGRect? {
    guard let p: AXValue = attribute(element, kAXPositionAttribute),
          let s: AXValue = attribute(element, kAXSizeAttribute) else { return nil }
    var point = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(p, .cgPoint, &point), AXValueGetValue(s, .cgSize, &size),
          point.x.isFinite, point.y.isFinite, size.width.isFinite, size.height.isFinite,
          size.width >= 50, size.height >= 50 else { return nil }
    return CGRect(origin: point, size: size)
}

private func nearlyEqual(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 4) -> Bool {
    abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance &&
    abs(a.maxX - b.maxX) <= tolerance && abs(a.maxY - b.maxY) <= tolerance
}

private enum Kind: String, Codable {
    case ordinary
    case standaloneFullScreen
    case splitOrUnknownFullScreen
}

private func spansFullScreen(_ rect: CGRect, on display: CGRect) -> Bool {
    let tolerance: CGFloat = 24
    return abs(rect.minX - display.minX) <= tolerance && abs(rect.maxX - display.maxX) <= tolerance &&
        rect.height >= display.height * 0.75 && rect.minY >= display.minY - tolerance &&
        rect.maxY <= display.maxY + tolerance &&
        (abs(rect.minY - display.minY) <= tolerance || abs(rect.maxY - display.maxY) <= tolerance)
}

private func displayBounds() -> [CGRect] {
    NSScreen.screens.compactMap { screen in
        guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              CGDisplayIsActive(id.uint32Value) != 0 else { return nil }
        return CGDisplayBounds(id.uint32Value)
    }
}

private struct VisibleSurface {
    let id: CGWindowID
    let bounds: CGRect
}

private func visibleSurfaces(for pid: pid_t) -> [VisibleSurface]? {
    guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] else { return nil }
    return info.compactMap { window in
        guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
              (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
              let id = (window[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
              let raw = window[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: raw), rect.width >= 50, rect.height >= 50 else { return nil }
        return VisibleSurface(id: id, bounds: rect)
    }
}

private func uniqueSurface(in surfaces: [VisibleSurface], matching predicate: (CGRect) -> Bool) -> VisibleSurface? {
    let matches = surfaces.filter { predicate($0.bounds) }
    return matches.count == 1 ? matches.first : nil
}

private func fullScreenSurfaces(_ surfaces: [VisibleSurface], displays: [CGRect]) -> [VisibleSurface] {
    surfaces.filter { surface in displays.contains { spansFullScreen(surface.bounds, on: $0) } }
}

private func settledFullScreenSurfaceID(_ surfaces: [VisibleSurface], on display: CGRect,
                                        allDisplays: [CGRect], allowing existingIDs: Set<CGWindowID>) -> CGWindowID? {
    guard let target = uniqueSurface(in: surfaces, matching: { spansFullScreen($0, on: display) }),
          !existingIDs.contains(target.id),
          fullScreenSurfaces(surfaces, displays: allDisplays).allSatisfy({
              $0.id == target.id || existingIDs.contains($0.id)
          }) else { return nil }
    return target.id
}

private func kind(isFullScreen: Bool, rect: CGRect, display: CGRect?) -> Kind {
    guard isFullScreen else { return .ordinary }
    guard let display, spansFullScreen(rect, on: display) else { return .splitOrUnknownFullScreen }
    return .standaloneFullScreen
}

private struct WindowKey: Hashable, Codable {
    let bundle: String
    let title: String
}

private struct SavedWindow: Codable, Equatable {
    let key: WindowKey
    let panel: String
    let kind: Kind
    let relativeFrame: CGRect
}

private struct SavedLayout: Codable, Equatable {
    var windows: [WindowKey: SavedWindow] = [:]
    private(set) var protectedKeys: Set<WindowKey> = []
    private(set) var pendingRestore = false

    mutating func record(_ key: WindowKey, _ next: SavedWindow?, confirmedAtBaseline: Bool = false) {
        if protectedKeys.contains(key) {
            guard confirmedAtBaseline else { return }
            protectedKeys.remove(key)
        }
        windows[key] = next
    }

    mutating func disconnected() {
        if !windows.isEmpty { pendingRestore = true }
    }

    mutating func finishedRestoring(unresolved: Set<WindowKey>) {
        protectedKeys = unresolved.intersection(windows.keys)
        pendingRestore = false
    }
}

private struct Window {
    let key: WindowKey
    let element: AXUIElement
    let pid: pid_t
    let rect: CGRect
    let kind: Kind
}

private func matchesBaseline(_ window: Window, _ entry: SavedWindow, _ panel: Panel) -> Bool {
    if entry.isStandalone(on: panel), window.kind == .standaloneFullScreen {
        guard spansFullScreen(window.rect, on: panel.bounds),
              let surfaces = visibleSurfaces(for: window.pid) else { return false }
        return uniqueSurface(in: surfaces) { spansFullScreen($0, on: panel.bounds) } != nil
    }
    guard window.kind == entry.kind else { return false }
    let target = entry.relativeFrame.offsetBy(dx: panel.bounds.minX, dy: panel.bounds.minY)
    return nearlyEqual(window.rect, target)
}

private extension SavedWindow {
    func isStandalone(on panel: Panel) -> Bool {
        if kind == .standaloneFullScreen { return true }
        // Older snapshots could label full-width windows with a vertical AX inset as unknown.
        let target = relativeFrame.offsetBy(dx: panel.bounds.minX, dy: panel.bounds.minY)
        return kind == .splitOrUnknownFullScreen && spansFullScreen(target, on: panel.bounds)
    }
}

private func settable(_ element: AXUIElement, _ name: String) -> Bool {
    var allowed = DarwinBoolean(false)
    return AXUIElementIsAttributeSettable(element, name as CFString, &allowed) == .success && allowed.boolValue
}

@discardableResult
private func move(_ element: AXUIElement, to rect: CGRect, resize: Bool = true) -> Bool {
    var point = rect.origin
    var size = rect.size
    guard let p = AXValueCreate(.cgPoint, &point), let s = AXValueCreate(.cgSize, &size),
          AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, p) == .success else { return false }
    if resize {
        _ = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, s)
        _ = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, p)
    }
    return true
}

private final class LayoutObserver {
    private let saveURL = directory.appendingPathComponent("windows-v2.json")
    private let legacySaveURL = directory.appendingPathComponent("windows.json")
    private var baseline = SavedLayout()
    private var observers: [pid_t: AXObserver] = [:]
    private var tokens: [NSObjectProtocol] = []
    private var watched: [pid_t: [AXUIElement]] = [:]
    private var captureJob: DispatchWorkItem?
    private var restoreJob: DispatchWorkItem?
    private var priorPanels: [String: Panel]?
    private var sleeping = false
    private var needsRestore = false
    private var missing: Set<WindowKey> = []
    private var restoreActive = false
    private var fullScreenInFlight = false
    private var triedFullScreen: Set<WindowKey> = []
    private var activatedForRestore: Set<String> = []
    private var session = 0

    func start() {
        if FileManager.default.fileExists(atPath: saveURL.path) {
            do {
                baseline = try JSONDecoder().decode(SavedLayout.self, from: Data(contentsOf: saveURL))
                // If interrupted after disconnect, resume restoration before observing new positions.
                needsRestore = baseline.pendingRestore || !baseline.protectedKeys.isEmpty
            } catch {
                log("could not read protected window snapshot; leaving it unchanged")
                NSApp.terminate(nil)
                return
            }
        } else if let bytes = try? Data(contentsOf: legacySaveURL),
                  let entries = try? JSONDecoder().decode([SavedWindow].self, from: bytes) {
            for entry in entries where panelNames.contains(entry.panel) { baseline.record(entry.key, entry) }
            persist()
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.activeSpaceDidChangeNotification] {
            tokens.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                if name == NSWorkspace.screensDidSleepNotification || name == NSWorkspace.willSleepNotification {
                    self.sleeping = true
                } else if name == NSWorkspace.screensDidWakeNotification {
                    self.sleeping = false
                }
                self.topologyChanged()
            })
        }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didActivateApplicationNotification] {
            tokens.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                if name == NSWorkspace.didTerminateApplicationNotification {
                    self.detach(app.processIdentifier)
                    // Do not relaunch closed apps, but preserve the frozen baseline during disconnection.
                    if !self.needsRestore, !self.restoreActive, self.ready(panels()), let bundle = app.bundleIdentifier {
                        let before = self.baseline
                        for key in Array(self.baseline.windows.keys) where key.bundle == bundle {
                            self.baseline.record(key, nil)
                        }
                        if before != self.baseline { self.persist() }
                    }
                } else {
                    self.observe(app)
                }
                self.windowChanged()
            })
        }
        tokens.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.topologyChanged() })
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked", "com.displaylink.DisplayListUpdated"] {
            tokens.append(DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(name), object: nil, queue: .main
            ) { [weak self] _ in self?.topologyChanged() })
        }
        NSWorkspace.shared.runningApplications.forEach(observe)
        log("ready: observe-only=\(observeOnly), standalone-full-screen=\(allowFullScreen), observed-apps=\(observers.count)")
        topologyChanged()
    }

    private func observe(_ app: NSRunningApplication) {
        guard app.activationPolicy == .regular, app.bundleIdentifier != nil,
              app.processIdentifier != getpid(), observers[app.processIdentifier] == nil else { return }
        var instance: AXObserver?
        let create = AXObserverCreate(app.processIdentifier, { _, _, _, context in
            guard let context else { return }
            Unmanaged<LayoutObserver>.fromOpaque(context).takeUnretainedValue().windowChanged()
        }, &instance)
        guard create == .success, let observer = instance else { return }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.2)
        let context = Unmanaged.passUnretained(self).toOpaque()
        for event in [kAXWindowCreatedNotification, kAXMainWindowChangedNotification,
                      kAXFocusedWindowChangedNotification, kAXWindowMovedNotification, kAXWindowResizedNotification] {
            _ = AXObserverAddNotification(observer, root, event as CFString, context)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        observers[app.processIdentifier] = observer
    }

    private func detach(_ pid: pid_t) {
        if let observer = observers.removeValue(forKey: pid) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        watched.removeValue(forKey: pid)
    }

    private func windows() -> [Window] {
        let displays = displayBounds()
        return NSWorkspace.shared.runningApplications.flatMap { app -> [Window] in
            guard app.activationPolicy == .regular, app.processIdentifier != getpid(),
                  let bundle = app.bundleIdentifier else { return [] }
            let root = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.2)
            guard let elements: [AXUIElement] = attribute(root, kAXWindowsAttribute) else { return [] }
            let notificationNames = [kAXMovedNotification, kAXResizedNotification, kAXTitleChangedNotification,
                                     kAXUIElementDestroyedNotification, kAXWindowDeminiaturizedNotification]
            if let observer = observers[app.processIdentifier] {
                let old = watched[app.processIdentifier] ?? []
                let context = Unmanaged.passUnretained(self).toOpaque()
                for element in old where !elements.contains(where: { CFEqual(element, $0) }) {
                    for event in notificationNames { _ = AXObserverRemoveNotification(observer, element, event as CFString) }
                }
                for element in elements where !old.contains(where: { CFEqual(element, $0) }) {
                    for event in notificationNames { _ = AXObserverAddNotification(observer, element, event as CFString, context) }
                }
                watched[app.processIdentifier] = elements
            }
            return elements.compactMap { element in
                guard (attribute(element, kAXSubroleAttribute) as String?) == kAXStandardWindowSubrole,
                      (attribute(element, kAXMinimizedAttribute) as Bool?) != true,
                      let rect = frame(element) else { return nil }
                let title: String = attribute(element, kAXTitleAttribute) ?? ""
                let isFullScreen: Bool = attribute(element, fullScreenAttribute) ?? false
                let display = displays.first { $0.contains(CGPoint(x: rect.midX, y: rect.midY)) }
                return Window(key: WindowKey(bundle: bundle, title: title), element: element, pid: app.processIdentifier, rect: rect,
                              kind: kind(isFullScreen: isFullScreen, rect: rect, display: display))
            }
        }
    }

    private func persist() {
        do {
            let data = try JSONEncoder().encode(baseline)
            try data.write(to: saveURL, options: .atomic)
        } catch {
            log("could not save window snapshot: \(error.localizedDescription)")
        }
    }

    private func ready(_ current: [String: Panel]) -> Bool {
        !sleeping && !locked() && panelNames.isSubset(of: current.keys) && AXIsProcessTrusted() &&
        !FileManager.default.fileExists(atPath: directory.deletingLastPathComponent().appendingPathComponent("disabled").path)
    }

    private func topologyChanged() {
        let current = panels()
        if sleeping || !panelNames.isSubset(of: current.keys) {
            captureJob?.cancel()
            restoreJob?.cancel()
            restoreJob = nil
            let before = baseline
            baseline.disconnected()
            if baseline != before {
                persist()
                log("froze \(baseline.windows.count) saved external windows")
            }
            needsRestore = true
            restoreActive = false
            session += 1
            missing.removeAll()
            triedFullScreen.removeAll()
            activatedForRestore.removeAll()
        }
        if ready(current) {
            if needsRestore {
                if !restoreActive || priorPanels != current {
                    restoreJob?.cancel()
                    restoreActive = true
                    session += 1
                    missing = baseline.pendingRestore ? Set(baseline.windows.keys) : baseline.protectedKeys
                    triedFullScreen.removeAll()
                    activatedForRestore.removeAll()
                    scheduleRestore(step: 0)
                }
            } else {
                windowChanged()
            }
        }
        priorPanels = current
    }

    private func windowChanged() {
        guard !restoreActive, !needsRestore else { return }
        captureJob?.cancel()
        let job = DispatchWorkItem { [weak self] in self?.capture() }
        captureJob = job
        // AX often emits a burst for a single drag. Read only once it quiets down.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(650), execute: job)
    }

    private func capture() {
        let current = panels()
        guard !needsRestore, !restoreActive, ready(current), priorPanels == current else { return }
        let live = Dictionary(grouping: windows(), by: \.key)
        guard !live.isEmpty, panels() == current, ready(current) else { return }
        let before = baseline
        for (key, group) in live where group.count == 1 {
            let window = group[0]
            let center = CGPoint(x: window.rect.midX, y: window.rect.midY)
            guard let (name, panel) = current.first(where: { $0.value.bounds.contains(center) }) else {
                baseline.record(key, nil)
                continue
            }
            let relative = window.rect.offsetBy(dx: -panel.bounds.minX, dy: -panel.bounds.minY)
            let confirmed = baseline.windows[key].map {
                $0.panel == name && matchesBaseline(window, $0, panel)
            } ?? false
            baseline.record(key, SavedWindow(key: key, panel: name, kind: window.kind, relativeFrame: relative),
                            confirmedAtBaseline: confirmed)
        }
        for (key, group) in live where group.count > 1 { baseline.record(key, nil) }
        guard before != baseline else { return }
        persist()
        let counts = Dictionary(grouping: baseline.windows.values, by: \.kind).mapValues(\.count)
        log("saved external windows from events: ordinary=\(counts[.ordinary, default: 0]), full-screen=\(counts[.standaloneFullScreen, default: 0]), split/unknown=\(counts[.splitOrUnknownFullScreen, default: 0]), protected=\(baseline.protectedKeys.count)")
    }

    private func scheduleRestore(step: Int, after delay: Double? = nil) {
        // The last pass covers late Electron windows. An active full-screen
        // transition schedules its own continuation when macOS confirms it.
        let delays: [Double] = [2, 3, 5, 10, 10]
        let job = DispatchWorkItem { [weak self] in self?.restore(step: step) }
        restoreJob = job
        DispatchQueue.main.asyncAfter(deadline: .now() + (delay ?? delays[step]), execute: job)
    }

    private func revealFullScreenSource(for bundles: Set<String>) -> Bool {
        for bundle in bundles.subtracting(activatedForRestore).sorted() {
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
            guard apps.count == 1, let app = apps.first, !app.isActive, !app.isHidden else { continue }
            activatedForRestore.insert(bundle)
            if app.activate(options: []) {
                log("requested activation to reveal a full-screen source")
                return true
            }
        }
        return false
    }

    private func restore(step: Int) {
        restoreJob = nil
        guard restoreActive, needsRestore else { return }
        if fullScreenInFlight {
            let job = DispatchWorkItem { [weak self] in self?.restore(step: step) }
            restoreJob = job
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500), execute: job)
            return
        }
        let current = panels()
        guard ready(current), current == priorPanels else {
            restoreActive = false
            topologyChanged()
            return
        }
        let live = Dictionary(grouping: windows(), by: \.key)
        guard ready(current), panels() == current else { restoreActive = false; topologyChanged(); return }
        var unavailable = 0
        var ambiguous = 0
        var sourcesToReveal: Set<String> = []
        for key in Array(missing) {
            guard let entry = baseline.windows[key], let panel = current[entry.panel] else { continue }
            let canRestoreFullScreen = allowFullScreen && !observeOnly && entry.isStandalone(on: panel) &&
                !triedFullScreen.contains(key)
            guard let options = live[key] else {
                unavailable += 1
                if canRestoreFullScreen { sourcesToReveal.insert(key.bundle) }
                continue
            }
            guard options.count == 1 else { ambiguous += 1; continue }
            let window = options[0]
            if matchesBaseline(window, entry, panel) {
                missing.remove(key)
                continue
            }
            if entry.kind == .ordinary {
                let target = entry.relativeFrame.offsetBy(dx: panel.bounds.minX, dy: panel.bounds.minY)
                if !observeOnly, window.kind == .ordinary, settable(window.element, kAXPositionAttribute),
                   move(window.element, to: target), let actual = frame(window.element), nearlyEqual(actual, target) {
                    missing.remove(key)
                    log("restored one ordinary window to \(entry.panel)")
                }
            } else if canRestoreFullScreen,
                      window.kind == .standaloneFullScreen ||
                      (entry.kind == .standaloneFullScreen && window.kind == .ordinary),
                      settable(window.element, fullScreenAttribute) {
                // Only one window at a time can change Spaces. Resume this pass
                // once the animation has settled before acting on another.
                if restoreFullScreen(window, to: panel, named: entry.panel, step: step) { return }
                sourcesToReveal.insert(key.bundle)
            }
        }
        if !sourcesToReveal.isEmpty, ready(current), panels() == current,
           revealFullScreenSource(for: sourcesToReveal) {
            scheduleRestore(step: step, after: 1)
            return
        }
        if !missing.isEmpty && step < 4 {
            scheduleRestore(step: step + 1)
        } else {
            let unresolved = Dictionary(grouping: missing.compactMap { baseline.windows[$0] }, by: \.kind).mapValues(\.count)
            baseline.finishedRestoring(unresolved: missing)
            persist()
            log("window pass complete: unresolved ordinary=\(unresolved[.ordinary, default: 0]), full-screen=\(unresolved[.standaloneFullScreen, default: 0]), split/unknown=\(unresolved[.splitOrUnknownFullScreen, default: 0]), unavailable=\(unavailable), ambiguous=\(ambiguous)")
            needsRestore = false
            restoreActive = false
        }
    }

    private func restoreFullScreen(_ window: Window, to panel: Panel, named name: String, step: Int) -> Bool {
        let element = window.element
        let displays = displayBounds()
        guard let wasFullScreen: Bool = attribute(element, fullScreenAttribute),
              let initial = visibleSurfaces(for: window.pid),
              let start = uniqueSurface(in: initial, matching: { bounds in
                  if wasFullScreen {
                      return displays.contains { spansFullScreen(window.rect, on: $0) && spansFullScreen(bounds, on: $0) }
                  }
                  return nearlyEqual(bounds, window.rect, tolerance: 8)
              }) else {
            return false
        }
        let otherFullScreenIDs = Set(fullScreenSurfaces(initial, displays: displays).map(\.id)).subtracting([start.id])

        let restoreSession = session
        let topology = priorPanels
        triedFullScreen.insert(window.key)
        fullScreenInFlight = true
        func sessionStillValid() -> Bool {
            let current = panels()
            return restoreSession == session && restoreActive && needsRestore && ready(current) && topology == current
        }
        func finish(_ success: Bool, phase: String) {
            fullScreenInFlight = false
            if success { missing.remove(window.key) }
            log("full-screen restore \(success ? "confirmed" : "unresolved") on \(name) (\(phase))")
            guard restoreSession == session, restoreActive, needsRestore else { topologyChanged(); return }
            restoreJob?.cancel()
            let job = DispatchWorkItem { [weak self] in self?.restore(step: step) }
            restoreJob = job
            DispatchQueue.main.async(execute: job)
        }
        func waitFor(_ condition: @escaping () -> Bool, deadline: DispatchTime,
                     completion: @escaping (Bool) -> Void) {
            guard sessionStillValid() else { completion(false); return }
            if condition() { completion(true); return }
            guard .now() < deadline else { completion(false); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250)) {
                waitFor(condition, deadline: deadline, completion: completion)
            }
        }
        func setFullScreen(_ enabled: Bool) -> Bool {
            AXUIElementSetAttributeValue(element, fullScreenAttribute as CFString,
                                         enabled ? kCFBooleanTrue : kCFBooleanFalse) == .success
        }
        func ordinarySurface(at destination: CGRect? = nil) -> CGRect? {
            guard (attribute(element, fullScreenAttribute) as Bool?) == false, let actual = frame(element),
                  let surfaces = visibleSurfaces(for: window.pid),
                  let ordinary = uniqueSurface(in: surfaces, matching: { nearlyEqual($0, actual, tolerance: 8) }),
                  fullScreenSurfaces(surfaces, displays: displays).allSatisfy({
                      otherFullScreenIDs.contains($0.id) || (!wasFullScreen && $0.id == ordinary.id)
                  }) else { return nil }
            if let destination, !destination.contains(CGPoint(x: actual.midX, y: actual.midY)) { return nil }
            return actual
        }

        if wasFullScreen && !setFullScreen(false) {
            finish(false, phase: "exit request rejected")
            return true
        }
        waitFor({
            ordinarySurface() != nil
        }, deadline: .now() + .seconds(6)) { exited in
            guard exited, let oldFrame = ordinarySurface() else {
                finish(false, phase: "waiting for the ordinary surface")
                return
            }
            let center = CGPoint(x: panel.bounds.midX, y: panel.bounds.midY)
            let origin = CGPoint(x: center.x - oldFrame.width / 2, y: center.y - oldFrame.height / 2)
            let destination = CGRect(origin: origin, size: oldFrame.size)
            func restorePriorMode(phase: String) {
                guard sessionStillValid(), ordinarySurface() != nil,
                      move(element, to: oldFrame, resize: false) else {
                    finish(false, phase: phase)
                    return
                }
                waitFor({ ordinarySurface().map { nearlyEqual($0, oldFrame, tolerance: 8) } ?? false },
                        deadline: .now() + .seconds(2)) { returned in
                    if returned && wasFullScreen { _ = setFullScreen(true) }
                    finish(false, phase: phase)
                }
            }
            guard move(element, to: destination, resize: false) else {
                restorePriorMode(phase: "move request rejected")
                return
            }
            waitFor({
                ordinarySurface(at: panel.bounds) != nil
            }, deadline: .now() + .seconds(2)) { moved in
                guard moved, setFullScreen(true) else {
                    restorePriorMode(phase: "moving or entering")
                    return
                }
                var stableSurface: (id: CGWindowID, since: DispatchTime)?
                waitFor({
                    guard (attribute(element, fullScreenAttribute) as Bool?) == true,
                          let actual = frame(element), spansFullScreen(actual, on: panel.bounds),
                          let surfaces = visibleSurfaces(for: window.pid),
                          let id = settledFullScreenSurfaceID(surfaces, on: panel.bounds, allDisplays: displays,
                                                             allowing: otherFullScreenIDs) else {
                        stableSurface = nil
                        return false
                    }
                    let now = DispatchTime.now()
                    if let stableSurface, stableSurface.id == id {
                        return now >= stableSurface.since + .milliseconds(500)
                    }
                    stableSurface = (id, now)
                    return false
                }, deadline: .now() + .seconds(6)) { entered in
                    if entered {
                        finish(true, phase: "checking the target and source surfaces")
                    } else {
                        restorePriorMode(phase: "checking the target and source surfaces")
                    }
                }
            }
        }
        return true
    }
}

if args.contains("--self-test") {
    let display = CGRect(x: -1280, y: 300, width: 1280, height: 800)
    precondition(kind(isFullScreen: false, rect: display, display: display) == .ordinary)
    precondition(kind(isFullScreen: true, rect: display, display: display) == .standaloneFullScreen)
    precondition(kind(isFullScreen: true, rect: CGRect(x: -1280, y: 300, width: 640, height: 800), display: display) == .splitOrUnknownFullScreen)
    precondition(kind(isFullScreen: true, rect: display, display: nil) == .splitOrUnknownFullScreen)
    let insetChrome = CGRect(x: display.minX, y: display.minY + 122, width: display.width, height: display.height - 122)
    precondition(kind(isFullScreen: true, rect: insetChrome, display: display) == .standaloneFullScreen)
    precondition(kind(isFullScreen: true, rect: display.offsetBy(dx: 0, dy: 200), display: display) == .splitOrUnknownFullScreen)
    print("layout classification checks passed")
    let builtIn = CGRect(x: 0, y: 0, width: 1470, height: 956)
    let surfaces = [display, builtIn]
    let restoredSurface = VisibleSurface(id: 1, bounds: display)
    let staleSurface = VisibleSurface(id: 2, bounds: builtIn)
    let menuBar = VisibleSurface(id: 3, bounds: CGRect(x: display.minX, y: display.minY, width: display.width, height: 32))
    precondition(settledFullScreenSurfaceID([restoredSurface, menuBar], on: display, allDisplays: surfaces, allowing: []) == restoredSurface.id)
    precondition(settledFullScreenSurfaceID([restoredSurface, staleSurface], on: display, allDisplays: surfaces, allowing: []) == nil)
    precondition(settledFullScreenSurfaceID([restoredSurface], on: display, allDisplays: surfaces, allowing: [restoredSurface.id]) == nil)
    precondition(settledFullScreenSurfaceID([restoredSurface, staleSurface], on: display, allDisplays: surfaces, allowing: [staleSurface.id]) == restoredSurface.id)
    print("full-screen validation rejects a leftover source surface")
    let a = WindowKey(bundle: "test.a", title: "Unresolved")
    let b = WindowKey(bundle: "test.b", title: "Restored")
    let first = SavedWindow(key: a, panel: "FlipGo-D1", kind: .ordinary, relativeFrame: display)
    let wrong = SavedWindow(key: a, panel: "FlipGo-D2", kind: .ordinary, relativeFrame: display)
    let second = SavedWindow(key: b, panel: "FlipGo-D2", kind: .ordinary, relativeFrame: display)
    var baseline = SavedLayout()
    baseline.record(a, first)
    baseline.record(b, second)
    baseline.disconnected()
    func reopened(_ snapshot: SavedLayout) throws -> SavedLayout {
        try JSONDecoder().decode(SavedLayout.self, from: JSONEncoder().encode(snapshot))
    }
    let duringRecovery = try reopened(baseline)
    precondition(duringRecovery.pendingRestore && duringRecovery.windows[a] == first)
    baseline.finishedRestoring(unresolved: [a])
    baseline = try reopened(baseline)
    precondition(!baseline.pendingRestore)
    baseline.record(a, nil)
    baseline.record(a, wrong)
    baseline.record(b, nil)
    precondition(baseline.windows[a] == first && baseline.windows[b] == nil)
    baseline.record(a, first, confirmedAtBaseline: true)
    baseline.record(a, wrong)
    precondition(baseline.windows[a] == wrong && baseline.protectedKeys.isEmpty)
    print("unresolved layout survives an unrelated update and restart")
    exit(0)
}

if args.contains("--check-accessibility") {
    let trusted = AXIsProcessTrusted()
    print(trusted ? "TRUSTED" : "NOT_TRUSTED")
    fflush(stdout)
    exit(trusted ? 0 : 2)
}

do {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
} catch {
    log("could not create layout directory: \(error.localizedDescription)")
    exit(1)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
private let observer = LayoutObserver()
DispatchQueue.main.async {
    if AXIsProcessTrusted() {
        observer.start()
    } else {
        log("NOT_TRUSTED: grant Accessibility to the Layout Events app, then relaunch it")
        app.terminate(nil)
    }
}
app.run()
