//! This is a file with common implementiations that are used by
//! multiple backends.

const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("../dvui.zig");

/// The desktop's settings portal on Linux, for the system's appearance.
pub const SettingsPortal = @import("settings_portal.zig");

/// On Windows graphical apps have no console, so output goes to nowhere.
/// This functions attached the console manually.
///
/// Related: https://github.com/ziglang/zig/issues/4196
pub fn windowsAttachConsole() !void {
    const winapi = struct {
        extern "kernel32" fn AttachConsole(dwProcessId: std.os.windows.DWORD) std.os.windows.BOOL;
    };

    const ATTACH_PARENT_PROCESS: std.os.windows.DWORD = 0xFFFFFFFF; //DWORD(-1)
    const res = winapi.AttachConsole(ATTACH_PARENT_PROCESS);
    if (res == std.os.windows.BOOL.FALSE) return error.CouldNotAttachConsole;
}

/// Gets the preferred color scheme from the Windows registry
pub fn windowsGetPreferredColorScheme() ?dvui.enums.ColorScheme {
    const val: i32 = @bitCast(windowsRegistryDword(
        "SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
        "AppsUseLightTheme",
    ) orelse return null);
    return if (val > 0) .light else .dark;
}

/// Returns the DWORD `value` of the key `subkey` of HKEY_CURRENT_USER, or null
/// if the key or the value is missing or the value is no DWORD.
fn windowsRegistryDword(comptime subkey: []const u8, comptime value: []const u8) ?u32 {
    const winapi = struct {
        pub extern "advapi32" fn RegGetValueW(
            hkey: std.os.windows.HKEY,
            lpSubKey: std.os.windows.LPCWSTR,
            lpValue: std.os.windows.LPCWSTR,
            dwFlags: std.os.windows.DWORD,
            pdwType: ?*std.os.windows.DWORD,
            pvData: ?*anyopaque,
            pcbData: ?*std.os.windows.DWORD,
        ) callconv(.winapi) std.os.windows.LSTATUS;
    };

    var out: [4]u8 = undefined;
    var len: u32 = 4;
    const res = winapi.RegGetValueW(
        std.os.windows.HKEY_CURRENT_USER,
        std.unicode.utf8ToUtf16LeStringLiteral(subkey),
        std.unicode.utf8ToUtf16LeStringLiteral(value),
        0x10, //advapi32.RRF.RT_REG_DWORD,
        null,
        &out,
        &len,
    );
    if (res != 0) return null;
    return std.mem.littleToNative(u32, @bitCast(out));
}

const windows_user32 = struct {
    const HIGHCONTRASTW = extern struct {
        cbSize: u32,
        dwFlags: u32,
        lpszDefaultScheme: ?[*:0]u16,
    };
    const SPI_GETHIGHCONTRAST: u32 = 0x0042;
    const HCF_HIGHCONTRASTON: u32 = 0x1;

    const HWND = std.os.windows.HWND;
    const WNDPROC = *const fn (hwnd: HWND, msg: u32, wparam: usize, lparam: isize) callconv(.winapi) isize;
    const WNDCLASSEXW = extern struct {
        cbSize: u32,
        style: u32,
        lpfnWndProc: WNDPROC,
        cbClsExtra: i32,
        cbWndExtra: i32,
        hInstance: ?std.os.windows.HINSTANCE,
        hIcon: ?*anyopaque,
        hCursor: ?*anyopaque,
        hbrBackground: ?*anyopaque,
        lpszMenuName: ?[*:0]const u16,
        lpszClassName: [*:0]const u16,
        hIconSm: ?*anyopaque,
    };
    const WM_SYSCOLORCHANGE: u32 = 0x0015;
    const WM_SETTINGCHANGE: u32 = 0x001A;
    const WM_THEMECHANGED: u32 = 0x031A;
    const WM_DWMCOLORIZATIONCOLORCHANGED: u32 = 0x0320;

    extern "user32" fn SystemParametersInfoW(action: u32, param: u32, pv: ?*anyopaque, ini: u32) callconv(.winapi) i32;
    extern "user32" fn GetSysColor(nIndex: i32) callconv(.winapi) u32;
    extern "user32" fn RegisterClassExW(class: *const WNDCLASSEXW) callconv(.winapi) u16;
    extern "user32" fn CreateWindowExW(
        ex_style: u32,
        class_name: [*:0]const u16,
        window_name: ?[*:0]const u16,
        style: u32,
        x: i32,
        y: i32,
        width: i32,
        height: i32,
        parent: ?std.os.windows.HWND,
        menu: ?*anyopaque,
        instance: ?std.os.windows.HINSTANCE,
        param: ?*anyopaque,
    ) callconv(.winapi) ?std.os.windows.HWND;
    extern "user32" fn DestroyWindow(hwnd: std.os.windows.HWND) callconv(.winapi) i32;
    extern "user32" fn DefWindowProcW(hwnd: HWND, msg: u32, wparam: usize, lparam: isize) callconv(.winapi) isize;
    extern "kernel32" fn GetModuleHandleW(name: ?[*:0]const u16) callconv(.winapi) ?std.os.windows.HINSTANCE;
};

/// Returns the system's accent color, contrast and text scale as Windows keeps
/// them for the user.
///
/// The accent is the value `AccentColor` of the registry key of DWM, which the
/// accent of `UISettings` is made from. The contrast is high under a contrast
/// theme (`SPI_GETHIGHCONTRAST`), and its colors are then those of
/// `GetSysColor`. The text scale is `TextScaleFactor` of the key of
/// accessibility, which "Make text bigger" sets.
pub fn windowsSystemAppearance() dvui.SystemAppearance {
    const w = windows_user32;
    var appearance: dvui.SystemAppearance = .{};
    if (windowsRegistryDword("Software\\Microsoft\\Windows\\DWM", "AccentColor")) |abgr| {
        appearance.accent = dvui.SystemAppearance.colorFromColorref(abgr);
    }
    if (windowsRegistryDword("Software\\Microsoft\\Accessibility", "TextScaleFactor")) |percent| {
        appearance.text_scale = dvui.SystemAppearance.textScaleFromPercent(percent);
    }
    var hc: w.HIGHCONTRASTW = .{ .cbSize = @sizeOf(w.HIGHCONTRASTW), .dwFlags = 0, .lpszDefaultScheme = null };
    if (w.SystemParametersInfoW(w.SPI_GETHIGHCONTRAST, @sizeOf(w.HIGHCONTRASTW), &hc, 0) != 0 and
        hc.dwFlags & w.HCF_HIGHCONTRASTON != 0)
    {
        const sys = struct {
            fn color(index: i32) dvui.Color {
                return dvui.SystemAppearance.colorFromColorref(w.GetSysColor(index));
            }
        };
        appearance.contrast = .high;
        appearance.contrast_colors = .{
            .window = sys.color(5), // COLOR_WINDOW
            .window_text = sys.color(8), // COLOR_WINDOWTEXT
            .highlight = sys.color(13), // COLOR_HIGHLIGHT
            .highlight_text = sys.color(14), // COLOR_HIGHLIGHTTEXT
            .button_face = sys.color(15), // COLOR_BTNFACE
            .gray_text = sys.color(17), // COLOR_GRAYTEXT
            .button_text = sys.color(18), // COLOR_BTNTEXT
            .hotlight = sys.color(26), // COLOR_HOTLIGHT
        };
    }
    return appearance;
}

/// A hidden top-level window that calls a function when Windows says a setting
/// of the appearance may have changed: `WM_SETTINGCHANGE`, `WM_SYSCOLORCHANGE`,
/// `WM_THEMECHANGED` and `WM_DWMCOLORIZATIONCOLORCHANGED`, which Windows sends
/// to every top-level window.
///
/// The function is called on the thread that started the watch, while it
/// takes its window messages. One watch runs at a time.
pub const WindowsSettingsWatch = struct {
    hwnd: std.os.windows.HWND,

    var changed_fn: ?*const fn () void = null;
    const class_name = std.unicode.utf8ToUtf16LeStringLiteral("dvuiSettingsWatch");

    /// Starts the watch, which calls `changed` from then on, or returns null if
    /// Windows makes no window for it.
    pub fn start(changed: *const fn () void) ?WindowsSettingsWatch {
        const w = windows_user32;
        const instance = w.GetModuleHandleW(null);
        const class: w.WNDCLASSEXW = .{
            .cbSize = @sizeOf(w.WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = windowProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = instance,
            .hIcon = null,
            .hCursor = null,
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = class_name,
            .hIconSm = null,
        };
        // A class left by a watch that was stopped is still registered, which is no failure.
        _ = w.RegisterClassExW(&class);
        // An unowned top-level window that is never shown, as a message-only window gets no
        // message that Windows sends to every top-level window.
        const hwnd = w.CreateWindowExW(0, class_name, null, 0, 0, 0, 0, 0, null, null, instance, null) orelse
            return null;
        changed_fn = changed;
        return .{ .hwnd = hwnd };
    }

    /// Stops the watch, after which `changed` is no longer called.
    pub fn stop(self: WindowsSettingsWatch) void {
        changed_fn = null;
        _ = windows_user32.DestroyWindow(self.hwnd);
    }

    fn windowProc(hwnd: std.os.windows.HWND, msg: u32, wparam: usize, lparam: isize) callconv(.winapi) isize {
        const w = windows_user32;
        switch (msg) {
            w.WM_SETTINGCHANGE, w.WM_SYSCOLORCHANGE, w.WM_THEMECHANGED, w.WM_DWMCOLORIZATIONCOLORCHANGED => {
                if (changed_fn) |f| f();
            },
            else => {},
        }
        return w.DefWindowProcW(hwnd, msg, wparam, lparam);
    }
};

/// Helper for backends to warn user in case the "manage_backends" functions get
/// called multiple time. Useful now that `dvui.Window.end()` does it by default.
pub const TrackManageBackend = struct {
    has_renderPresent: bool = false,
    has_setCursor: bool = false,
    has_textInputRect: bool = false,
    pub const Which = enum { renderPresent, setCursor, textInputRect };
    pub fn reset_begin(self: *@This()) void {
        self.* = .{}; // everybody to false
    }
    pub fn check(self: *@This(), which: Which) void {
        switch (which) {
            .renderPresent => {
                if (self.has_renderPresent) warnDoubleCall(which);
                self.has_renderPresent = true;
            },
            .setCursor => {
                if (self.has_setCursor) warnDoubleCall(which);
                self.has_setCursor = true;
            },
            .textInputRect => {
                if (self.has_textInputRect) warnDoubleCall(which);
                self.has_textInputRect = true;
            },
        }
    }
    fn warnDoubleCall(which: Which) void {
        dvui.log.warn("backend.{t} has already been called once in this frame. `dvui.Window.end(.{{}})` is now doing it by default, pass `.manage_backend = false` if needed.", .{which});
    }
};
