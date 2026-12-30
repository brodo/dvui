const builtin = @import("builtin");
const std = @import("std");
const dvui = @import("dvui.zig");
const enums_backend = @import("enums_backend.zig");

pub const Backend = enums_backend.Backend;
pub const RenderBackend = enums_backend.RenderBackend;

pub const DialogButtonOrder = enum {
    cancel_ok,
    ok_cancel,
};

/// When the ring of the focus is drawn, by `Window.focus_ring`.
pub const FocusRing = enum {
    /// On what has the focus, however it got it.
    always,
    /// On what has the focus while the focus came from the keyboard, as the
    /// platforms' "focus-visible": after Tab, an arrow or another key, and not
    /// after a click, a touch or a move the program made after one.  A text
    /// entry shows its ring whenever it has the focus, as the platforms show
    /// the focus of a field however it got it.
    keyboard,
};

/// When the access keys of menu items are underlined, by
/// `Window.access_key_underline`.  See `dvui.accessKeysShown`.
pub const AccessKeyUnderline = enum {
    /// While Alt is held alone, and while the keyboard has moved the focus
    /// into the menu bar, as Windows, GNOME and KDE show them by default.
    alt,
    /// Always, as the setting of Windows and KDE to show them has it.
    always,
};

/// How the caret of a text entry blinks, by `Window.caret_blink`: shown, then
/// hidden, from the moment it was last shown at once, which is when the entry
/// takes the focus and at each key, text or press of a pointer after.  The
/// systems give these times: Windows shows and hides the caret each for
/// `GetCaretBlinkTime` and stops after the `CaretTimeout` of the registry;
/// GTK shows it for two thirds of `cursor-blink-time`, hides it for a third,
/// and stops after `cursor-blink-timeout`.
pub const CaretBlink = struct {
    /// Milliseconds the caret is shown in each blink.  Zero: it doesn't blink.
    shown_ms: u32,
    /// Milliseconds the caret is hidden in each blink.  Zero: it doesn't blink.
    hidden_ms: u32,
    /// Milliseconds after which the caret stops blinking and stays shown,
    /// `null` where it blinks for as long as nothing else happens.  Zero: it
    /// doesn't blink.
    stop_ms: ?u32 = null,

    pub const State = struct {
        shown: bool,
        /// Nanoseconds until the caret is next shown or hidden, `null` where
        /// it stays as it is.
        next_ns: ?i128,
    };

    /// The caret `elapsed_ns` after it was last shown at once.
    pub fn at(self: CaretBlink, elapsed_ns: i128) State {
        const steady: State = .{ .shown = true, .next_ns = null };
        const shown_ns: i128 = @as(i128, self.shown_ms) * std.time.ns_per_ms;
        const hidden_ns: i128 = @as(i128, self.hidden_ms) * std.time.ns_per_ms;
        const stop_ns: ?i128 = if (self.stop_ms) |s| @as(i128, s) * std.time.ns_per_ms else null;
        if (shown_ns == 0 or hidden_ns == 0 or stop_ns == 0) return steady;
        const elapsed = @max(0, elapsed_ns);
        if (stop_ns) |s| if (elapsed >= s) return steady;
        const phase = @mod(elapsed, shown_ns + hidden_ns);
        if (phase < shown_ns) {
            const change = shown_ns - phase;
            // it stops, shown, before it would hide
            if (stop_ns) |s| if (elapsed + change >= s) return steady;
            return .{ .shown = true, .next_ns = change };
        }
        var change = shown_ns + hidden_ns - phase;
        if (stop_ns) |s| change = @min(change, s - elapsed);
        return .{ .shown = false, .next_ns = change };
    }
};

test CaretBlink {
    const ms = std.time.ns_per_ms;
    const blink: CaretBlink = .{ .shown_ms = 500, .hidden_ms = 250, .stop_ms = 1400 };
    try std.testing.expectEqual(CaretBlink.State{ .shown = true, .next_ns = 500 * ms }, blink.at(0));
    try std.testing.expectEqual(CaretBlink.State{ .shown = true, .next_ns = 100 * ms }, blink.at(400 * ms));
    try std.testing.expectEqual(CaretBlink.State{ .shown = false, .next_ns = 250 * ms }, blink.at(500 * ms));
    try std.testing.expectEqual(CaretBlink.State{ .shown = true, .next_ns = 500 * ms }, blink.at(750 * ms));
    // hidden from 1250, shown for good at 1400, where it stops
    try std.testing.expectEqual(CaretBlink.State{ .shown = false, .next_ns = 100 * ms }, blink.at(1300 * ms));
    try std.testing.expectEqual(CaretBlink.State{ .shown = true, .next_ns = null }, blink.at(1400 * ms));
    // where it would hide after the stop, it stays shown
    const late: CaretBlink = .{ .shown_ms = 500, .hidden_ms = 500, .stop_ms = 1200 };
    try std.testing.expectEqual(CaretBlink.State{ .shown = true, .next_ns = null }, late.at(1000 * ms));
    // zero for any of its times: no blink
    for ([_]CaretBlink{
        .{ .shown_ms = 0, .hidden_ms = 500 },
        .{ .shown_ms = 500, .hidden_ms = 0 },
        .{ .shown_ms = 500, .hidden_ms = 500, .stop_ms = 0 },
    }) |none| try std.testing.expectEqual(CaretBlink.State{ .shown = true, .next_ns = null }, none.at(700 * ms));
    // with no stop it blinks on
    const on: CaretBlink = .{ .shown_ms = 500, .hidden_ms = 500 };
    try std.testing.expectEqual(CaretBlink.State{ .shown = false, .next_ns = 500 * ms }, on.at(100_500 * ms));
}

/// When the pointer shows a tooltip and how long it stays, by
/// `Window.tooltip_rest`: once the pointer rested in the tooltip's
/// `active_rect` for `rest_ms`, a move there before it shows starting the wait
/// again, or for `next_ms` where the pointer comes from a tooltip that showed
/// in the last `rest_ms`; and taken away `stay_ms` after it showed, until the
/// pointer leaves and comes back.  Win32 gives these times as a tooltip
/// control's `TTDT_INITIAL`, `TTDT_RESHOW` and `TTDT_AUTOPOP`, by default the
/// double-click time, a fifth of it and ten times it.
pub const TooltipRest = struct {
    /// Milliseconds the pointer rests before a tooltip shows.
    rest_ms: u32,
    /// Milliseconds it rests where it comes from a tooltip shown.
    next_ms: u32,
    /// Milliseconds a tooltip stays, `null` where it stays while the pointer does.
    stay_ms: ?u32 = null,
};

/// Set by backend through `Window.addEventMouseWheel`.  Usually a best-effort
/// guess from scroll deltas (smooth trackpad-style vs discrete wheel ticks).
/// See `dvui.mouseType`.
pub const MouseType = enum {
    unknown,
    /// Classic mouse wheel-style quantization (within the accuracy of OS-reported deltas).
    mouse,
    /// Smooth scrolling (trackpad-like) per the heuristic shared with the web backend.
    trackpad,
};

pub const Units = enum {
    /// None is the logical units. It's used for relative placements
    /// and other non-pixel use cases
    none,
    /// Natural pixels is the unit for subwindows. It differs from
    /// physical pixels on hidpi screens or with content scaling.
    natural,
    /// Physical pixels is the units for rendering and dvui events.
    /// Regardless of dpi or content scaling, physical pixels always
    /// matches the output screen.
    physical,
};

pub const TextureInterpolation = enum {
    nearest,
    linear,
};

pub const TextureWrap = enum {
    clamp,
    repeat,
};

pub const TexturePixelFormat = enum {
    /// This is the native format of Color.PMA.  On little endian this is the
    /// same as abgr_8_8_8_8, on big endian it is rgba_8_8_8_8.
    rgba_32,
    argb_32,
    bgra_32,
    abgr_32,
    rgbx_32,
    xrgb_32,
    bgrx_32,
    xbgr_32,
    rgb_24,
    bgr_24,
    rgba_8_8_8_8,
    argb_8_8_8_8,
    bgra_8_8_8_8,
    abgr_8_8_8_8,
    rgbx_8_8_8_8,
    xrgb_8_8_8_8,
    bgrx_8_8_8_8,
    xbgr_8_8_8_8,

    /// YUV format, 2x2 chroma subsampling, 3 planes (Y, Cb, Cr)
    yuv420p,
    /// YUV format, 2x1 chroma subsampling, 3 planes (Y, Cb, Cr)
    yuv422p,
    /// YUV format, no chroma subsampling, 3 planes (Y, Cb, Cr)
    yuv444p,

    /// YUV format, 2x1 chroma subsampling, single-plane packed [Y0,Cb0,Y1,Cr0,...]
    yuyv422,
    /// YUV format, 2x1 chroma subsampling, single-plane packed [Y0,Cr0,Y1,Cb0,...]
    yvyu422,
    /// YUV format, 2x1 chroma subsampling, single-plane packed [Cb0,Y0,Cr0,Y1,...]
    uyvy422,
    /// YUV format, 2x1 chroma subsampling, single-plane packed [Cr0,Y0,Cb0,Y1,...]
    vyuy422,

    /// YUV format, 2x2 chroma subsampling, 2 planes ([Y0,Y1,...], [Cb0,Cr0,...])
    nv12,
    /// YUV format, 2x2 chroma subsampling, 2 planes ([Y0,Y1,...], [Cr0,Cb0,...])
    nv21,
};

pub const TextureColorSpace = enum {
    /// Non-linear RGB space as defined by IEC 61966-2-1:1999.
    srgb,
    /// Non-linear YUV space as defined by ITU-R BT.601, with limited-range components.
    bt601_limited,
    /// Non-linear YUV space as defined by ITU-R BT.601, with full-range components.
    bt601_full,
    /// Non-linear YUV space as defined by ITU-R BT.709, with limited-range components.
    bt709_limited,
    /// Non-linear YUV space as defined by ITU-R BT.709, with full-range components.
    bt709_full,

    pub const rgb_default: TextureColorSpace = .srgb;
    pub const yuv_default: TextureColorSpace = .bt601_limited;

    pub fn default(pixel_format: TexturePixelFormat) TextureColorSpace {
        return switch (pixel_format) {
            .rgba_32,
            .argb_32,
            .bgra_32,
            .abgr_32,
            .rgbx_32,
            .xrgb_32,
            .bgrx_32,
            .xbgr_32,
            .rgb_24,
            .bgr_24,
            .rgba_8_8_8_8,
            .argb_8_8_8_8,
            .bgra_8_8_8_8,
            .abgr_8_8_8_8,
            .rgbx_8_8_8_8,
            .xrgb_8_8_8_8,
            .bgrx_8_8_8_8,
            .xbgr_8_8_8_8,
            => .rgb_default,

            .yuv420p,
            .yuv422p,
            .yuv444p,
            .yuyv422,
            .yvyu422,
            .uyvy422,
            .vyuy422,
            .nv12,
            .nv21,
            => .yuv_default,
        };
    }
};

pub const Button = enum {
    // used for mouse motion/wheel/position events, but never for press/release
    none,

    left,
    right,
    middle,
    four,
    five,
    six,
    seven,
    eight,

    touch0,
    touch1,
    touch2,
    touch3,
    touch4,
    touch5,
    touch6,
    touch7,
    touch8,
    touch9,

    pub const FINGERS = 11;

    // All mouse buttons are the same "finger" - 0, touch0-touch9 is 1-10
    // * used in captures and dragging
    pub fn finger(self: Button) usize {
        return if (self.touch()) 1 + @backingInt(self) - @backingInt(Button.touch0) else 0;
    }

    pub fn touch(self: Button) bool {
        const s = @backingInt(self);
        const start = @backingInt(Button.touch0);
        const end = @backingInt(Button.touch9);
        return (s >= start and s <= end);
    }

    pub fn pointer(self: Button) bool {
        return (self == .left or self.touch());
    }
};

pub const Keybind = struct {
    shift: ?bool = null,
    control: ?bool = null,
    alt: ?bool = null,
    command: ?bool = null,
    altgr: ?bool = null,
    key: ?Key = null,
    also: ?[]const u8 = null,

    pub fn format(self: *const Keybind, writer: *std.Io.Writer) !void {
        var needs_space = false;
        if (self.altgr) |ag| {
            if (needs_space) try writer.writeByte(' ') else needs_space = true;
            if (!ag) try writer.writeByte('!');
            try writer.writeAll("altgr");
        }

        if (self.control) |ctrl| {
            if (needs_space) try writer.writeByte(' ') else needs_space = true;
            if (!ctrl) try writer.writeByte('!');
            try writer.writeAll("ctrl");
        }

        if (self.command) |cmd| {
            if (needs_space) try writer.writeByte(' ') else needs_space = true;
            if (!cmd) try writer.writeByte('!');
            try writer.writeAll("cmd");
        }

        if (self.alt) |alt| {
            if (needs_space) try writer.writeByte(' ') else needs_space = true;
            if (!alt) try writer.writeByte('!');
            try writer.writeAll("alt");
        }

        if (self.shift) |shift| {
            if (needs_space) try writer.writeByte(' ') else needs_space = true;
            if (!shift) try writer.writeByte('!');
            try writer.writeAll("shift");
        }

        if (self.key) |key| {
            if (needs_space) try writer.writeByte(' ') else needs_space = true;
            try writer.writeAll(@tagName(key));
        }
    }
};

pub const Mod = enum(u16) {
    none = 0,

    lshift = 0b00000001,
    rshift = 0b00000010,

    lcontrol = 0b00000100,
    rcontrol = 0b00001000,

    // on mac this is the option key
    lalt = 0b00010000,
    ralt = 0b00100000,

    lcommand = 0b01000000,
    rcommand = 0b10000000,

    altgr = 0b100000000,

    // make non-exhaustive so that we can take combinations of the values
    _,

    pub fn has(self: Mod, other: Mod) bool {
        const s: u16 = @backingInt(self);
        const t: u16 = @backingInt(other);
        return (s & t) != 0;
    }

    //returns whether shift is the only modifier
    pub fn shiftOnly(self: Mod) bool {
        if (self == .none) return false;
        const lsh = @backingInt(Mod.lshift);
        const rsh = @backingInt(Mod.rshift);
        const mask = lsh | rsh;
        const input = @backingInt(self);
        return (input & mask) == input;
    }

    pub fn shift(self: Mod) bool {
        return self.has(.lshift) or self.has(.rshift);
    }

    pub fn control(self: Mod) bool {
        return self.has(.lcontrol) or self.has(.rcontrol);
    }

    pub fn alt(self: Mod) bool {
        return self.has(.lalt) or self.has(.ralt);
    }

    pub fn command(self: Mod) bool {
        return self.has(.lcommand) or self.has(.rcommand);
    }

    ///combine two modifiers
    pub fn combine(self: *Mod, other: Mod) void {
        const s: u16 = @backingInt(self.*);
        const t: u16 = @backingInt(other);
        self.* = @fromBackingInt(@intCast(s | t));
    }

    ///remove modifier
    pub fn unset(self: *Mod, other: Mod) void {
        const s: u16 = @backingInt(self.*);
        const t: u16 = @backingInt(other);
        self.* = @fromBackingInt(@intCast(s & (~t)));
    }

    /// True if matches the named keybind ignoring Keybind.key (follows
    /// Keybind.also).  See `matchKeyBind`.
    pub fn matchBind(self: Mod, keybind_name: []const u8) bool {
        const cw = dvui.currentWindow();

        var name = keybind_name;
        while (true) {
            if (cw.keybinds.get(name)) |kb| {
                if (self.matchKeyBind(kb)) {
                    return true;
                } else if (kb.also) |also_name| {
                    name = also_name;
                    continue;
                } else {
                    return false;
                }
            } else {
                return false;
            }
        }
    }

    /// True if matches the named keybind ignoring Keybind.key (ignores
    /// Keybind.also).   Usually you want `matchBind`.
    pub fn matchKeyBind(self: Mod, kb: Keybind) bool {
        return ((kb.shift == null or kb.shift.? == self.shift()) and
            (kb.control == null or kb.control.? == self.control()) and
            (kb.alt == null or kb.alt.? == self.alt()) and
            (kb.altgr == null or kb.altgr.? == self.has(.altgr)) and
            (kb.command == null or kb.command.? == self.command()));
    }

    pub fn format(self: *const Mod, writer: *std.Io.Writer) !void {
        try writer.writeAll("mod(");
        var needs_separator = false;

        if (self.* == .none) {
            try writer.writeAll("none");
        } else {
            const mod_fields = comptime std.meta.fieldNames(Mod);
            inline for (mod_fields[0..10]) |field_name| {
                if (self.has(@field(Mod, field_name))) {
                    if (needs_separator) try writer.writeAll(", ") else needs_separator = true;
                    try writer.writeAll(field_name);
                }
            }
        }

        try writer.writeAll(")");
    }
};

pub const Key = enum {
    a,
    b,
    c,
    d,
    e,
    f,
    g,
    h,
    i,
    j,
    k,
    l,
    m,
    n,
    o,
    p,
    q,
    r,
    s,
    t,
    u,
    v,
    w,
    x,
    y,
    z,

    zero,
    one,
    two,
    three,
    four,
    five,
    six,
    seven,
    eight,
    nine,

    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
    f13,
    f14,
    f15,
    f16,
    f17,
    f18,
    f19,
    f20,
    f21,
    f22,
    f23,
    f24,
    f25,

    kp_divide,
    kp_multiply,
    kp_subtract,
    kp_add,
    kp_0,
    kp_1,
    kp_2,
    kp_3,
    kp_4,
    kp_5,
    kp_6,
    kp_7,
    kp_8,
    kp_9,
    kp_decimal,
    kp_equal,
    kp_enter,

    enter,
    escape,
    tab,
    left_shift,
    right_shift,
    left_control,
    right_control,
    left_alt,
    right_alt,
    left_command,
    right_command,
    menu, // querty: key between right alt and right ctrl
    num_lock,
    caps_lock,
    print,
    scroll_lock,
    pause,
    delete,
    home,
    end,
    page_up,
    page_down,
    insert,
    left,
    right,
    up,
    down,
    backspace,
    space,
    minus,
    equal,
    left_bracket,
    right_bracket,
    backslash,
    semicolon,
    apostrophe,
    comma,
    period,
    slash,
    grave,
    altgr, // azerty: just right of space bar, sometimes called shift-3 or mode or modeswitch
    exclaim, // azerty: just left of right shift
    dollar, // azerty: 1 up, 1 left from enter
    asterisk, // azerty: just above from enter
    colon, // azerty: 2 left of right shift
    less_than, // azerty: between altgr and left key
    squared, // azerty: just left of the 1 key
    plus, // norwegian: just right of the 0 key in the number row

    unknown,

    /// True if the key is any shift/control/alt/command/altgr key.
    pub fn isModifier(self: Key) bool {
        switch (self) {
            .left_shift,
            .right_shift,
            .left_control,
            .right_control,
            .left_alt,
            .right_alt,
            .left_command,
            .right_command,
            .altgr,
            => return true,
            else => return false,
        }
    }
};

pub const Direction = enum {
    horizontal,
    vertical,

    pub fn invert(self: Direction) Direction {
        return switch (self) {
            .horizontal => .vertical,
            .vertical => .horizontal,
        };
    }
};

pub const DialogResponse = enum(u8) {
    cancel,
    ok,
    _,
};

pub const Cursor = enum(u8) {
    arrow,
    ibeam,
    wait,
    wait_arrow,
    crosshair,
    arrow_nw_se,
    arrow_ne_sw,
    arrow_w_e,
    arrow_n_s,
    arrow_all,
    bad,
    hand,
    hidden,
};

pub const ColorScheme = enum { light, dark };

pub const WindowState = enum { normal, fullscreen, maximize };

test {
    @import("std").testing.refAllDecls(@This());
}
