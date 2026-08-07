@MainActor private var lastKnownNativeFocusedWindowId: UInt32? = nil

/// The data should flow (from nativeFocused to focused) and
///                      (from nativeFocused to lastKnownNativeFocusedWindowId)
/// Alternative names: takeFocusFromMacOs, syncFocusFromMacOs
@MainActor func updateFocusCache(_ nativeFocused: Window?) {
    if nativeFocused?.parent is MacosPopupWindowsContainer {
        return
    }
    if nativeFocused?.windowId != lastKnownNativeFocusedWindowId {
        _ = nativeFocused?.focusWindow()
        // Mark this native id as "seen", EXCEPT a just-selected background native tab (issue #68): it is still parked
        // (it has no workspace) so focusWindow() can't adopt it yet, and leaving the cache stale ONLY for that case
        // makes the next refresh retry once normalizeNativeTabs() has re-tiled it. Every OTHER un-adoptable native
        // focus (a minimized window, a window of a hidden app, a window on a workspace assigned to another monitor)
        // must advance the cache, otherwise every refresh re-attempts setFocus and bounces logical focus back to it.
        if nativeFocused?.isParkedNativeTab != true {
            lastKnownNativeFocusedWindowId = nativeFocused?.windowId
        }
    }
    nativeFocused?.macAppUnsafe.lastNativeFocusedWindowId = nativeFocused?.windowId
}
