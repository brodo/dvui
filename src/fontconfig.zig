//! The system's fonts, found by fontconfig.
//!
//! The library is loaded with `dlopen` when it is first asked, so a program
//! builds without its headers and runs where it is not installed: there
//! `match` finds nothing.  It is asked on the thread that draws.
const std = @import("std");
const builtin = @import("builtin");

/// Whether this build can load fontconfig: it needs `dlopen`, so libc.
pub const supported = builtin.link_libc and switch (builtin.os.tag) {
    .linux, .freebsd, .netbsd, .openbsd, .dragonfly, .illumos, .macos => true,
    else => false,
};

const candidates: []const [:0]const u8 = switch (builtin.os.tag) {
    .macos => &.{
        "libfontconfig.1.dylib",
        "/opt/homebrew/lib/libfontconfig.1.dylib",
        "/usr/local/lib/libfontconfig.1.dylib",
        "/opt/local/lib/libfontconfig.1.dylib",
    },
    else => &.{ "libfontconfig.so.1", "libfontconfig.so" },
};

const FcBool = c_int;
const FcResult = c_int;
const FcResultMatch: FcResult = 0;
const FcMatchPattern: c_int = 0;
const FcTrue: FcBool = 1;
const Pattern = opaque {};
const CharSet = opaque {};
const Config = opaque {};

pub const weight_regular: c_int = 80;
pub const weight_semibold: c_int = 180;
pub const weight_bold: c_int = 200;
pub const slant_roman: c_int = 0;
pub const slant_italic: c_int = 100;

const Api = struct {
    FcInit: *const fn () callconv(.c) FcBool,
    FcPatternCreate: *const fn () callconv(.c) ?*Pattern,
    FcPatternDestroy: *const fn (*Pattern) callconv(.c) void,
    FcPatternAddString: *const fn (*Pattern, [*:0]const u8, [*:0]const u8) callconv(.c) FcBool,
    FcPatternAddInteger: *const fn (*Pattern, [*:0]const u8, c_int) callconv(.c) FcBool,
    FcPatternAddBool: *const fn (*Pattern, [*:0]const u8, FcBool) callconv(.c) FcBool,
    FcPatternAddCharSet: *const fn (*Pattern, [*:0]const u8, *const CharSet) callconv(.c) FcBool,
    FcPatternGetString: *const fn (*const Pattern, [*:0]const u8, c_int, *?[*:0]const u8) callconv(.c) FcResult,
    FcPatternGetInteger: *const fn (*const Pattern, [*:0]const u8, c_int, *c_int) callconv(.c) FcResult,
    FcPatternGetCharSet: *const fn (*const Pattern, [*:0]const u8, c_int, *?*CharSet) callconv(.c) FcResult,
    FcCharSetCreate: *const fn () callconv(.c) ?*CharSet,
    FcCharSetDestroy: *const fn (*CharSet) callconv(.c) void,
    FcCharSetAddChar: *const fn (*CharSet, u32) callconv(.c) FcBool,
    FcCharSetHasChar: *const fn (*const CharSet, u32) callconv(.c) FcBool,
    FcConfigSubstitute: *const fn (?*Config, *Pattern, c_int) callconv(.c) FcBool,
    FcDefaultSubstitute: *const fn (*Pattern) callconv(.c) void,
    FcFontMatch: *const fn (?*Config, *Pattern, *FcResult) callconv(.c) ?*Pattern,
};

var state: union(enum) { unloaded, failed, loaded: Api } = .unloaded;

fn api() ?*const Api {
    if (!supported) return null;
    switch (state) {
        .loaded => |*a| return a,
        .failed => return null,
        .unloaded => {},
    }
    state = .failed;
    var lib = for (candidates) |path| {
        break std.DynLib.openZ(path) catch continue;
    } else return null;
    var a: Api = undefined;
    const info = @typeInfo(Api).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        @field(a, name) = lib.lookup(T, name) orelse {
            lib.close();
            return null;
        };
    }
    if (a.FcInit() != FcTrue) {
        lib.close();
        return null;
    }
    // The library stays loaded: what it returned is in use until the process ends.
    state = .{ .loaded = a };
    return &state.loaded;
}

/// Whether fontconfig can be asked: it is loaded on the first call.
pub fn available() bool {
    return api() != null;
}

pub const Query = struct {
    /// The family asked for, or null for any.
    family: ?[]const u8 = null,
    /// A code point the font must have, or null for any.
    codepoint: ?u32 = null,
    bold: bool = false,
    italic: bool = false,
    /// True to ask for a font of colour glyphs, as of emoji.
    color: bool = false,
};

pub const Match = struct {
    /// The file of the font, in `buf`.
    path: [:0]const u8,
    /// The face within the file, of a collection.
    index: u32,
    /// The font's family, in `buf`.
    family: []const u8,
    bold: bool,
    italic: bool,
};

/// The system's font fontconfig gives for `query`, its strings copied into
/// `buf`.  With a family, null where the font fontconfig gives is of another
/// family, as it gives one for every name; with a code point, null where it
/// lacks it.
pub fn match(query: Query, buf: []u8) ?Match {
    const a = api() orelse return null;
    const pattern = a.FcPatternCreate() orelse return null;
    defer a.FcPatternDestroy(pattern);

    var name_z: [256]u8 = undefined;
    if (query.family) |family| {
        if (family.len >= name_z.len) return null;
        @memcpy(name_z[0..family.len], family);
        name_z[family.len] = 0;
        _ = a.FcPatternAddString(pattern, "family", name_z[0..family.len :0]);
    }
    if (query.codepoint) |cp| {
        const set = a.FcCharSetCreate() orelse return null;
        defer a.FcCharSetDestroy(set);
        _ = a.FcCharSetAddChar(set, cp);
        _ = a.FcPatternAddCharSet(pattern, "charset", set);
    }
    _ = a.FcPatternAddInteger(pattern, "weight", if (query.bold) weight_bold else weight_regular);
    _ = a.FcPatternAddInteger(pattern, "slant", if (query.italic) slant_italic else slant_roman);
    if (query.color) {
        _ = a.FcPatternAddBool(pattern, "color", FcTrue);
    } else {
        _ = a.FcPatternAddBool(pattern, "scalable", FcTrue);
    }
    _ = a.FcConfigSubstitute(null, pattern, FcMatchPattern);
    a.FcDefaultSubstitute(pattern);

    var result: FcResult = undefined;
    const found = a.FcFontMatch(null, pattern, &result) orelse return null;
    defer a.FcPatternDestroy(found);

    if (query.codepoint) |cp| {
        var set: ?*CharSet = null;
        if (a.FcPatternGetCharSet(found, "charset", 0, &set) != FcResultMatch) return null;
        if (a.FcCharSetHasChar(set.?, cp) != FcTrue) return null;
    }

    var file: ?[*:0]const u8 = null;
    if (a.FcPatternGetString(found, "file", 0, &file) != FcResultMatch) return null;
    var family: ?[*:0]const u8 = null;
    if (a.FcPatternGetString(found, "family", 0, &family) != FcResultMatch) return null;
    const file_s = std.mem.span(file.?);
    const family_s = std.mem.span(family.?);
    if (query.family) |want| {
        if (!std.ascii.eqlIgnoreCase(want, family_s)) return null;
    }
    if (file_s.len + 1 + family_s.len > buf.len) return null;
    @memcpy(buf[0..file_s.len], file_s);
    buf[file_s.len] = 0;
    const family_out = buf[file_s.len + 1 ..][0..family_s.len];
    @memcpy(family_out, family_s);

    var index: c_int = 0;
    _ = a.FcPatternGetInteger(found, "index", 0, &index);
    var weight: c_int = weight_regular;
    _ = a.FcPatternGetInteger(found, "weight", 0, &weight);
    var slant: c_int = slant_roman;
    _ = a.FcPatternGetInteger(found, "slant", 0, &slant);

    return .{
        .path = buf[0..file_s.len :0],
        .index = @intCast(@max(0, index)),
        .family = family_out,
        .bold = weight >= weight_semibold,
        .italic = slant != slant_roman,
    };
}
