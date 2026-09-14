import AppKit
import Common

/// A detected macOS native window tab group (issue #68). `memberIds` are all windows of the group;
/// `mainMemberId` is the front tab (the one that exposes the tab bar / is `kAXMain`).
struct NativeTabCluster: Sendable {
    let memberIds: [UInt32]
    let mainMemberId: UInt32?
}

/// Result of scanning one app for native tab groups. `appHasTabBar` is true when ANY window of the app exposes a
/// multi-tab bar — i.e. a tab group still exists even if no cluster formed this pass (a transient title-label flicker).
/// It distinguishes "the group is still there, a member just didn't match" from "the group is gone (tab closed)".
struct NativeTabDetection: Sendable {
    let clusters: [NativeTabCluster]
    let appHasTabBar: Bool
}

/// How well a window's title corresponds to a tab-bar label, or `nil` for no match. Only the front tab exposes the tab
/// bar, and a tab button's label is frequently a decorated form of the member window's title rather than equal to it —
/// e.g. Sequel Ace titles its windows "(MySQL 8.0.46) host/db/db" while the tab label is just "host/db/db" (label is a
/// suffix), and TextEdit shows "Untitled — Edited" for the tab "Untitled" (label is a prefix). We deliberately match
/// ONLY at the start or end of the title (never the middle) to avoid grabbing unrelated windows, and rank exact >
/// suffix > prefix so the most specific window wins when several could match. Empty labels never match.
func tabLabelMatchScore(windowTitle: String, tabLabel: String) -> Int? {
    if tabLabel.isEmpty { return nil }
    if windowTitle == tabLabel { return 3 }
    if windowTitle.hasSuffix(tabLabel) { return 2 }
    if windowTitle.hasPrefix(tabLabel) { return 1 }
    return nil
}

// A native tab bar lives in the window's TITLE BAR — a shallow child of the AXWindow — never inside the (potentially
// enormous) content subtree. `nativeTabButtons` therefore searches BREADTH-first and stops at the first AXTabGroup,
// reading only that group's own buttons. This matters a lot: the scan runs for candidate windows on every refresh, and
// refreshes fire on every AX notification (including the flood during a window drag). A blind depth-first walk costs up
// to thousands of AX IPC round-trips per window; breadth-first with an early exit costs a few dozen in the common case,
// and the node budgets cap the worst case. See https://github.com/nikitabobko/AeroSpace/issues/68
private let nativeTabBarMaxDepth = 4 // headroom over the observed title-bar depth (1-2)
private let nativeTabBarNodeBudget = 400
private let nativeTabGroupMaxDepth = 3
private let nativeTabGroupNodeBudget = 200

/// The `AXTabButton` elements of `window`'s macOS native tab bar, in bar order, duplicates kept: two tabs can carry the
/// same title (e.g. two "Untitled") and collapsing them would hide that the bar has >= 2 tabs. Empty when there is no
/// tab bar. Must run on the app's AX thread.
private func nativeTabButtons(ofWindow window: AXUIElement, _ job: RunLoopJob) throws -> [AXUIElement] {
    var queue: [(el: AXUIElement, depth: Int)] = [(window, 0)]
    var looseButtons: [AXUIElement] = [] // fallback for apps that expose buttons without an enclosing AXTabGroup
    var visited = 0
    while !queue.isEmpty {
        try job.checkCancellation()
        let (el, depth) = queue.removeFirst()
        for child in el.get(Ax.childrenAttr) ?? [] {
            visited += 1
            if visited > nativeTabBarNodeBudget { return looseButtons }
            // Read the role first (always present, one IPC) and only pay for the subrole on button-ish elements.
            let role = child.get(Ax.roleAttr)
            if role == "AXTabGroup" {
                // The authoritative container — but an app can also expose an in-content NSTabView (a preferences
                // pane) as AXTabGroup, so only accept one that actually holds AXTabButtons; otherwise keep searching.
                let buttons = try nativeTabButtons(insideTabGroup: child, job)
                if !buttons.isEmpty { return buttons }
                continue
            }
            if role == "AXRadioButton" || role == "AXButton" {
                if child.get(Ax.subroleAttr) == "AXTabButton" { looseButtons.append(child); continue } // buttons have no interesting children
            }
            if depth + 1 < nativeTabBarMaxDepth { queue.append((child, depth + 1)) }
        }
    }
    return looseButtons
}

/// The tab buttons of an already-located `AXTabGroup`. They are normally its direct children, but a level or two of
/// wrapper (scroll area / group) is tolerated.
private func nativeTabButtons(insideTabGroup group: AXUIElement, _ job: RunLoopJob) throws -> [AXUIElement] {
    var queue: [(el: AXUIElement, depth: Int)] = [(group, 0)]
    var buttons: [AXUIElement] = []
    var visited = 0
    while !queue.isEmpty {
        try job.checkCancellation()
        let (el, depth) = queue.removeFirst()
        for child in el.get(Ax.childrenAttr) ?? [] {
            visited += 1
            if visited > nativeTabGroupNodeBudget { return buttons }
            if child.get(Ax.subroleAttr) == "AXTabButton" { buttons.append(child); continue }
            if depth + 1 < nativeTabGroupMaxDepth { queue.append((child, depth + 1)) }
        }
    }
    return buttons
}

/// Memoizes the (expensive) tab-bar scan of one app. `signature` captures everything the scan's result depends on —
/// which windows exist, which of them are hidden, and their titles — so the very common refresh that changes none of
/// them reuses the previous scan instead of re-walking AX. Any change self-heals on the next refresh.
private struct NativeTabScanCache {
    var signature: String = ""
    var tabBarById: [UInt32: [String]] = [:]
}

/// Pure (AX-free, unit-testable) core of tab-group detection: given each window's title, for the front tabs the list of
/// tab-button labels they expose (one per tab, duplicates kept), and `freshIds` (windows visible in the app's fresh
/// window read), group the members of each tab group. A non-front member must be HIDDEN (not in `freshIds`) — that is
/// what distinguishes a real background tab from a separate, visible same-title window. Each tab label occurrence is
/// assigned to a distinct best-matching window, so a group never has more windows than tabs and duplicate labels still
/// map to separate windows.
func nativeTabClusters(titleById: [UInt32: String], tabBarById: [UInt32: [String]], freshIds: Set<UInt32>) -> [NativeTabCluster] {
    var clusters: [NativeTabCluster] = []
    var claimed = Set<UInt32>()
    for frontId in tabBarById.keys.sorted() where !claimed.contains(frontId) {
        guard let labels = tabBarById[frontId] else { continue }
        var members: [UInt32] = []
        var used = claimed
        for label in labels.sorted() {
            let best = titleById.keys
                // Candidates: this front tab itself, or a non-front window that is HIDDEN (not in the fresh read) — a
                // real background tab. This excludes separate visible windows that merely share a title (terminals), and
                // never lets one group's bar claim another group's front tab.
                .filter { !used.contains($0) && ($0 == frontId || (tabBarById[$0] == nil && !freshIds.contains($0))) }
                .compactMap { id in tabLabelMatchScore(windowTitle: titleById[id] ?? "", tabLabel: label).map { (id: id, score: $0) } }
                // highest score wins; ties broken by the shorter (more specific) title, then by id for determinism
                .max { a, b in
                    if a.score != b.score { return a.score < b.score }
                    let la = titleById[a.id]?.count ?? 0, lb = titleById[b.id]?.count ?? 0
                    return la != lb ? la > lb : a.id > b.id
                }
            if let best { members.append(best.id); used.insert(best.id) }
        }
        if !members.contains(frontId) { members.append(frontId) }
        if members.count < 2 { continue }
        for m in members { claimed.insert(m) }
        clusters.append(NativeTabCluster(memberIds: members, mainMemberId: frontId))
    }
    return clusters
}

// Potential alternative implementation
// https://github.com/swiftlang/swift-evolution/blob/main/proposals/0392-custom-actor-executors.md
// (only available since macOS 14)
final class MacApp: AbstractApp {
    /*conforms*/ let pid: Int32
    /*conforms*/ let rawAppBundleId: String?
    let appId: KnownBundleId?
    let nsApp: NSRunningApplication
    private let axApp: ThreadGuardedValue<AXUIElement>
    private let appAxSubscriptions: ThreadGuardedValue<[AxSubscription]> // keep subscriptions in memory
    private let windows: ThreadGuardedValue<[UInt32: AxWindow]> = .init([:])
    private let nativeTabScanCache: ThreadGuardedValue<NativeTabScanCache> = .init(NativeTabScanCache())
    private var windowsCount = 0
    var lastNativeFocusedWindowId: UInt32? = nil
    private var thread: Thread?
    private var setFrameJobs: [UInt32: RunLoopJob] = [:]
    @MainActor private static var focusJob: RunLoopJob? = nil

    /*conforms*/ var name: String? { nsApp.localizedName }
    /*conforms*/ var execPath: String? { nsApp.executableURL?.path }
    /*conforms*/ var bundlePath: String? { nsApp.bundleURL?.path }

    // todo think if it's possible to integrate this global mutable state to https://github.com/nikitabobko/AeroSpace/issues/1215
    //      and make deinitialization automatic in deinit
    @MainActor static var allAppsMap: [pid_t: MacApp] = [:]
    @MainActor private static var wipPids: [pid_t: AwaitableOneTimeBroadcastLatch] = [:]

    private init(
        _ nsApp: NSRunningApplication,
        _ axApp: AXUIElement,
        _ axSubscriptions: [AxSubscription],
        _ thread: Thread,
    ) {
        self.nsApp = nsApp
        self.axApp = .init(axApp)
        self.pid = nsApp.processIdentifier
        self.rawAppBundleId = nsApp.bundleIdentifier
        self.appId = nsApp.bundleIdentifier.flatMap { KnownBundleId.init(rawValue: $0) }
        assert(!axSubscriptions.isEmpty)
        self.appAxSubscriptions = .init(axSubscriptions)
        self.thread = thread
    }

    @MainActor
    @discardableResult
    static func getOrRegister(_ nsApp: NSRunningApplication) async throws -> MacApp? {
        // Don't perceive any of the lock screen windows as real windows
        // Otherwise, false positive ax notifications might trigger that lead to gcWindows
        if nsApp.bundleIdentifier == lockScreenAppBundleId { return nil }
        let pid = nsApp.processIdentifier
        // AX requests crash if you send them to yourself
        if pid == myPid { return nil }

        if let existing = allAppsMap[pid] { return existing }
        try checkCancellation()
        if let wip = wipPids[pid] {
            try await wip.await()
            return allAppsMap[pid]
        }
        let wip = AwaitableOneTimeBroadcastLatch()
        wipPids[pid] = wip

        let thread = Thread {
            $axTaskLocalAppThreadToken.withValue(AxAppThreadToken(pid: pid, idForDebug: nsApp.idForDebug)) {
                let axApp = AXUIElementCreateApplication(nsApp.processIdentifier)
                let handlers: HandlerToNotifKeyMapping = unsafe [
                    (refreshObs, [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification]),
                ]
                let job = RunLoopJob(.cancellable)
                let subscriptions = (try? unsafe AxSubscription.bulkSubscribe(nsApp, axApp, job, handlers)) ?? []
                let isGood = !subscriptions.isEmpty
                let app = isGood ? MacApp(nsApp, axApp, subscriptions, Thread.current) : nil

                let appAxSubscriptionsThreadGuarded = app?.appAxSubscriptions
                let windowsThreadGuarded = app?.windows
                let nativeTabScanCacheThreadGuarded = app?.nativeTabScanCache
                let axAppThreadGuarded = app?.axApp

                Task.startUnstructured { @MainActor in
                    allAppsMap[pid] = app
                    wipPids[pid] = nil
                    await wip.signalToAll()
                }
                if isGood {
                    CFRunLoopRun()

                    // Destroy AX objects in reverse order of their creation
                    appAxSubscriptionsThreadGuarded?.destroy()
                    nativeTabScanCacheThreadGuarded?.destroy()
                    windowsThreadGuarded?.destroy()
                    axAppThreadGuarded?.destroy()
                }
            }
        }
        thread.name = "AxAppThread \(nsApp.idForDebug)"
        thread.start()

        try await wip.await()
        return allAppsMap[pid]
    }

    func closeAndUnregisterAxWindow(_ windowId: UInt32) {
        if serverArgs.isReadOnly { return }
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        _ = withWindowAsync(windowId, .cancellable) { [windows] window, job in
            guard let closeButton = window.get(Ax.closeButtonAttr) else { return }
            if AXUIElementPerformAction(closeButton.cast, kAXPressAction as CFString) == .success {
                windows.threadGuarded.removeValue(forKey: windowId)
            }
        }
    }

    func getAxSize(_ windowId: UInt32, _ cm: CancellationMode) async throws -> CGSize? {
        try await withWindow(windowId, cm) { window, job in
            window.get(Ax.sizeAttr)
        }
    }

    // todo merge together with detectNewWindows
    func getFocusedWindow(_ cm: CancellationMode) async throws -> Window? {
        let windowId = try await thread?.runInLoop(cm) { [nsApp, axApp, windows] job in
            try axApp.threadGuarded.get(Ax.focusedWindowAttr)
                .flatMap { try windows.threadGuarded.getOrRegisterAxWindow(windowId: $0.windowId, $0.ax.cast, nsApp, job) }?
                .windowId
        }
        guard let windowId else { return nil }
        if MacWindow.allWindowsMap[windowId] == nil {
            // Focus can discover a replacement window before the complete refresh removes its predecessor
            // (e.g. Chrome's profile picker). Commands and activation events may lay out that intermediate tree,
            // giving the new window only half the workspace. Refresh this app before registering the new tile.
            // Reuse the normal liveness check: absence from AXWindows alone does NOT mean a native tab is dead.
            let aliveWindowIds = try await refreshAndGetAliveWindowIds(
                frontmostAppBundleId: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
            ).toSet()
            for window in MacWindow.allWindows where window.macApp === self && !aliveWindowIds.contains(window.windowId) {
                // The caller is about to adopt the native focus. Don't activate an old layout neighbor meanwhile.
                window.garbageCollect(skipClosedWindowsCache: false, restoreFocus: false)
            }
            guard aliveWindowIds.contains(windowId) else { return nil }
        }
        return try await MacWindow.getOrRegister(windowId: windowId, macApp: self)
    }

    @MainActor func nativeFocus(_ windowId: UInt32) {
        if serverArgs.isReadOnly { return }
        MacApp.focusJob?.cancel()
        // Performance optimization. If possible avoid doing AX requests
        // (important for apps which are slow at responding even such basic AX requests. E.g. Godot)
        // Beware of the macOS bug: https://github.com/nikitabobko/AeroSpace/issues/101
        if (!NSScreen.screensHaveSeparateSpaces || monitorInfos.count == 1) &&
            (lastNativeFocusedWindowId == windowId || windowsCount == 1)
        {
            nsApp.activate(options: .activateIgnoringOtherApps)
        } else {
            MacApp.focusJob = withWindowAsync(windowId, .cancellable) { [nsApp] window, job in
                // Raise firstly to make sure that by the time we activate the app, the window would be already on top
                window.set(Ax.isMainAttr, true)
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                nsApp.activate(options: .activateIgnoringOtherApps)
            }
        }
    }

    func setAxFrame(_ windowId: UInt32, _ topLeft: CGPoint?, _ size: CGSize?) {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        setFrameJobs[windowId] = withWindowAsync(windowId, .cancellable) { [axApp] window, job in
            // Skip the whole write chain when the window is already where we're about to put it. layoutWorkspaces()
            // re-applies the layout on EVERY session (a plain `focus left` included) plus once more in the scheduled
            // complete refresh, so in steady state nearly every setAxFrame is a rewrite of identical geometry. Writes
            // are the expensive half of AX: each one triggers layout work inside the target app and emits
            // kAXMovedNotification, which schedules yet another refresh.
            //
            // This checks the LIVE frame (same reasoning as hideInCorner's guard), never a remembered one, so a window
            // that its own app moved is still corrected. The tolerance only absorbs fractional-coordinate rounding
            // (layout math produces halves, apps report integral frames); real divergence — including terminals
            // snapping the size we set to their cell grid — is far larger and keeps being rewritten as before.
            let tolerance: CGFloat = 1.5
            func alreadyApplied() -> Bool {
                if let topLeft {
                    guard let current = window.get(Ax.topLeftCornerAttr),
                          abs(current.x - topLeft.x) < tolerance, abs(current.y - topLeft.y) < tolerance else { return false }
                }
                if let size {
                    guard let current = window.get(Ax.sizeAttr),
                          abs(current.width - size.width) < tolerance, abs(current.height - size.height) < tolerance else { return false }
                }
                return true
            }
            if alreadyApplied() { return }
            try job.checkCancellation()
            try disableAnimations(app: axApp.threadGuarded, job) {
                try setFrame(window, topLeft, size, job)
            }
        }
    }

    func setAxFrameForTermination(_ windowId: UInt32, _ topLeft: CGPoint?, _ size: CGSize?) {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        let semaphore = DispatchSemaphore(value: 0)
        let job = withWindowAsync(windowId, .nonCancellable) { [axApp] window, job in
            try? disableAnimations(app: axApp.threadGuarded, job) {
                try setFrame(window, topLeft, size, job)
            }
            semaphore.signal()
        }
        switch job.isCancelled {
            case true: return
            case false: semaphore.wait()
        }
    }

    func getAxWindowsCount(_ cm: CancellationMode) async throws -> Int? {
        try await thread?.runInLoop(cm) { [axApp] job in
            axApp.threadGuarded.get(Ax.windowsAttr)?.count
        }
    }

    func getAxRect(_ windowId: UInt32, _ cm: CancellationMode) async throws -> Rect? {
        try await withWindow(windowId, cm) { window, job in
            try AppBundle.getAxRect(window: window, job: job)
        }
    }

    func getAxRectForTermination(_ windowId: UInt32) -> Rect? {
        let future = CompletableFuture<Rect?>()
        let job = withWindowAsync(windowId, .nonCancellable) { window, job in
            future.complete(try AppBundle.getAxRect(window: window, job: job))
        }
        return switch job.isCancelled {
            case true: nil
            case false: future.blockingGet()
        }
    }

    func isWindowHeuristic(_ windowId: UInt32, _ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> Bool {
        return try await withWindow(windowId, cm) { [nsApp, axApp, appId] window, job in
            window.isWindowHeuristic(axApp: axApp.threadGuarded, appId, nsApp.activationPolicy, windowLevel)
        } == true
    }

    func getAxUiElementWindowType(_ windowId: UInt32, _ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> AxUiElementWindowType {
        return try await withWindow(windowId, cm) { [nsApp, axApp, appId] window, job in
            window.getWindowType(axApp: axApp.threadGuarded, appId, nsApp.activationPolicy, windowLevel)
        } ?? .window
    }

    func isDialogHeuristic(_ windowId: UInt32, _ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> Bool {
        try await withWindow(windowId, cm) { [appId] window, job in
            window.isDialogHeuristic(appId, windowLevel)
        } == true
    }

    func setNativeFullscreen(_ windowId: UInt32, _ value: Bool) {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        setFrameJobs[windowId] = withWindowAsync(windowId, .cancellable) { window, job in
            window.set(Ax.isFullscreenAttr, value)
        }
    }

    func setNativeMinimized(_ windowId: UInt32, _ value: Bool) {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        setFrameJobs[windowId] = withWindowAsync(windowId, .cancellable) { window, job in
            window.set(Ax.minimizedAttr, value)
        }
    }

    func dumpWindowAxInfo(windowId: UInt32, _ cm: CancellationMode) async throws -> [String: Json] {
        try await withWindow(windowId, cm) { window, job in
            dumpAxRecursive(window, .window)
        } ?? [:]
    }

    func dumpAppAxInfo(_ cm: CancellationMode) async throws -> [String: Json] {
        try await thread?.runInLoop(cm) { [axApp] job in
            dumpAxRecursive(axApp.threadGuarded, .app)
        } ?? [:]
    }

    // Read-only probe for macOS native tabs (https://github.com/nikitabobko/AeroSpace/issues/68).
    // Surfaces the raw AX signals needed to validate tab-group detection. It changes no behavior.
    func dumpTabGroupProbe(windowId: UInt32, _ cm: CancellationMode) async throws -> [String: Json] {
        try await thread?.runInLoop(cm) { [axApp, windows] (job) -> [String: Json] in
            let frameTolerancePx: CGFloat = 10

            func rectString(_ rect: Rect?) -> Json {
                guard let rect else { return .null }
                return .string("x:\(Int(rect.topLeftX)) y:\(Int(rect.topLeftY)) w:\(Int(rect.width)) h:\(Int(rect.height))")
            }
            func describe(_ id: UInt32, _ ax: AXUIElement) throws -> (rect: Rect?, json: Json) {
                try job.checkCancellation()
                let rect = try AppBundle.getAxRect(window: ax, job: job)
                return (rect, .dict([
                    "windowId": .int(id),
                    "rect": rectString(rect),
                    "subrole": .stringOrNull(ax.get(Ax.subroleAttr)),
                    "role": .stringOrNull(ax.get(Ax.roleAttr)),
                    "isMain": ax.get(Ax.isMainAttr).map(Json.bool) ?? .null,
                    "isFocused": ax.get(Ax.isFocused).map(Json.bool) ?? .null,
                    "title": .stringOrNull(ax.get(Ax.titleAttr)),
                ]))
            }
            func sameFrame(_ a: Rect?, _ b: Rect?) -> Bool {
                guard let a, let b else { return false }
                return abs(a.topLeftX - b.topLeftX) <= frameTolerancePx
                    && abs(a.topLeftY - b.topLeftY) <= frameTolerancePx
                    && abs(a.width - b.width) <= frameTolerancePx
                    && abs(a.height - b.height) <= frameTolerancePx
            }

            // 1. Fresh read of the app's kAXWindowsAttribute (what a refresh sees right now).
            let freshList = axApp.threadGuarded.get(Ax.windowsAttr) ?? []
            var freshRects: [UInt32: Rect] = [:]
            var freshJson: [Json] = []
            for (id, ax) in freshList {
                let (rect, json) = try describe(id, ax)
                if let rect { freshRects[id] = rect }
                freshJson.append(json)
            }

            // 2. Long-lived AX refs AeroSpace already tracks (stay valid even if dropped from a fresh read).
            var trackedRects: [UInt32: Rect] = [:]
            var trackedJson: [Json] = []
            for (id, axWindow) in windows.threadGuarded {
                let (rect, json) = try describe(id, axWindow.ax)
                if let rect { trackedRects[id] = rect }
                trackedJson.append(json)
            }

            let freshIds = Set(freshList.map { $0.windowId })
            let trackedIds = Set(windows.threadGuarded.keys)

            // 3. This window's rect (prefer the long-lived tracked ref).
            let thisAx = windows.threadGuarded[windowId]?.ax ?? freshList.first { $0.windowId == windowId }?.ax
            let thisRect: Rect? = trackedRects[windowId] ?? freshRects[windowId]
                ?? thisAx.flatMap { try? AppBundle.getAxRect(window: $0, job: job) }

            // 4. Same-frame siblings = candidate tab-group members.
            var allRects: [UInt32: Rect] = trackedRects
            for (id, rect) in freshRects where allRects[id] == nil { allRects[id] = rect }
            let siblings = allRects.keys
                .filter { $0 != windowId && sameFrame(allRects[$0], thisRect) }
                .sorted()

            // 5. Best-effort tab-bar walk: find AXTabButton / AXTabGroup under this window.
            var tabButtons: [Json] = []
            var tabGroupFound = false
            var visited = 0
            func walk(_ el: AXUIElement, _ depth: Int) throws {
                if depth > 5 || visited > 2000 { return }
                try job.checkCancellation()
                for child in el.get(Ax.childrenAttr) ?? [] {
                    visited += 1
                    if visited > 2000 { return }
                    let role = child.get(Ax.roleAttr)
                    let subrole = child.get(Ax.subroleAttr)
                    if role == "AXTabGroup" { tabGroupFound = true }
                    if subrole == "AXTabButton" {
                        tabButtons.append(.dict([
                            "title": .stringOrNull(child.get(Ax.titleAttr)),
                            "role": .stringOrNull(role),
                            "subrole": .stringOrNull(subrole),
                        ]))
                    }
                    try walk(child, depth + 1)
                }
            }
            if let thisAx { try walk(thisAx, 0) }

            return [
                "note": .string("Read-only native-tabs probe (issue #68). Use 'Window > Merge All Windows', focus a tab, then compare frames and the fresh-vs-tracked window sets."),
                "frameTolerancePx": .int(Int(frameTolerancePx)),
                "thisWindowId": .int(windowId),
                "thisWindowRect": rectString(thisRect),
                "focusedWindowId": axApp.threadGuarded.get(Ax.focusedWindowAttr).map { Json.int($0.windowId) } ?? .null,
                "freshAxWindowsRead": .array(freshJson),
                "trackedWindows": .array(trackedJson),
                "windowIdsOnlyInTracked": .array(trackedIds.subtracting(freshIds).sorted().map { Json.int($0) }),
                "windowIdsOnlyInFresh": .array(freshIds.subtracting(trackedIds).sorted().map { Json.int($0) }),
                "sameFrameSiblingWindowIds": .array(siblings.map { Json.int($0) }),
                "tabBar": .dict([
                    "axTabGroupFound": .bool(tabGroupFound),
                    "tabButtonCount": .int(tabButtons.count),
                    "tabButtons": .array(tabButtons),
                ]),
            ]
        } ?? [:]
    }

    // Detect macOS native tab groups (issue #68) among this app's windows.
    //
    // Only the FRONT tab of a "Merge All Windows" group exposes the tab bar through AX; background tabs do not. And
    // frame-equality (Amethyst's classic heuristic) is destroyed the moment AeroSpace tiles the tabs to different
    // frames. The one cross-window link that survives both facts is the tab bar's roster: the front tab's bar contains
    // one AXTabButton per tab, whose title equals each member window's title. So we find each window that exposes a
    // multi-tab bar (the front tab) and match the group's members by window title.
    //
    // Stateless (recomputed every refresh, so it tolerates macOS reassigning tab window ids). Title matching can miss a
    // member whose title momentarily differs from its tab label (e.g. unsaved "— Edited" suffix, animated titles); that
    // only fails safe toward tiling, never toward hiding a real window.
    func detectNativeTabGroups(_ cm: CancellationMode) async throws -> NativeTabDetection {
        try await thread?.runInLoop(cm) { [windows, axApp, nativeTabScanCache] (job) -> NativeTabDetection in
            let all = windows.threadGuarded
            if all.count < 2 { return NativeTabDetection(clusters: [], appHasTabBar: false) } // no possible group
            // A real background tab is HIDDEN: it is absent from the app's fresh kAXWindowsAttribute read (which returns
            // only visible windows). A separate standalone window — even one with an identical title (terminals reuse
            // the shell path) — IS in the fresh read. So only the front tab and not-in-fresh windows may be group members.
            let freshIds = Set((axApp.threadGuarded.get(Ax.windowsAttr) ?? []).map { $0.windowId })
            let hasHiddenWindow = all.keys.contains { !freshIds.contains($0) }
            // FAST PATH, and the reason scanning is affordable at all: with every window visible there is no candidate
            // background tab, so no cluster can form AND no parked tab of this app can still be one (a group always has
            // >= 1 hidden member). Skip the AX walk entirely — this is the case for nearly every app on nearly every
            // refresh, and it is also what makes un-merge release the parked tab immediately.
            if !hasHiddenWindow {
                nativeTabScanCache.threadGuarded = NativeTabScanCache()
                return NativeTabDetection(clusters: [], appHasTabBar: false)
            }

            var titleById: [UInt32: String] = [:]
            for (id, w) in all {
                try job.checkCancellation()
                titleById[id] = w.ax.get(Ax.titleAttr) ?? ""
            }
            let signature = all.keys.sorted()
                .map { "\($0)|\(freshIds.contains($0) ? 1 : 0)|\(titleById[$0] ?? "")" }
                .joined(separator: "\u{1}")

            var tabBarById: [UInt32: [String]] // only windows that expose a multi-tab bar (the front tabs)
            if nativeTabScanCache.threadGuarded.signature == signature {
                tabBarById = nativeTabScanCache.threadGuarded.tabBarById
            } else {
                tabBarById = [:]
                // Only a VISIBLE window can be the front tab that exposes the bar — background tabs never do — so
                // walking the hidden ones would be pure waste.
                for id in all.keys.sorted() where freshIds.contains(id) {
                    try job.checkCancellation()
                    guard let ax = all[id]?.ax else { continue }
                    let labels = try nativeTabButtons(ofWindow: ax, job).compactMap { $0.get(Ax.titleAttr) }
                    if labels.count >= 2 { tabBarById[id] = labels }
                }
                nativeTabScanCache.threadGuarded = NativeTabScanCache(signature: signature, tabBarById: tabBarById)
            }
            return NativeTabDetection(
                clusters: nativeTabClusters(titleById: titleById, tabBarById: tabBarById, freshIds: freshIds),
                appHasTabBar: !tabBarById.isEmpty,
            )
        } ?? NativeTabDetection(clusters: [], appHasTabBar: false)
    }

    // Does this window expose a native multi-tab bar (>= 2 AXTabButtons)? Used at registration to recognize a brand-new
    // tab so it can be parked immediately instead of flashing as its own tile (issue #68). Short-circuits at 2.
    func hasNativeTabBar(_ windowId: UInt32, _ cm: CancellationMode) async throws -> Bool {
        try await withWindow(windowId, cm) { window, job in
            try nativeTabButtons(ofWindow: window, job).count >= 2
        } ?? false
    }

    // Switch the app's visible tab to `windowId` by pressing its tab button. This is the only reliable way to select a
    // background tab via AX (raising the window doesn't switch tabs). The tab bar lives on whichever window is currently
    // the front tab, so we search for an AXTabButton whose label matches the target's title.
    // Returns whether a matching button was pressed.
    func selectTab(_ windowId: UInt32, _ cm: CancellationMode) async -> Bool {
        if serverArgs.isReadOnly { return false }
        return (try? await thread?.runInLoop(cm) { [windows, axApp] (job) -> Bool in
            let all = windows.threadGuarded
            guard let target = all[windowId] else { return false }
            let targetTitle = target.ax.get(Ax.titleAttr) ?? ""
            // A front tab is by definition visible, and only a front tab exposes a bar, so only visible windows are
            // worth walking.
            let freshIds = Set((axApp.threadGuarded.get(Ax.windowsAttr) ?? []).map { $0.windowId })
            // Press the BEST-matching tab button, not the first: with prefix/suffix labels (e.g. "Untitled" vs
            // "Untitled 2") the first match can be the wrong tab. Mirror nativeTabClusters' scoring.
            var best: (button: AXUIElement, score: Int)?
            for id in all.keys.sorted() where freshIds.contains(id) {
                try job.checkCancellation()
                guard let ax = all[id]?.ax else { continue }
                for button in try nativeTabButtons(ofWindow: ax, job) {
                    guard let label = button.get(Ax.titleAttr),
                          let score = tabLabelMatchScore(windowTitle: targetTitle, tabLabel: label),
                          score > (best?.score ?? Int.min) else { continue }
                    best = (button, score)
                }
            }
            guard let best else { return false }
            return AXUIElementPerformAction(best.button, kAXPressAction as CFString) == .success
        }) ?? false
    }

    func getAxTitle(_ windowId: UInt32, _ cm: CancellationMode) async throws -> String? {
        try await withWindow(windowId, cm) { window, job in
            window.get(Ax.titleAttr)
        }
    }

    func isMacosNativeFullscreen(_ windowId: UInt32, _ cm: CancellationMode) async throws -> Bool? {
        try await withWindow(windowId, cm) { window, job in
            window.get(Ax.isFullscreenAttr)
        }
    }

    func isMacosNativeMinimized(_ windowId: UInt32, _ cm: CancellationMode) async throws -> Bool? {
        try await withWindow(windowId, cm) { window, job in
            window.get(Ax.minimizedAttr)
        }
    }

    @MainActor
    static func refreshAllAndGetAliveWindowIds(frontmostAppBundleId: String?) async throws -> [MacApp: [UInt32]] {
        for (_, app) in MacApp.allAppsMap { // gc dead apps
            try checkCancellation()
            if app.nsApp.isTerminated {
                await app.destroy()
            }
        }
        return try await withThrowingTaskGroup(of: (pid_t, [UInt32]).self, returning: [MacApp: [UInt32]].self) { group in
            func refreshTheApp(_ nsApp: NSRunningApplication) {
                group.addTask { @Sendable @MainActor in
                    guard let app = try await MacApp.getOrRegister(nsApp) else { return (nsApp.processIdentifier, []) }
                    return (nsApp.processIdentifier, try await app.refreshAndGetAliveWindowIds(frontmostAppBundleId: frontmostAppBundleId))
                }
            }
            // Register new apps
            for nsApp in NSWorkspace.shared.runningApplications {
                try checkCancellation()
                if nsApp.activationPolicy == .regular {
                    refreshTheApp(nsApp)
                }
            }
            for (_, app) in MacApp.allAppsMap {
                try checkCancellation()
                // "About this Mac" window, TouchID, and a lot of other utility windows
                // We don't monitor them actively as we do for regular apps, but if a window of one of those utility
                // apps got focused it will end up in allAppsMap
                if app.nsApp.activationPolicy != .regular {
                    refreshTheApp(app.nsApp)
                }
            }
            var result: [MacApp: [UInt32]] = [:]
            for try await (pid, windowIds) in group {
                if let app = MacApp.allAppsMap[pid] {
                    result[app] = windowIds
                }
            }
            return result
        }
    }

    private func refreshAndGetAliveWindowIds(frontmostAppBundleId: String?) async throws -> [UInt32] {
        if nsApp.isTerminated {
            await destroy()
            return []
        }
        guard let thread else { return [] }
        let (alive, dead) = try await thread.runInLoop(.cancellable) { [nsApp, windows, axApp] (job) -> ([UInt32], [UInt32]) in
            var alive: [UInt32: AxWindow] = windows.threadGuarded
            var dead = [UInt32: AxWindow]()
            // Second line of defence against lock screen. See the first line of defence: closedWindowsCache
            // Second and third lines of defence are technically needed only to avoid potential flickering
            if frontmostAppBundleId != lockScreenAppBundleId {
                (alive, dead) = try alive.partition {
                    try job.checkCancellation()
                    return $0.value.ax.containingWindowId() != nil
                }
            }

            for (id, window) in axApp.threadGuarded.get(Ax.windowsAttr) ?? [] {
                try job.checkCancellation()
                try alive.getOrRegisterAxWindow(windowId: id, window, nsApp, job)
            }

            windows.threadGuarded = alive
            return (Array(alive.keys), Array(dead.keys))
        }
        windowsCount = alive.count
        for windowId in dead {
            setFrameJobs.removeValue(forKey: windowId)?.cancel()
        }
        return alive
    }

    private func destroy() async {
        _ = await Task.startUnstructured { @MainActor [pid] in _ = MacApp.allAppsMap.removeValue(forKey: pid) }.result
        for (_, job) in setFrameJobs {
            job.cancel()
        }
        setFrameJobs = [:]
        thread?.runInLoopAsync(job: RunLoopJob(.nonCancellable)) { job in CFRunLoopStop(CFRunLoopGetCurrent()) }
        thread = nil // Disallow all future job submissions
    }

    private func withWindow<T>(
        _ windowId: UInt32,
        _ cm: CancellationMode,
        _ body: @Sendable @escaping (AXUIElement, RunLoopJob) throws -> T?,
    ) async throws -> T? {
        try await thread?.runInLoop(cm) { [windows] job in
            guard let window = windows.threadGuarded[windowId] else { return nil }
            return try body(window.ax, job)
        }
    }

    private func withWindowAsync(_ windowId: UInt32, _ cm: CancellationMode, _ body: @Sendable @escaping (AXUIElement, RunLoopJob) throws -> ()) -> RunLoopJob {
        thread?.runInLoopAsync(job: RunLoopJob(cm)) { [windows] job in
            guard let window = windows.threadGuarded[windowId] else { return }
            try? body(window.ax, job)
        } ?? .cancelled
    }
}

private final class AxWindow {
    let windowId: UInt32
    let ax: AXUIElement
    // periphery:ignore
    private let axSubscriptions: [AxSubscription] // keep subscriptions in memory

    private init(windowId: UInt32, _ ax: AXUIElement, _ axSubscriptions: [AxSubscription]) {
        self.windowId = windowId
        self.ax = ax
        assert(!axSubscriptions.isEmpty)
        self.axSubscriptions = axSubscriptions
    }

    static func new(windowId: UInt32, _ ax: AXUIElement, _ nsApp: NSRunningApplication, _ job: RunLoopJob) throws -> AxWindow? {
        let handlers: HandlerToNotifKeyMapping = unsafe [
            (refreshObs, [kAXUIElementDestroyedNotification, kAXWindowDeminiaturizedNotification, kAXWindowMiniaturizedNotification]),
            (movedObs, [kAXMovedNotification]),
            (resizedObs, [kAXResizedNotification]),
        ]
        let subscriptions = try unsafe AxSubscription.bulkSubscribe(nsApp, ax, job, handlers)
        return !subscriptions.isEmpty ? AxWindow(windowId: windowId, ax, subscriptions) : nil
    }
}

extension [UInt32: AxWindow] {
    @discardableResult
    fileprivate mutating func getOrRegisterAxWindow(windowId id: UInt32, _ axWindow: AXUIElement, _ nsApp: NSRunningApplication, _ job: RunLoopJob) throws -> AxWindow? {
        if let existing = self[id] { return existing }
        // Delay new window detection if mouse is down
        // It helps with apps that allow dragging their tabs out to create new windows
        // https://github.com/nikitabobko/AeroSpace/issues/1001
        if isLeftMouseButtonDown { return nil }

        if let window = try AxWindow.new(windowId: id, axWindow, nsApp, job) {
            self[id] = window
            return window
        } else {
            return nil
        }
    }
}

private func getAxRect(window: AXUIElement, job: RunLoopJob) throws -> Rect? {
    guard let topLeftCorner = window.get(Ax.topLeftCornerAttr) else { return nil }
    try job.checkCancellation()
    guard let size = window.get(Ax.sizeAttr) else { return nil }
    return Rect(topLeftX: topLeftCorner.x, topLeftY: topLeftCorner.y, width: size.width, height: size.height)
}

private func setFrame(_ window: AXUIElement, _ topLeft: CGPoint?, _ size: CGSize?, _ job: RunLoopJob) throws {
    // Set size and then the position. The order is important https://github.com/nikitabobko/AeroSpace/issues/143
    //                                                        https://github.com/nikitabobko/AeroSpace/issues/335
    if let size { window.set(Ax.sizeAttr, size) }
    try job.checkCancellation()
    if let topLeft { window.set(Ax.topLeftCornerAttr, topLeft) } else { return }
    try job.checkCancellation()
    if let size { window.set(Ax.sizeAttr, size) }
}

// Some undocumented magic
// References: https://github.com/koekeishiya/yabai/commit/3fe4c77b001e1a4f613c26f01ea68c0f09327f3a
//             https://github.com/rxhanson/Rectangle/pull/285
//
// AXEnhancedUserInterface makes AppKit ANIMATE frame changes, which is why it has to be off while we move a window.
// Turning it back on afterwards is what used to make this expensive: Chromium apps (Arc, Chrome, Electron) read it as
// "a screen reader just attached" and rebuild the accessibility tree for all of their web content, one entry per
// element per tab. Turning it off is cheap; turning it back on is not.
//
// So don't turn it back on. Once it is off, the read below returns false and this becomes a single cheap read forever.
// It stays self-correcting: if something (VoiceOver attaching, the app itself) turns it on again, the next window move
// turns it back off.
//
// The tradeoff is that an app we have moved stays in non-enhanced mode, so an assistive client would get a poorer
// description of it. AeroSpace only ever reads window position, size, title and the window list, none of which needs
// enhanced mode. And the flag is very likely on in the first place *because* AeroSpace is an accessibility client, so
// restoring it mostly restored a cost we caused ourselves.
private func disableAnimations<T>(app: AXUIElement, _ job: RunLoopJob, _ body: () throws -> T) throws -> T {
    if app.get(Ax.enhancedUserInterfaceAttr) == true {
        app.set(Ax.enhancedUserInterfaceAttr, false)
    }
    try job.checkCancellation()
    return try body()
}
