#import <AppKit/AppKit.h>
#import <SDL3/SDL.h>

/* macOS helpers for the SDL3 backend.
 *
 * Scroll-source classifier:
 * SDL3's wheel event doesn't expose `[NSEvent hasPreciseScrollingDeltas]`, and the
 * magnitude-based heuristic in `Window.scrollWheelIndicated` can't reliably tell a
 * classic mouse wheel from a trackpad on macOS — AppKit splits a single wheel click
 * into many momentum-smoothed events, so the per-event delta isn't a stable signal.
 *
 * We install an NSEvent local monitor that runs ahead of SDL's event pump, reads the
 * precision flag verbatim from the NSEvent, and stashes it for the Zig side to query.
 * The handler returns the event unchanged so SDL still sees it. This updates per
 * scroll event, so users who switch between a trackpad and a mouse mid-session get
 * accurate classification on the very next scroll. */

static int g_is_precise = -1;

void dvui_macos_monitor_install(void) {
    static int installed = 0;
    if (installed) return;
    installed = 1;
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskScrollWheel
                                          handler:^NSEvent * _Nullable(NSEvent * _Nonnull event) {
        g_is_precise = [event hasPreciseScrollingDeltas] ? 1 : 0;
        return event;
    }];
}

/* Returns -1 if no scroll event has been seen yet, 0 for classic mouse wheel,
 * 1 for trackpad / Magic Trackpad / Magic Mouse (any precise-deltas source). */
int dvui_macos_monitor_last_scroll_precise(void) {
    return g_is_precise;
}

/* Returns 1 and sets `rgb` to the red, green and blue of the system's accent
 * color in sRGB, each from 0 to 1, or returns 0 if AppKit gives none. */
int dvui_macos_accent(float rgb[3]) {
    if (@available(macOS 10.14, *)) {
        NSColor *accent = [[NSColor controlAccentColor] colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
        if (accent == nil) return 0;
        rgb[0] = (float)accent.redComponent;
        rgb[1] = (float)accent.greenComponent;
        rgb[2] = (float)accent.blueComponent;
        return 1;
    }
    return 0;
}

/* Returns 1 if the user asks for more contrast in the settings of
 * accessibility, else 0. */
int dvui_macos_increase_contrast(void) {
    return [[NSWorkspace sharedWorkspace] accessibilityDisplayShouldIncreaseContrast] ? 1 : 0;
}

/* Calls `changed` on the main thread each time the system's colors, the
 * accent among them, or the options of the display's accessibility change.
 * Installs once: a second call does nothing. */
void dvui_macos_appearance_watch(void (*changed)(void)) {
    static int installed = 0;
    if (installed) return;
    installed = 1;
    NSOperationQueue *main = [NSOperationQueue mainQueue];
    [[NSNotificationCenter defaultCenter] addObserverForName:NSSystemColorsDidChangeNotification
                                                      object:nil
                                                       queue:main
                                                  usingBlock:^(NSNotification *note) {
        (void)note;
        changed();
    }];
    [[[NSWorkspace sharedWorkspace] notificationCenter]
        addObserverForName:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification
                    object:nil
                     queue:main
                usingBlock:^(NSNotification *note) {
        (void)note;
        changed();
    }];
}

/* AppKit draws a 1px separator under the titlebar by default
 * (NSTitlebarSeparatorStyleAutomatic). It's a fixed dark overlay, so it's
 * invisible over light window content but shows as a stark black hairline
 * over dark content/themes, independent of anything dvui paints there. */
void dvui_macos_disable_titlebar_separator(void *nswindow) {
    if (@available(macOS 11.0, *)) {
        ((NSWindow *)nswindow).titlebarSeparatorStyle = NSTitlebarSeparatorStyleNone;
    }
}

