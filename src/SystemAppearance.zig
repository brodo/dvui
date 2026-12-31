//! The system's appearance apart from its light or dark: its accent color, its
//! contrast and the scale of its text.
//!
//! A backend reports it with `Backend.systemAppearance`, and `Window` holds
//! it in `Window.system_appearance`. dvui changes no theme and no font by it:
//! a program reads it and makes its theme and its fonts from it. A backend
//! that can't read a value reports the default of its field.

const std = @import("std");
const dvui = @import("dvui.zig");
const Color = dvui.Color;

const SystemAppearance = @This();

/// The system's accent color, or null if the system gives none or the
/// backend can't read it.
accent: ?Color = null,
/// Whether the system asks for high contrast.
contrast: Contrast = .normal,
/// The colors of the system's contrast theme while `contrast` is `.high`, or
/// null if the system gives none, as only Windows does.
contrast_colors: ?ContrastColors = null,
/// The factor the system scales text by, apart from the display's content
/// scale. 1 if the system has none or the backend can't read it.
text_scale: f32 = 1,

pub const Contrast = enum { normal, high };

/// The colors of a contrast theme, in the pairs Windows draws them in: `window`
/// behind `window_text`, `highlight` behind `highlight_text`, `button_face`
/// behind `button_text`, `hotlight` for a link on `window`, and `gray_text`
/// for what is disabled.
pub const ContrastColors = struct {
    window: Color,
    window_text: Color,
    highlight: Color,
    highlight_text: Color,
    hotlight: Color,
    gray_text: Color,
    button_face: Color,
    button_text: Color,
};

/// True if `a` and `b` hold the same values.
pub fn eql(a: SystemAppearance, b: SystemAppearance) bool {
    return std.meta.eql(a, b);
}

/// Returns the color of the red, green and blue `r`, `g` and `b`, each from 0
/// to 1, as the settings portal gives its `accent-color`, or null if any is
/// out of that range, which the portal gives for no accent.
pub fn colorFromUnit(r: f64, g: f64, b: f64) ?Color {
    var out: [3]u8 = undefined;
    for (&out, [3]f64{ r, g, b }) |*o, v| {
        if (!(v >= 0 and v <= 1)) return null;
        o.* = @intFromFloat(@round(v * 255));
    }
    return .{ .r = out[0], .g = out[1], .b = out[2] };
}

/// Returns the opaque color of a Windows COLORREF `colorref`, 0x00BBGGRR, as
/// `GetSysColor` gives it. The high byte is ignored, which holds the alpha of
/// the accent Windows keeps in the value `AccentColor` of DWM's registry key.
pub fn colorFromColorref(colorref: u32) Color {
    return .{
        .r = @truncate(colorref),
        .g = @truncate(colorref >> 8),
        .b = @truncate(colorref >> 16),
    };
}

/// Returns the text scale of Windows' `TextScaleFactor`, a percentage from
/// 100 to 225, or 1 if `percent` is out of that range.
pub fn textScaleFromPercent(percent: u32) f32 {
    if (percent < 100 or percent > 225) return 1;
    return @as(f32, @floatFromInt(percent)) / 100;
}

/// Returns the text scale of GNOME's `text-scaling-factor`, from 0.5 to 3, or
/// 1 if `factor` is out of that range.
pub fn textScaleFromFactor(factor: f64) f32 {
    if (!(factor >= 0.5 and factor <= 3)) return 1;
    return @floatCast(factor);
}

test "a portal's accent out of range is no accent" {
    try std.testing.expectEqual(Color{ .r = 0x35, .g = 0x84, .b = 0xe4 }, colorFromUnit(0.208, 0.518, 0.894).?);
    try std.testing.expectEqual(Color{ .r = 0, .g = 0, .b = 0xff }, colorFromUnit(0, 0, 1).?);
    try std.testing.expectEqual(null, colorFromUnit(-1, -1, -1));
    try std.testing.expectEqual(null, colorFromUnit(0.5, 1.5, 0.5));
    try std.testing.expectEqual(null, colorFromUnit(std.math.nan(f64), 0, 0));
}

test "Windows' colors and text scale" {
    try std.testing.expectEqual(Color{ .r = 0x00, .g = 0x78, .b = 0xd4 }, colorFromColorref(0x00d47800));
    try std.testing.expectEqual(Color{ .r = 0x00, .g = 0x78, .b = 0xd4 }, colorFromColorref(0xffd47800));
    try std.testing.expectEqual(1, textScaleFromPercent(100));
    try std.testing.expectEqual(2.25, textScaleFromPercent(225));
    try std.testing.expectEqual(1, textScaleFromPercent(0));
    try std.testing.expectEqual(1.5, textScaleFromFactor(1.5));
    try std.testing.expectEqual(1, textScaleFromFactor(0));
}

test "two appearances are equal by their values" {
    const a: SystemAppearance = .{ .accent = Color.red, .contrast = .high, .text_scale = 1.25 };
    try std.testing.expect(a.eql(a));
    try std.testing.expect(!a.eql(.{}));
    try std.testing.expect(!a.eql(.{ .accent = Color.red, .contrast = .high, .text_scale = 1 }));
}
