//! Spawn a new child OS Window or error.
//!
//! See `dvui.osWindow` and `dvui.popWindow`

const OsWindowWidget = @This();

child: *ChildOsWindow,

/// Thin wrapper allowing to heap allocate a new os window.
pub const ChildOsWindow = struct {
    /// Access the underlying backend instance
    backend: *dvui.backend,
    /// Access the underlying `dvui.Window`
    dvui_win: *dvui.Window,

    // used to store timeing at Window's deinit
    end_micros: ?u32 = null,
    // debug : allows to detect duplicate window
    has_begin: bool = false,

    pub fn deinit(self: ChildOsWindow, alloc: std.mem.Allocator) void {
        self.backend.deinit();
        self.dvui_win.deinit();
        alloc.destroy(self.backend);
        alloc.destroy(self.dvui_win);
        os_window_count -= 1;
    }
};

/// Wrapper of TrackingAutoHashMap that is zero bytes if backend doesn't support child windows
pub const ChildTrackMap = if (Backend.support_child_os_wins)
    dvui.TrackingAutoHashMap(dvui.Id, dvui.OsWindowWidget.ChildOsWindow, .put_only, void)
else
    VoidTrackMap;

pub const VoidTrackMap = struct {
    pub const empty: VoidTrackMap = .{};
    pub fn reset(_: VoidTrackMap) void {}
    pub const VoidIterator = struct {
        pub fn next_resetting(_: VoidIterator) @TypeOf(null) {
            return null;
        }
        pub fn next(_: VoidIterator) @TypeOf(null) {
            return null;
        }
    };
    pub fn iterator(_: VoidTrackMap) VoidIterator {
        return .{};
    }
    pub fn deinit(_: VoidTrackMap, _: anytype) void {}
};

/// User options for a new os window. See `dvui.osWindow`
///
/// Note that each backend is free to maintain some global state and
/// is responsible to interpret these options and the resulting effect may vary.
///
/// Fields that are left to `null` will be grab from parent window where possible.
pub const InitOptions = struct {
    /// Usually displayed on the top of the window.
    title: ?[:0]const u8 = null,
    /// content of a PNG image (or any other format stb_image can load)
    /// tip: use @embedFile
    icon: ?[]const u8 = null,
    /// Initial size of the os window. A geometry the backend remembered for this window
    /// takes precedence (see `persist_geometry`).
    size: ?dvui.Size = null,
    /// Where the os window opens: its top left corner in the system's screen coordinates.
    /// Null lets the system place it. A remembered geometry takes precedence.
    position: ?dvui.Point = null,
    /// Whether the backend remembers the window's place and size across runs and restores
    /// them; null takes the parent window's setting. A program that keeps them itself sets
    /// this to false, and gives them by `size` and `position`.
    persist_geometry: ?bool = null,
    /// Set the minimum size of the window
    min_size: ?dvui.Size = null,
    /// Set the maximum size of the window
    max_size: ?dvui.Size = null,

    fullscreen: bool = false,
    hidden: bool = false,
};

/// Close the child Os Window context, effectively rendering it.
pub fn deinit(self: OsWindowWidget) void {
    self.child.end_micros = self.child.dvui_win.end(.{}) catch unreachable;
}

/// Bring the os window to the front and give it the keyboard focus. See `dvui.Window.raise`.
pub fn raise(self: OsWindowWidget) void {
    self.child.dvui_win.raise();
}

/// Access the inner's WidgetData
pub fn data(self: OsWindowWidget) *dvui.WidgetData {
    return self.child.dvui_win.data();
}

/// Actual Os Window implementation.
///
/// Gives back an empty os window you can draw normally on until calling `deinit`.
///
/// Retuns OsWindowFailed on error paths where floating window fallback might still work.
pub fn init(
    src: std.builtin.SourceLocation,
    os_win_opts: OsWindowWidget.InitOptions,
    dvui_win_opts: Window.InitOptions,
) error{OsWindowFailed}!OsWindowWidget {
    if (!Backend.support_child_os_wins) return error.OsWindowFailed;
    const cw = dvui.currentWindow();
    const hashval = cw.data().id.extendId(src, dvui_win_opts.id_extra);
    const win_maybe = cw.child_os_wins.getOrPut(cw.gpa, hashval) catch @panic("OOM");

    // Don't leave the entry on error path or we gonna call illegal stuff in window.end()
    errdefer _ = cw.child_os_wins.remove(hashval);

    const os_win: *ChildOsWindow = if (win_maybe.found_existing) blk: {
        @TypeOf(cw.child_os_wins).setUsed(win_maybe.value_ptr, true);
        if (os_win_opts.title) |t| {
            win_maybe.value_ptr.dvui_win.title(t);
        }
        break :blk win_maybe.value_ptr;
    } else new_os_win: {
        if (tooManyWindows()) {
            return error.OsWindowFailed;
        }
        errdefer os_window_count -= 1;
        const new_backend = cw.gpa.create(dvui.backend) catch @panic("OOM");
        errdefer cw.gpa.destroy(new_backend);
        new_backend.* = cw.backend.impl.initWindowSecondary(hashval, os_win_opts) catch |err| {
            dvui.log.warn("osWindow : initWindowSecondary failed : {}", .{err});
            return error.OsWindowFailed;
        };

        const new_dvui_win = cw.gpa.create(dvui.Window) catch @panic("OOM");
        errdefer cw.gpa.destroy(new_dvui_win);
        new_dvui_win.* = dvui.Window.init(src, cw.gpa, new_backend.backend(), .{
            .id_extra = dvui_win_opts.id_extra,
            .theme = dvui_win_opts.theme orelse cw.theme,
            .button_order = dvui_win_opts.button_order orelse cw.button_order,
            .focus_ring = dvui_win_opts.focus_ring orelse cw.focus_ring,
            // Do not grab the parent's one, because closing a child window is not the same as
            // quitting the application. User should explicitly use the same open_flag for this behavior.
            .open_flag = dvui_win_opts.open_flag,
        }) catch |err| {
            dvui.log.warn("osWindow : dvui.Window.init failed : {}", .{err});
            return error.OsWindowFailed;
        };
        new_dvui_win.is_primary = false;
        win_maybe.value_ptr.* = .{ .backend = new_backend, .dvui_win = new_dvui_win };
        break :new_os_win win_maybe.value_ptr;
    };

    std.debug.assert(os_win.dvui_win.data().id == hashval);

    os_win.dvui_win.begin(cw.frame_time_ns) catch |err| {
        dvui.logError(@src(), err, "Something wrong in child's dvui.Window.begin()", .{});
    };

    if (os_win.has_begin) {
        dvui.log.err("duplicate os Window. id {f} (highlighted in red); you may need to pass .{{.id_extra=<loop index>}} as widget options (see https://github.com/david-vanderson/dvui/blob/master/readme-implementation.md#widget-ids )", .{hashval});
        dvui.Debug.errorOutline(os_win.dvui_win.rectScale().r);
    }

    os_win.has_begin = true;

    return .{ .child = os_win };
}

/// Allow maximum that much OS windows.
///
/// This prevent a small code error to turn into a Window Fork Bomb as it happend to
///  me a few times while developping the feature.
///
/// If you have a legit use case for more windows, you can change this, or set it to null
/// for no limit, as a program that opens a window for each document does.
///  See https://github.com/david-vanderson/dvui/issues/883
pub var max_os_windows: ?u32 = 5;
var os_window_count: u32 = 0;

// See `max_os_windows`
fn tooManyWindows() bool {
    if (max_os_windows == null or os_window_count < max_os_windows.?) {
        os_window_count += 1;
        return false;
    }
    if (builtin.mode == .debug) {
        dvui.log.warn(
            \\Won't open more than {} OS window. Falling back to FloatingWindow.
            \\  This safety prevents windows fork bombs while hacking on multi os windows. 
            \\  You can change the allowed max with `dvui.OsWindowWidget.max_os_windows = X`, or set it to null;
        , .{max_os_windows.?});
    } else {
        dvui.log.info("Cannot spawn more than {} OS windows. Falling back to floating window", .{max_os_windows.?});
    }
    return true;
}

test "eight OS windows open with the size, place and least size given, and one is raised" {
    if (!Backend.support_child_os_wins) return error.SkipZigTest;
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    const max = max_os_windows;
    max_os_windows = null;
    defer max_os_windows = max;

    const Temp = struct {
        var raise_third = false;
        // the backends, which stay where they are as the map of the windows grows
        var opened: [8]?*dvui.backend = @splat(null);

        fn size(i: usize) dvui.Size {
            return .{ .w = @floatFromInt(200 + 10 * i), .h = 150 };
        }

        fn frame() !dvui.App.Result {
            for (&opened, 0..) |*o, i| {
                var os_win = try dvui.osWindow(@src(), .{
                    .title = "a window",
                    .size = size(i),
                    .position = .{ .x = @floatFromInt(40 * i), .y = 60 },
                    .min_size = .{ .w = 100, .h = 80 },
                    .persist_geometry = false,
                    .hidden = true,
                }, .{ .id_extra = i });
                defer os_win.deinit();
                o.* = os_win.child.backend;
                if (i == 2 and raise_third) {
                    raise_third = false;
                    os_win.raise();
                }
                dvui.labelNoFmt(@src(), "in a window", .{}, .{});
            }
            return .ok;
        }
    };

    try dvui.testing.settle(Temp.frame);
    try std.testing.expectEqual(8, dvui.currentWindow().child_os_wins.count());

    if (dvui.backend.kind == .sdl3) {
        const c = dvui.backend.c;
        for (Temp.opened, 0..) |o, i| {
            const window = o.?.window;
            const scale = c.SDL_GetDisplayContentScale(c.SDL_GetDisplayForWindow(window));
            var w: c_int, var h: c_int = .{ 0, 0 };
            try std.testing.expect(c.SDL_GetWindowSize(window, &w, &h));
            const given = Temp.size(i).scale(if (scale == 0) 1 else scale, dvui.Size);
            try std.testing.expectEqual(@as(c_int, @trunc(given.w)), w);
            try std.testing.expectEqual(@as(c_int, @trunc(given.h)), h);
            var x: c_int, var y: c_int = .{ 0, 0 };
            try std.testing.expect(c.SDL_GetWindowPosition(window, &x, &y));
            try std.testing.expectEqual(@as(c_int, @intCast(40 * i)), x);
            try std.testing.expectEqual(60, y);
            try std.testing.expect(c.SDL_GetWindowMinimumSize(window, &w, &h));
            try std.testing.expectEqual(@as(c_int, @trunc(100 * (if (scale == 0) 1 else scale))), w);
        }
    }

    Temp.raise_third = true;
    try dvui.testing.settle(Temp.frame);
    try std.testing.expect(!Temp.raise_third);
    try std.testing.expectEqual(8, dvui.currentWindow().child_os_wins.count());
}

test "a raise reaches the window's backend" {
    if (dvui.backend.kind != .testing) return error.SkipZigTest;
    var t = try dvui.testing.init(.{});
    defer t.deinit();
    try std.testing.expectEqual(0, t.backend.raises);
    t.window.raise();
    try std.testing.expectEqual(1, t.backend.raises);
}

const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("../dvui.zig");

const Rect = dvui.Rect;
const BoxWidget = dvui.BoxWidget;
const Options = dvui.Options;
const entypo = dvui.entypo;

const Backend = dvui.Backend;
const Window = dvui.Window;
const FloatingWindowWidget = dvui.FloatingWindowWidget;
