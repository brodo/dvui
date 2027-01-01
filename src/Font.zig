const std = @import("std");
const dvui = @import("dvui.zig");
const c = dvui.c;

const Rect = dvui.Rect;
const Size = dvui.Size;

/// Font represents the parameters that dvui will try to satisfy when rendering
/// text.  A family is looked for among the fonts added to dvui, then among the
/// system's (`Cache.system_fonts`); where it is not found, dvui logs a warning
/// and uses the internal fallback font.  A code point the font lacks is drawn
/// from the families of `dvui.addFontFallback`, then from the system's fonts.
///
/// Usually specified with `find`:
/// const f: Font = .find(.{ .family = "Vera", .size = 12 });
///
/// To source a Font from the theme, use `theme`:
/// const f: Font = .theme(.mono);
/// const f = Font.theme(mono).larger(2);
const Font = @This();

pub const DefaultSize = 10;

pub const Error = error{FontError};
pub const NAME_MAX_LEN = 50;

pub fn array(s: []const u8) [NAME_MAX_LEN:0]u8 {
    var v: [NAME_MAX_LEN:0]u8 = @splat(0);
    @memcpy(v[0..s.len], s);
    return v;
}

pub fn string(s: *const [NAME_MAX_LEN:0]u8) [:0]const u8 {
    return std.mem.sliceTo(s, 0);
}

pub const Weight = enum {
    normal,
    bold,
};

pub const Style = enum {
    normal,
    italic,
};

pub const Underline = struct {
    /// Percent of font size, will always be at least 1 logical pixel
    thick: f32 = 0.1,
};

pub const Strike = struct {
    /// Percent of font size, will always be at least 1 logical pixel
    thick: f32 = 0.1,
};

/// Changing any of these might query for a font.
family: [NAME_MAX_LEN:0]u8 = @splat(0),

/// Height of a capital M in logical pixels.  After converting to physical
/// pixels, the font will have an integer M height <= size.
size: f32 = DefaultSize,
weight: Weight = .normal,
style: Style = .normal,

/// Can be changed for any font, no query.
line_height_factor: f32 = 1.2,
underline: ?Underline = null,
strike: ?Strike = null,
letter_spacing: f32 = 0.0,

pub const FindOptions = struct {
    family: []const u8,

    /// Height of capital M in logical pixels.
    size: f32 = DefaultSize,
    weight: Weight = .normal,
    style: Style = .normal,
    line_height_factor: f32 = 1.2,
};

pub fn find(opts: FindOptions) Font {
    return (Font{}).withFamily(opts.family).withSize(opts.size).withWeight(opts.weight).withStyle(opts.style).withLineHeight(opts.line_height_factor);
}

pub const ThemeFontName = enum {
    body,
    heading,
    title,
    mono,
};

pub fn theme(which: ThemeFontName) Font {
    switch (which) {
        .body => return dvui.themeGet().font_body,
        .heading => return dvui.themeGet().font_heading,
        .title => return dvui.themeGet().font_title,
        .mono => return dvui.themeGet().font_mono,
    }
}

pub fn withFamily(self: Font, n: []const u8) Font {
    var r: Font = self;
    r.family = array(n);
    return r;
}

pub fn withSize(self: Font, s: f32) Font {
    var r = self;
    r.size = s;
    return r;
}

pub fn larger(self: Font, ds: f32) Font {
    var r = self;
    r.size += ds;
    return r;
}

pub fn withWeight(self: Font, w: Weight) Font {
    var r = self;
    r.weight = w;
    return r;
}

pub fn withStyle(self: Font, s: Style) Font {
    var r = self;
    r.style = s;
    return r;
}

pub fn withLineHeight(self: Font, factor: f32) Font {
    var r = self;
    r.line_height_factor = factor;
    return r;
}

pub fn withUnderline(self: Font, underline: ?Underline) Font {
    var r = self;
    r.underline = underline;
    return r;
}

pub fn withStrike(self: Font, strike: ?Strike) Font {
    var r = self;
    r.strike = strike;
    return r;
}

pub fn withLetterSpacing(self: Font, letter_spacing: f32) Font {
    var r = self;
    r.letter_spacing = letter_spacing;
    return r;
}

pub fn familyName(self: *const Font) []const u8 {
    return string(&self.family);
}

pub fn name(self: *const Font, allocator: std.mem.Allocator) []const u8 {
    const weight = switch (self.weight) {
        .normal => "",
        .bold => " Bold",
    };
    const style = switch (self.style) {
        .normal => "",
        .italic => " Italic",
    };
    return std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ self.familyName(), weight, style }) catch "OOM";
}

/// Name of underlying Font.Entry.  Might be synthesized or fallback (in that
/// case findSource returns null).
///
/// Slice is invalidated if that entry is removed.
///
/// Only valid between Window.begin/end
pub fn nameEntry(self: *const Font) []const u8 {
    const entry = dvui.fontCacheGet(self.*) catch return "nameEntry: Error";
    return entry.name;
}

pub fn format(self: *const Font, writer: *std.Io.Writer) !void {
    const weight = switch (self.weight) {
        .normal => "",
        .bold => " Bold",
    };
    const style = switch (self.style) {
        .normal => "",
        .italic => " Italic",
    };
    try writer.print("{s}{s}{s} {d}", .{ self.familyName(), weight, style, self.size });
}

/// Fonts that hash the same value use the same glyphs (same Font.Entry).
pub fn hash(self: *const Font) u64 {
    var h = dvui.Hasher.init(0);
    h.update(&self.family);
    h.update(std.mem.asBytes(&self.size));
    h.update(std.mem.asBytes(&self.weight));
    h.update(std.mem.asBytes(&self.style));
    return h.final();
}

/// Only valid between Window.begin/end
pub fn findSource(self: *const Font) ?Source {
    const cw = dvui.currentWindow();
    return cw.fonts.findSource(self.*).@"0";
}

pub const Source = struct {
    family: [NAME_MAX_LEN:0]u8 = @splat(0),
    size: f32 = 0, // zero means this source can be any size
    weight: Weight = .normal,
    style: Style = .normal,

    bytes: []const u8, // points to ttf bytes
    /// If not null, this will be used to free ttf_bytes.
    allocator: ?std.mem.Allocator = null,
    /// The face within `bytes`, of a collection (.ttc); FreeType also takes
    /// a named instance of a variable font in its upper 16 bits.
    index: u32 = 0,

    pub fn familyName(self: *const Source) []const u8 {
        return string(&self.family);
    }

    pub fn name(self: *const Source, allocator: std.mem.Allocator) []const u8 {
        const weight = switch (self.weight) {
            .normal => "",
            .bold => " Bold",
        };
        const style = switch (self.style) {
            .normal => "",
            .italic => " Italic",
        };
        return std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ self.familyName(), weight, style }) catch "OOM";
    }

    /// Return a Font that will render from this source.
    pub fn font(self: *const Source) Font {
        return .{
            .family = self.family,
            .weight = self.weight,
            .style = self.style,
        };
    }

    pub fn deinit(self: *Source) void {
        defer self.* = undefined;
        if (self.allocator) |alloc| {
            alloc.free(self.bytes);
        }
    }

    pub const fallback = Source{
        .family = array("Vera"),
        .bytes = @embedFile("fonts/bitstream-vera/Vera.ttf"),
    };
};

pub fn textHeight(self: Font) f32 {
    return self.sizeM(1, 1).h;
}

pub fn lineHeight(self: Font) f32 {
    return self.textHeight() * self.line_height_factor;
}

pub fn sizeM(self: Font, wide: f32, tall: f32) Size {
    const msize = self.textSize("M").size;
    return .{ .w = msize.w * wide, .h = msize.h * tall };
}

/// Handles multiple lines.
///
/// Only valid between `Window.begin`and `Window.end`.
pub fn textSize(self: Font, text: []const u8) TextSize {
    if (text.len == 0) {
        // just want the normal text height
        return .{ .size = .{ .w = 0, .h = self.textHeight() } };
    }

    var ret: TextSize = .{};

    var end: usize = 0;
    while (end < text.len) {
        var end_idx: usize = undefined;
        var s = self.textSizeEx(text[end..], .{ .end_idx = &end_idx, .end_metric = .before });

        if (self.line_height_factor < 1.0) {
            s.size.h *= self.line_height_factor;
        }

        if (end == 0) {
            // first line
            ret = s;
        } else {
            ret.size.h += s.size.h;

            if (self.line_height_factor >= 1.0) {
                ret.size.h += s.size.h * (self.line_height_factor - 1.0);
            }

            // ignore bleed between lines, but update bottom bleed
            ret.bleed.h = s.bleed.h;

            // this assumes left alignment for the lines
            ret.bleed.x = @max(ret.bleed.x, s.bleed.x);

            const max_bleed = @max(ret.size.w + ret.bleed.w, s.size.w + s.bleed.w);
            ret.size.w = @max(ret.size.w, s.size.w);
            ret.bleed.w = max_bleed - ret.size.w;
        }

        end += end_idx;
    }

    return ret;
}

pub const EndMetric = enum {
    before, // end_idx stops before text goes past max_width
    nearest, // end_idx stops at start of character closest to max_width
};

pub const TextSizeOptions = struct {
    max_width: ?f32 = null,
    end_idx: ?*usize = null,
    end_metric: EndMetric = .before,
    kerning: ?bool = null,
    kern_in: ?[]u32 = null,
    kern_out: ?[]u32 = null,
    ascent_out: ?*f32 = null,
};

pub const TextSize = struct {
    /// Logical size of the glyphs. Some parts of glyphs might draw outside, that info is in `bleed`.
    ///
    /// Usually you want this, but `visual` will pad by `bleed` to give the full visual size.
    size: Size = .{},

    /// How much the glyphs would draw outside the logical `size` on each edge.
    /// * bleed values are never negative
    /// * x > 0 usually means the first glyph had a negative left bearing (like "j")
    /// * y > 0 usually means diacritical or accent marks (like "É")
    /// * w > 0 is rare, sometimes a glyph like underscore extends a bit beyond its advance
    /// * h > 0 is rare, a glyph like vertical bar extending just below the font descent
    bleed: Rect = .{},

    /// Size of the text ignoring glyphs drawing outside normal boundaries.
    pub fn visual(self: *const TextSize) Size {
        return self.size.pad(self.bleed);
    }

    pub fn scale(self: *const TextSize, s: f32) TextSize {
        return .{
            .size = self.size.scale(s, Size),
            .bleed = self.bleed.scale(s, Rect),
        };
    }
};

/// textSizeEx always stops at a newline, use textSize to get multiline sizes
///
/// Only valid between `Window.begin`and `Window.end`.
pub fn textSizeEx(self: Font, text: []const u8, opts: TextSizeOptions) TextSize {
    // ask for a font that matches the natural display pixels so we get a more
    // accurate size
    const ss = dvui.parentGet().screenRectScale(Rect{}).s;
    const ask_size = self.size * ss;

    // set some reasonable defaults in case things go bad
    if (opts.ascent_out) |ao| ao.* = 10;
    if (opts.end_idx) |endout| endout.* = text.len;
    if (ask_size == 0.0) {
        // early out here so we don't try to divide by zero later
        if (opts.ascent_out) |ao| ao.* = 0;
        return .{};
    }

    const sized_font = self.withSize(ask_size);

    const cw = dvui.currentWindow();

    // might give us a slightly smaller font
    const fce = dvui.fontCacheGet(sized_font) catch return .{ .size = .{ .w = 10, .h = 10 } };

    // this must be synced with dvui.renderText()
    const target_fraction = if (cw.snap_to_pixels) 1.0 / ss else self.size / fce.em_height;

    var options = opts;
    if (opts.max_width) |mwidth| {
        // convert max_width into font units
        options.max_width = mwidth / target_fraction;
    }
    options.kerning = opts.kerning orelse cw.kerning;

    var s = fce.textSizeRaw(cw.gpa, text, options, self.letter_spacing) catch return .{ .size = .{ .w = 10, .h = 10 } };

    if (opts.ascent_out) |ao| {
        ao.* = fce.ascent;
        if (self.line_height_factor < 1.0) {
            ao.* = @round(ao.* * self.line_height_factor);
        }
        ao.* *= target_fraction;
    }

    // convert size back from font units
    return s.scale(target_fraction);
}

pub const Cache = @import("FontCache.zig");

pub const FreeType = struct {
    pub const OpenFlags = packed struct(c_int) {
        memory: bool = false,
        stream: bool = false,
        path: bool = false,
        driver: bool = false,
        params: bool = false,
        _padding: u27 = 0,
    };

    pub const LoadFlags = packed struct(c_int) {
        no_scale: bool = false,
        no_hinting: bool = false,
        render: bool = false,
        no_bitmap: bool = false,
        vertical_layout: bool = false,
        force_autohint: bool = false,
        crop_bitmap: bool = false,
        pedantic: bool = false,
        ignore_global_advance_with: bool = false,
        no_recurse: bool = false,
        ignore_transform: bool = false,
        monochrome: bool = false,
        linear_design: bool = false,
        no_autohint: bool = false,
        _padding: u1 = 0,
        target_normal: bool = false,
        target_light: bool = false,
        target_mono: bool = false,
        target_lcd: bool = false,
        target_lcd_v: bool = false,
        color: bool = false,
        compute_metrics: bool = false,
        bitmap_metrics_only: bool = false,
        _padding0: u9 = 0,
    };

    /// Load flags for every glyph: the slot is loaded hinted and rasterized by
    /// `Entry.loadGlyph`.  Forcing the autohinter is what makes small text crisp
    /// under `snap_to_pixels` — with its native hinting, Vera leaves vertical
    /// stems straddling two pixel columns at UI sizes (two grey columns, no
    /// solid one), while the autohinter grid-fits them.
    pub const glyph_load_flags: LoadFlags = .{ .force_autohint = true };

    pub fn intToError(err: c_int) !void {
        return switch (err) {
            c.FT_Err_Ok => {},
            c.FT_Err_Cannot_Open_Resource => error.CannotOpenResource,
            c.FT_Err_Unknown_File_Format => error.UnknownFileFormat,
            c.FT_Err_Invalid_File_Format => error.InvalidFileFormat,
            c.FT_Err_Invalid_Version => error.InvalidVersion,
            c.FT_Err_Lower_Module_Version => error.LowerModuleVersion,
            c.FT_Err_Invalid_Argument => error.InvalidArgument,
            c.FT_Err_Unimplemented_Feature => error.UnimplementedFeature,
            c.FT_Err_Invalid_Table => error.InvalidTable,
            c.FT_Err_Invalid_Offset => error.InvalidOffset,
            c.FT_Err_Array_Too_Large => error.ArrayTooLarge,
            c.FT_Err_Missing_Module => error.MissingModule,
            c.FT_Err_Missing_Property => error.MissingProperty,
            c.FT_Err_Invalid_Glyph_Index => error.InvalidGlyphIndex,
            c.FT_Err_Invalid_Character_Code => error.InvalidCharacterCode,
            c.FT_Err_Invalid_Glyph_Format => error.InvalidGlyphFormat,
            c.FT_Err_Cannot_Render_Glyph => error.CannotRenderGlyph,
            c.FT_Err_Invalid_Outline => error.InvalidOutline,
            c.FT_Err_Invalid_Composite => error.InvalidComposite,
            c.FT_Err_Too_Many_Hints => error.TooManyHints,
            c.FT_Err_Invalid_Pixel_Size => error.InvalidPixelSize,
            c.FT_Err_Invalid_Handle => error.InvalidHandle,
            c.FT_Err_Invalid_Library_Handle => error.InvalidLibraryHandle,
            c.FT_Err_Invalid_Driver_Handle => error.InvalidDriverHandle,
            c.FT_Err_Invalid_Face_Handle => error.InvalidFaceHandle,
            c.FT_Err_Invalid_Size_Handle => error.InvalidSizeHandle,
            c.FT_Err_Invalid_Slot_Handle => error.InvalidSlotHandle,
            c.FT_Err_Invalid_CharMap_Handle => error.InvalidCharMapHandle,
            c.FT_Err_Invalid_Cache_Handle => error.InvalidCacheHandle,
            c.FT_Err_Invalid_Stream_Handle => error.InvalidStreamHandle,
            c.FT_Err_Too_Many_Drivers => error.TooManyDrivers,
            c.FT_Err_Too_Many_Extensions => error.TooManyExtensions,
            c.FT_Err_Out_Of_Memory => error.OutOfMemory,
            c.FT_Err_Unlisted_Object => error.UnlistedObject,
            c.FT_Err_Cannot_Open_Stream => error.CannotOpenStream,
            c.FT_Err_Invalid_Stream_Seek => error.InvalidStreamSeek,
            c.FT_Err_Invalid_Stream_Skip => error.InvalidStreamSkip,
            c.FT_Err_Invalid_Stream_Read => error.InvalidStreamRead,
            c.FT_Err_Invalid_Stream_Operation => error.InvalidStreamOperation,
            c.FT_Err_Invalid_Frame_Operation => error.InvalidFrameOperation,
            c.FT_Err_Nested_Frame_Access => error.NestedFrameAccess,
            c.FT_Err_Invalid_Frame_Read => error.InvalidFrameRead,
            c.FT_Err_Raster_Uninitialized => error.RasterUninitialized,
            c.FT_Err_Raster_Corrupted => error.RasterCorrupted,
            c.FT_Err_Raster_Overflow => error.RasterOverflow,
            c.FT_Err_Raster_Negative_Height => error.RasterNegativeHeight,
            c.FT_Err_Too_Many_Caches => error.TooManyCaches,
            c.FT_Err_Invalid_Opcode => error.InvalidOpcode,
            c.FT_Err_Too_Few_Arguments => error.TooFewArguments,
            c.FT_Err_Stack_Overflow => error.StackOverflow,
            c.FT_Err_Code_Overflow => error.CodeOverflow,
            c.FT_Err_Bad_Argument => error.BadArgument,
            c.FT_Err_Divide_By_Zero => error.DivideByZero,
            c.FT_Err_Invalid_Reference => error.InvalidReference,
            c.FT_Err_Debug_OpCode => error.DebugOpCode,
            c.FT_Err_ENDF_In_Exec_Stream => error.ENDFInExecStream,
            c.FT_Err_Nested_DEFS => error.NestedDEFS,
            c.FT_Err_Invalid_CodeRange => error.InvalidCodeRange,
            c.FT_Err_Execution_Too_Long => error.ExecutionTooLong,
            c.FT_Err_Too_Many_Function_Defs => error.TooManyFunctionDefs,
            c.FT_Err_Too_Many_Instruction_Defs => error.TooManyInstructionDefs,
            c.FT_Err_Table_Missing => error.TableMissing,
            c.FT_Err_Horiz_Header_Missing => error.HorizHeaderMissing,
            c.FT_Err_Locations_Missing => error.LocationsMissing,
            c.FT_Err_Name_Table_Missing => error.NameTableMissing,
            c.FT_Err_CMap_Table_Missing => error.CMapTableMissing,
            c.FT_Err_Hmtx_Table_Missing => error.HmtxTableMissing,
            c.FT_Err_Post_Table_Missing => error.PostTableMissing,
            c.FT_Err_Invalid_Horiz_Metrics => error.InvalidHorizMetrics,
            c.FT_Err_Invalid_CharMap_Format => error.InvalidCharMapFormat,
            c.FT_Err_Invalid_PPem => error.InvalidPPem,
            c.FT_Err_Invalid_Vert_Metrics => error.InvalidVertMetrics,
            c.FT_Err_Could_Not_Find_Context => error.CouldNotFindContext,
            c.FT_Err_Invalid_Post_Table_Format => error.InvalidPostTableFormat,
            c.FT_Err_Invalid_Post_Table => error.InvalidPostTable,
            c.FT_Err_Syntax_Error => error.Syntax,
            c.FT_Err_Stack_Underflow => error.StackUnderflow,
            c.FT_Err_Ignore => error.Ignore,
            c.FT_Err_No_Unicode_Glyph_Name => error.NoUnicodeGlyphName,
            c.FT_Err_Missing_Startfont_Field => error.MissingStartfontField,
            c.FT_Err_Missing_Font_Field => error.MissingFontField,
            c.FT_Err_Missing_Size_Field => error.MissingSizeField,
            c.FT_Err_Missing_Fontboundingbox_Field => error.MissingFontboundingboxField,
            c.FT_Err_Missing_Chars_Field => error.MissingCharsField,
            c.FT_Err_Missing_Startchar_Field => error.MissingStartcharField,
            c.FT_Err_Missing_Encoding_Field => error.MissingEncodingField,
            c.FT_Err_Missing_Bbx_Field => error.MissingBbxField,
            c.FT_Err_Bbx_Too_Big => error.BbxTooBig,
            c.FT_Err_Corrupted_Font_Header => error.CorruptedFontHeader,
            c.FT_Err_Corrupted_Font_Glyphs => error.CorruptedFontGlyphs,
            else => unreachable,
        };
    }
};

test {
    @import("std").testing.refAllDecls(@This());
}

const ShapeTest = struct {
    const font: Font = .{ .family = array("Vera"), .size = 20 };
    var checked = false;

    /// Returns the width of ASCII `text` as it was measured before text was
    /// shaped: each code point with its own glyph, kerned by the font's
    /// table, in the font's pixels, which are snapped if `snap` is true.
    fn unshapedWidth(fce: *Cache.Entry, text: []const u8, snap: bool) !f32 {
        const gpa = dvui.currentWindow().gpa;
        var x: f32 = 0;
        var minx: f32 = 0;
        var maxx: f32 = 0;
        var last: u32 = 0;
        for (text) |b| {
            if (last != 0) {
                const kk = fce.kern(last, b);
                x += if (snap) @round(kk) else kk;
            }
            const gi = try fce.glyphInfoGet(gpa, b);
            const adv = if (snap) @round(gi.advance) else gi.advance;
            minx = @min(minx, x + gi.leftBearing);
            maxx = @max(maxx, x + gi.leftBearing + gi.w);
            maxx = @max(maxx, x + adv);
            x += adv;
            last = b;
        }
        return maxx - minx;
    }

    fn frame() !dvui.App.Result {
        if (!checked) {
            checked = true;
            const t = std.testing;
            // ASCII is measured as before, glyph by glyph with the font's kerning
            const ss = dvui.parentGet().screenRectScale(Rect{}).s;
            const snap = dvui.snapToPixels();
            // the entry `textSizeEx` measures with, and how it scales from its pixels
            const sized = try dvui.fontCacheGet(font.withSize(font.size * ss));
            const fraction = if (snap) 1 / ss else font.size / sized.em_height;
            for ([_][]const u8{ "Hello", "AVATAR To", "Wavy" }) |text| {
                const expected = try unshapedWidth(sized, text, snap) * fraction;
                try t.expectApproxEqAbs(expected, font.textSize(text).size.w, 0.001);
            }

            // a measure never ends inside a grapheme cluster
            const zoe = "Zoe\u{308}";
            const before = font.textSize("Zo").size.w;
            const whole = font.textSize(zoe).size.w;
            var w = before;
            while (w <= whole + 1) : (w += 0.25) {
                for ([_]EndMetric{ .before, .nearest }) |metric| {
                    var end: usize = undefined;
                    _ = font.textSizeEx(zoe, .{ .max_width = w, .end_idx = &end, .end_metric = metric });
                    try t.expect(end == 0 or end == 1 or end == 2 or end == zoe.len);
                }
            }

            if (dvui.useHarfBuzz) {
                // HarfBuzz composes e and a combining acute accent into the
                // é the font has, so it measures as é
                try t.expectEqual(font.textSize("\u{e9}").size.w, font.textSize("e\u{301}").size.w);
                // a shaped run measures what it draws, its pieces' advances
                const text = "Zoe\u{308} na\u{ef}ve";
                var it = sized.pieces(dvui.currentWindow().gpa, text, .{});
                var x: f32 = 0;
                var n: usize = 0;
                while (try it.next()) |piece| : (n += 1) {
                    x += if (snap) @round(piece.kern) + @round(piece.advance) else piece.kern + piece.advance;
                }
                try t.expectEqual(9, n);
                try t.expectApproxEqAbs(x * fraction, font.textSize(text).size.w, 2);
            }
        }

        var box = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both, .background = true, .style = .window });
        defer box.deinit();
        dvui.labelNoFmt(@src(), "Zoe\u{308} e\u{301} AVATAR", .{}, .{ .font = font });
        return .ok;
    }
};

test "text is shaped, measured by grapheme clusters, and ASCII as before" {
    var t = try dvui.testing.init(.{ .window_size = .{ .w = 400, .h = 120 } });
    defer t.deinit();
    ShapeTest.checked = false;

    try dvui.testing.settle(ShapeTest.frame);
    try std.testing.expect(ShapeTest.checked);
}

const FallbackTest = struct {
    const latin = "FallbackTestLatin";
    const korean = "FallbackTestKorean";
    const font: Font = .{ .family = array(latin), .size = 20 };
    const line = "Latin 한국어";

    fn glyph(codepoint: u32) !Cache.Entry.GlyphInfo {
        const fce = try dvui.fontCacheGet(font);
        return fce.glyphInfoGet(dvui.currentWindow().gpa, codepoint);
    }

    fn same(a: Cache.Entry.GlyphInfo, b: Cache.Entry.GlyphInfo) bool {
        return a.face == b.face and a.glyph == b.glyph;
    }

    var without: Size = .{};
    var with: Size = .{};
    var checked = false;

    fn frame() !dvui.App.Result {
        if (font.findSource() == null) {
            try dvui.addFont(latin, @embedFile("fonts/bitstream-vera/Vera.ttf"), null);
            try dvui.addFont(korean, @embedFile("fonts/NotoSansKR-Regular.ttf"), null);
        }
        if (!checked) {
            checked = true;
            // Vera has no Hangul: without a fallback it is the replacement character
            const replacement = try glyph(std.unicode.replacement_character);
            try std.testing.expect(same(try glyph('한'), replacement));
            try std.testing.expectEqual(0, (try glyph('A')).face);
            without = font.textSize(line).size;

            // the fallback is asked once it is added, and the entries found without it are dropped
            try dvui.addFontFallback(korean);
            try dvui.addFontFallback(korean);
            try std.testing.expectEqual(1, dvui.currentWindow().fonts.fallbacks.items.len);
            const han = try glyph('한');
            try std.testing.expectEqual(1, han.face);
            try std.testing.expect(han.w > 0 and han.glyph != 0);
            try std.testing.expectEqual(0, (try glyph('A')).face);
            // a code point neither font has is the replacement character still
            try std.testing.expect(same(try glyph(0x0F40), try glyph(std.unicode.replacement_character)));
            // a default ignorable neither has is drawn as nothing
            const tag = try glyph(0xE0041);
            try std.testing.expectEqual(0, tag.advance);
            try std.testing.expectEqual(Cache.Entry.no_glyph, tag.glyph);
            // no kerning between glyphs of two faces
            try std.testing.expectEqual(0, (try dvui.fontCacheGet(font)).kern('A', '한'));
            with = font.textSize(line).size;
        }

        var box = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both, .background = true, .style = .window });
        defer box.deinit();
        dvui.labelNoFmt(@src(), line, .{}, .{ .font = font });
        dvui.labelNoFmt(@src(), "a\u{E0041}b", .{}, .{ .font = font });
        return .ok;
    }
};

test "a code point a font lacks is drawn from the next font" {
    var t = try dvui.testing.init(.{ .window_size = .{ .w = 400, .h = 120 } });
    defer t.deinit();
    FallbackTest.checked = false;

    try dvui.testing.settle(FallbackTest.frame);
    try std.testing.expect(FallbackTest.checked);
    // the line is measured with the glyphs it is drawn with, Hangul's, not the replacement's
    try std.testing.expect(FallbackTest.with.w != FallbackTest.without.w);
    try std.testing.expect(FallbackTest.with.w > 0);
}

const SystemTest = struct {
    const line = "Latin Ελληνικά 日本語 한국어";
    var checked = false;
    var system_family: [NAME_MAX_LEN:0]u8 = @splat(0);

    fn frame() !dvui.App.Result {
        const font: Font = Font.theme(.body).withSize(20);
        if (!checked) {
            checked = true;
            const fce = try dvui.fontCacheGet(font);
            const gpa = dvui.currentWindow().gpa;
            const replacement = try fce.glyphInfoGet(gpa, std.unicode.replacement_character);
            var faces: u32 = 0;
            var it = std.unicode.Utf8View.initUnchecked(line).iterator();
            while (it.nextCodepoint()) |cp| {
                if (cp == ' ') continue;
                const gi = try fce.glyphInfoGet(gpa, cp);
                if (gi.face == replacement.face and gi.glyph == replacement.glyph) {
                    std.debug.print("U+{X} is not in the system's fonts\n", .{cp});
                    return error.TestUnexpectedResult;
                }
                try std.testing.expect(gi.w > 0);
                faces = @max(faces, gi.face);
            }
            // Vera has no kana, kanji nor Hangul
            try std.testing.expect(faces > 0);
            // measured as drawn
            try std.testing.expect(font.textSize("日本語").size.w > 0);

            // a family that was not added is found among the system's fonts
            var buf: [4096]u8 = undefined;
            const m = @import("fontconfig.zig").match(.{ .codepoint = '日' }, &buf).?;
            system_family = array(m.family[0..@min(m.family.len, NAME_MAX_LEN)]);
            const system_font: Font = .{ .family = system_family, .size = 20 };
            const entry = try dvui.fontCacheGet(system_font);
            try std.testing.expect(std.mem.startsWith(u8, entry.name, string(&system_family)));
        }

        var box = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both, .background = true, .style = .window });
        defer box.deinit();
        dvui.labelNoFmt(@src(), line, .{}, .{ .font = font });
        return .ok;
    }
};

test "a line of Latin, Greek, Japanese and Korean is drawn with the system's fonts" {
    if (!@import("fontconfig.zig").available()) return error.SkipZigTest;
    var t = try dvui.testing.init(.{ .window_size = .{ .w = 500, .h = 80 }, .system_fonts = true });
    defer t.deinit();
    SystemTest.checked = false;

    try dvui.testing.settle(SystemTest.frame);
    try std.testing.expect(SystemTest.checked);
}

const EmojiTest = struct {
    /// Ten emoji between words: one of a code point each, a heart asked as an
    /// emoji by U+FE0F, a family joined by ZWJ and a flag of two regional indicators.
    const line = "one \u{1F600} two \u{1F389} three \u{1F44D} four \u{1F680} five \u{2764}\u{FE0F} six " ++
        "\u{1F431} seven \u{1F30D} eight \u{1F355} nine \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} ten " ++
        "\u{1F1E9}\u{1F1EA} end";
    const font: Font = .{ .family = array("Vera Sans"), .size = 20 };
    var checked = false;
    var colour_glyphs: usize = 0;

    /// True if `p` is a pixel of colour, far from grey, and mostly opaque.
    fn coloured(p: dvui.Color.PMA) bool {
        const hi = @max(p.r, p.g, p.b);
        const lo = @min(p.r, p.g, p.b);
        return p.a > 128 and hi - lo > 64;
    }

    fn frame() !dvui.App.Result {
        var box = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both, .background = true, .style = .window });
        // the whole line selected, as a selection by the mouse or by Ctrl+A draws it
        try dvui.renderText(.{
            .font = font,
            .text = line,
            .rs = box.data().contentRectScale(),
            .color = .black,
            .sel_start = 0,
            .sel_end = line.len,
        });
        box.deinit();

        if (!checked) {
            checked = true;
            const cw = dvui.currentWindow();
            const gpa = cw.gpa;
            const fce = try dvui.fontCacheGet(font);
            var glyphs = fce.pieces(gpa, line, .{});
            while (try glyphs.next()) |_| {}
            // the atlas the glyphs are drawn from, as `renderText` makes it
            const atlas = try fce.getTextureAtlas(gpa, cw.backend);
            const pixels: [*]const dvui.Color.PMA = @ptrCast(@alignCast(atlas.ptr));
            var it = fce.pieces(gpa, line, .{});
            colour_glyphs = 0;
            var coloured_glyphs: usize = 0;
            while (try it.next()) |piece| {
                if (piece.glyphs.len != 1 or !piece.glyphs[0].gi.colour) continue;
                const gi = piece.glyphs[0].gi;
                colour_glyphs += 1;
                // scaled to the line, not drawn at the size of the font's bitmaps
                try std.testing.expect(gi.h > 0 and gi.h <= fce.height + 1);
                try std.testing.expect(gi.w > 0 and gi.w <= 2 * fce.height);
                // drawn in its colours into the atlas; Noto's family is grey, the others are of colour
                const x0: usize = @intFromFloat(gi.uv[0] * @as(f32, @floatFromInt(atlas.width)));
                const y0: usize = @intFromFloat(gi.uv[1] * @as(f32, @floatFromInt(atlas.height)));
                var opaque_found = false;
                var colour_found = false;
                for (0..@intFromFloat(gi.h)) |y| for (0..@intFromFloat(gi.w)) |x| {
                    const p = pixels[(y0 + y) * atlas.width + x0 + x];
                    if (p.a > 128) opaque_found = true;
                    if (coloured(p)) colour_found = true;
                };
                try std.testing.expect(opaque_found);
                if (colour_found) coloured_glyphs += 1;
            }
            try std.testing.expect(coloured_glyphs >= 9);
            // the line is as tall as one of text alone, but for the rounding of the emoji's pixels
            try std.testing.expectApproxEqAbs(font.textSize("one two").size.h, font.textSize(line).size.h, 1);
        }
        return .ok;
    }
};

test "a line with ten emoji between words is drawn in their colours and selected" {
    if (!dvui.useFreeType or !dvui.useStbImage or !@import("fontconfig.zig").available()) return error.SkipZigTest;
    var buf: [4096]u8 = undefined;
    const m = @import("fontconfig.zig").match(.{ .codepoint = 0x1F600, .color = true }, &buf) orelse
        return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const file = std.Io.Dir.cwd().readFileAlloc(std.testing.io, m.path, gpa, .limited(256 << 20)) catch
        return error.SkipZigTest;
    defer std.testing.allocator.free(file);
    if (@import("colorbitmap.zig").find(file, m.index) == null) {
        std.debug.print("skipped: {s} has no colour bitmaps\n", .{m.path});
        return error.SkipZigTest;
    }

    var t = try dvui.testing.init(.{ .window_size = .{ .w = 900, .h = 80 }, .system_fonts = true });
    defer t.deinit();
    EmojiTest.checked = false;

    try dvui.testing.settle(EmojiTest.frame);
    try std.testing.expect(EmojiTest.checked);
    try std.testing.expectEqual(10, EmojiTest.colour_glyphs);
}

test "DOCIMG synthetic bold from a family with only a regular face" {
    var t = try dvui.testing.init(.{ .window_size = .{ .w = 680, .h = 150 } });
    defer t.deinit();

    const T = struct {
        const family = "SyntheticBoldTest";
        const regular_font: Font = .{ .family = array("Vera Sans"), .size = 20 };
        const synthetic_font: Font = .{ .family = array(family), .size = 20, .weight = .bold };
        const raster = if (dvui.useFreeType) "FreeType" else "stb_truetype";
        var regular: Size = .{};
        var synthetic: Size = .{};

        fn frame() !dvui.App.Result {
            if (synthetic_font.withWeight(.normal).findSource() == null) try dvui.addFont(family, @embedFile("fonts/bitstream-vera/Vera.ttf"), null);
            regular = regular_font.textSize("Bold").size;
            synthetic = synthetic_font.textSize("Bold").size;

            var box = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both, .background = true, .style = .window });
            defer box.deinit();
            dvui.label(@src(), "Hello World: Regular ({s})", .{raster}, .{ .font = regular_font });
            dvui.label(@src(), "Hello World: Bold fontface ({s})", .{raster}, .{ .font = regular_font.withWeight(.bold) });
            dvui.label(@src(), "Hello World: Bold synthetic ({s})", .{raster}, .{ .font = synthetic_font });
            return .ok;
        }
    };

    try dvui.testing.settle(T.frame);
    try t.saveImage(T.frame, null, "Font-synthetic-bold.png");

    // synthetic bold should be wider but not taller
    try std.testing.expect(T.synthetic.w > T.regular.w);
    try std.testing.expectEqual(T.regular.h, T.synthetic.h);
}
