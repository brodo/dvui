const std = @import("std");
const dvui = @import("dvui.zig");
const Font = @import("Font.zig");
const fontconfig = @import("fontconfig.zig");
const c = dvui.c;

const Size = dvui.Size;
const Texture = dvui.Texture;
const Backend = dvui.Backend;

const Source = Font.Source;
const FreeType = Font.FreeType;
const Error = Font.Error;

const impl: enum { FreeType, STB } = if (dvui.useFreeType) .FreeType else .STB;

/// True if the PNGs of CBDT and sbix are drawn: with FreeType, by stb_image.
const colour_bitmaps = impl == .FreeType and dvui.useStbImage;
const colorbitmap = @import("colorbitmap.zig");

const Cache = @This();

database: std.ArrayList(Source) = .empty,
cache: dvui.TrackingAutoHashMap(u64, Entry, .get_and_put, void) = .empty,

/// Families asked in order for a code point a font lacks, after its own and
/// before the system's fonts, each in the font's weight and style.  A family
/// is found as a font's is: in `database`, and else among the system's fonts.
/// Add with `dvui.addFontFallback`.
fallbacks: std.ArrayList([Font.NAME_MAX_LEN:0]u8) = .empty,

/// Whether the system's fonts are read, by fontconfig where it can be loaded
/// (`fontconfig.supported`): a font whose family is not in `database` is
/// looked for among them, and a code point neither a font nor `fallbacks`
/// hold is drawn from the system's font fontconfig gives for it.  A font
/// read is added to `database`, once.
system_fonts: bool = fontconfig.supported,

/// What the system answered for each question, by `systemKey`: an index into
/// `database`, or null where it had no font.
system_answers: std.AutoHashMapUnmanaged(u64, ?u32) = .empty,
/// The index into `database` of each file of the system read, by its path and face.
system_files: std.AutoHashMapUnmanaged(u64, u32) = .empty,

pub fn deinit(self: *Cache, gpa: std.mem.Allocator, backend: Backend) void {
    defer self.* = undefined;
    var it = self.cache.iterator();
    while (it.next()) |item| {
        item.value_ptr.deinit(gpa, backend);
    }
    self.cache.deinit(gpa);

    for (self.database.items) |*source| {
        if (source.allocator) |a| {
            a.free(source.bytes);
        }
    }
    self.database.deinit(gpa);
    self.fallbacks.deinit(gpa);
    self.system_answers.deinit(gpa);
    self.system_files.deinit(gpa);
}

/// Ask `family` for the code points a font lacks, after the families added
/// before it, and drop the entries, whose glyphs were found without it.  A
/// family that is there already keeps its place.
pub fn fallbackAdd(self: *Cache, gpa: std.mem.Allocator, backend: Backend, family: []const u8) std.mem.Allocator.Error!void {
    const name = Font.array(family[0..@min(family.len, Font.NAME_MAX_LEN)]);
    for (self.fallbacks.items) |*f| {
        if (std.mem.eql(u8, f, &name)) return;
    }
    try self.fallbacks.append(gpa, name);

    var it = self.cache.iterator();
    while (it.next()) |item| {
        // the atlas may be drawn yet this frame
        item.value_ptr.invalidateTextureAtlas();
        item.value_ptr.deinit(gpa, backend);
    }
    self.cache.map.clearRetainingCapacity();
}

const SystemQuestion = union(enum) {
    family: []const u8,
    codepoint: u32,
    /// A code point, of a font of colour glyphs.
    emoji: u32,
};

fn systemKey(question: SystemQuestion, weight: Font.Weight, style: Font.Style) u64 {
    var h = dvui.Hasher.init(0);
    h.update(&.{ @backingInt(question), @backingInt(weight), @backingInt(style) });
    switch (question) {
        .family => |f| h.update(f),
        .codepoint, .emoji => |cp| h.update(std.mem.asBytes(&cp)),
    }
    return h.final();
}

/// The source of the system's font for `question`, read and added to
/// `database` the first time; null where `system_fonts` is off or the system
/// has none.
pub fn systemSource(
    self: *Cache,
    gpa: std.mem.Allocator,
    question: SystemQuestion,
    weight: Font.Weight,
    style: Font.Style,
) std.mem.Allocator.Error!?Source {
    if (!fontconfig.supported or !self.system_fonts) return null;
    const key = systemKey(question, weight, style);
    if (self.system_answers.get(key)) |answer| {
        return if (answer) |i| self.database.items[i] else null;
    }
    try self.system_answers.ensureUnusedCapacity(gpa, 1);

    var buf: [4096]u8 = undefined;
    const found = fontconfig.match(.{
        .family = if (question == .family) question.family else null,
        .codepoint = switch (question) {
            .codepoint, .emoji => |cp| cp,
            .family => null,
        },
        .color = question == .emoji,
        .bold = weight == .bold,
        .italic = style == .italic,
    }, &buf);
    const answer: ?u32 = if (found) |m| try self.systemFile(gpa, m) else null;
    self.system_answers.putAssumeCapacity(key, answer);
    return if (answer) |i| self.database.items[i] else null;
}

fn systemFile(self: *Cache, gpa: std.mem.Allocator, m: fontconfig.Match) std.mem.Allocator.Error!?u32 {
    var h = dvui.Hasher.init(0);
    h.update(m.path);
    h.update(std.mem.asBytes(&m.index));
    const key = h.final();
    if (self.system_files.get(key)) |i| return i;

    try self.system_files.ensureUnusedCapacity(gpa, 1);
    try self.database.ensureUnusedCapacity(gpa, 1);
    const bytes = std.Io.Dir.cwd().readFileAlloc(dvui.io, m.path, gpa, .limited(256 << 20)) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => {
            dvui.log.warn("could not read the system's font {s}: {any}", .{ m.path, err });
            return null;
        },
    };
    const index: u32 = @intCast(self.database.items.len);
    self.database.appendAssumeCapacity(.{
        .family = Font.array(m.family[0..@min(m.family.len, Font.NAME_MAX_LEN)]),
        .weight = if (m.bold) .bold else .normal,
        .style = if (m.italic) .italic else .normal,
        .bytes = bytes,
        .allocator = gpa,
        .index = m.index,
    });
    self.system_files.putAssumeCapacity(key, index);
    dvui.log.debug("read the system's font {s} ({s}) for dvui", .{ m.family, m.path });
    return index;
}

/// The source `font` is drawn from, and whether it is of its weight and
/// style: from `database`, else from the system's fonts, else the family
/// alone, else null.
fn sourceFor(self: *Cache, gpa: std.mem.Allocator, font: Font) std.mem.Allocator.Error!?struct { Source, bool } {
    const exact, const second = self.findSource(font);
    if (exact) |s| return .{ s, true };
    if (try self.systemSource(gpa, .{ .family = font.familyName() }, font.weight, font.style)) |s| {
        const matches = s.weight == font.weight and s.style == font.style;
        if (matches or second == null) return .{ s, matches };
    }
    if (second) |s| return .{ s, false };
    return null;
}

pub fn reset(self: *Cache, gpa: std.mem.Allocator, backend: Backend) void {
    var it = self.cache.iterator();
    while (it.next_resetting()) |kv| {
        var fce = kv.value;
        fce.deinit(gpa, backend);
    }
    if (dvui.useHarfBuzz) {
        // the map's own iterator, which leaves the entries' used flags alone
        var live = self.cache.map.iterator();
        while (live.next()) |e| e.value_ptr.inner.resetShaped(gpa);
    }
}

pub fn findSource(self: *Cache, font: Font) struct { ?Source, ?Source } {
    var second_best: ?usize = null;
    for (self.database.items, 0..) |*source, i| {
        if (std.mem.eql(u8, font.familyName(), source.familyName())) {
            if (font.weight == source.weight and font.style == source.style) {
                return .{ source.*, null }; // exact match
            }

            if (font.weight == source.weight) {
                // second best is same family name and same weight
                second_best = i;
            } else if (second_best == null) {
                // at least the family name is the same
                second_best = i;
            }
        }
    }

    if (second_best) |sb| {
        return .{ null, self.database.items[sb] };
    }

    return .{ null, null };
}

pub fn getOrCreate(self: *Cache, gpa: std.mem.Allocator, font: Font) std.mem.Allocator.Error!*Entry {
    const entry = try self.cache.getOrPut(gpa, font.hash());
    if (entry.found_existing) return entry.value_ptr;

    const fname = font.name(gpa);
    defer gpa.free(fname);

    const found = try self.sourceFor(gpa, font);
    const source = if (found) |f| f.@"0" else Source.fallback;
    const exact = found != null and found.?.@"1";

    // Bold was requested but it's not available: thicken the face we do have
    const embolden = !exact and font.weight == .bold and source.weight != .bold;

    if (!exact) {
        const sname = source.name(gpa);
        defer gpa.free(sname);
        if (embolden) {
            dvui.log.debug("Font {s} not loaded in dvui, synthesizing bold from {s}", .{ fname, sname });
        } else {
            dvui.log.warn("Font {s} not loaded in dvui, using {s}", .{ fname, sname });
        }
    }

    //log.debug("FontCacheGet creating font hash {x} ptr {*} size {d} name \"{s}\"", .{ fontHash, bytes.ptr, font.size, font.name });

    entry.value_ptr.* = Entry.init(gpa, source, font, embolden) catch |err| {
        if (err == error.OutOfMemory) {
            self.cache.map.removeByPtr(entry.key_ptr);
            return error.OutOfMemory;
        }
        dvui.log.err("Font {s} init got {any}, using fallback", .{ fname, err });
        // Remove the invalid font cache entry, something went wrong reading the ttf_bytes
        self.cache.map.removeByPtr(entry.key_ptr);
        // Substitute the known good fallback font
        return self.getOrCreate(gpa, Source.fallback.font());
    };
    //log.debug("- size {d} ascent {d} height {d}", .{ font.size, entry.ascent, entry.height });
    return entry.value_ptr;
}

const FaceHandle = if (impl == .FreeType) c.FT_Face else c.stbtt_fontinfo;

/// A face of `Entry.fallbacks`: another font's, at the entry's size.
const Fallback = struct {
    face: FaceHandle,
    /// The source's bytes and face, which tell it apart.
    bytes: []const u8,
    index: u32,
    /// stb_truetype: font units to pixels.  FreeType: 1.
    scale: f32,
    embolden: bool,
    /// Its colour bitmaps, drawn in place of FreeType's glyphs, if it has any
    /// and `colour_bitmaps` is true.
    bitmaps: ?Bitmaps = null,
};

/// The colour bitmaps of a face, in the strike it is drawn from.
const Bitmaps = struct {
    tables: colorbitmap.Tables,
    strike: colorbitmap.Strike,
    /// The strike's pixels to the entry's.
    scale: f32,
};

/// A face of an entry as HarfBuzz shapes with it, at the entry's size.  It
/// is allocated on its own, so that HarfBuzz's callbacks can point to it.
const HbFont = struct {
    font: *c.hb_font_t,
    /// The entry and allocator the advances are read through while it
    /// shapes, set before each shaping.
    entry: *Entry,
    gpa: std.mem.Allocator,
    face: u8,
    /// True if the face has no OpenType substitutions nor positionings, so
    /// that a text of ASCII is drawn the same unshaped.
    simple: bool,
};

/// The functions HarfBuzz's fonts read the advances of glyphs through, the
/// same FreeType gives `Entry.generate`, made the first time they are needed.
var hb_funcs: if (dvui.useHarfBuzz) ?*c.hb_font_funcs_t else void = if (dvui.useHarfBuzz) null else {};

fn hbAdvance(
    font: ?*c.hb_font_t,
    font_data: ?*anyopaque,
    glyph: c.hb_codepoint_t,
    user_data: ?*anyopaque,
) callconv(.c) c.hb_position_t {
    _ = user_data;
    const hf: *HbFont = @ptrCast(@alignCast(font_data.?));
    const gi = hf.entry.glyphOf(hf.gpa, hf.face, glyph) catch
        return c.hb_font_get_glyph_h_advance(c.hb_font_get_parent(font), glyph);
    return @intFromFloat(@round(gi.advance * 64));
}

/// What a segment of a line was shaped into, kept by `Entry.shape`.
pub const Shaped = struct {
    /// One for each grapheme cluster of the segment, in order.
    pieces: []ShapedPiece,
    glyphs: []ShapedGlyph,

    fn deinit(self: Shaped, gpa: std.mem.Allocator) void {
        gpa.free(self.pieces);
        gpa.free(self.glyphs);
    }
};

pub const ShapedPiece = struct {
    /// The byte offset in the segment where the cluster ends.
    end: u32,
    /// How far it moves the pen.  A glyph HarfBuzz made of several clusters,
    /// as a ligature, moves it by an even part for each.
    advance: f32,
    /// Its glyphs in `Shaped.glyphs`.
    glyph_start: u32,
    glyph_end: u32,
};

pub const ShapedGlyph = struct {
    /// The key of its `GlyphInfo` in `Entry.glyph_info`.
    key: u32,
    /// From the pen where its piece starts, right and down, in pixels.
    x: f32,
    y: f32,
};

/// A face of an entry, its own or a fallback's.
const FaceRef = struct {
    face: *FaceHandle,
    scale: f32,
    embolden: bool,
    bitmaps: ?*const Bitmaps = null,
};

pub const Entry = struct {
    face: FaceHandle,
    name: []const u8, // gpa
    scaleFactor: f32,
    height: f32, // ascender - descender
    ascent: f32, // ascender (integer)
    em_height: f32, // height of M
    glyph_info: std.AutoHashMapUnmanaged(u32, GlyphInfo) = .empty,
    glyph_info_ascii: [ascii_size - ascii_start]GlyphInfo,
    texture_atlas_cache: ?Texture = null,
    embolden: bool = false, // true if this entry is synthetically bolded

    /// The source's bytes and face, which tell its own face from a fallback's.
    bytes: []const u8 = &.{},
    index: u32 = 0,
    /// The weight and style asked, in which fallbacks are looked for.
    weight: Font.Weight = .normal,
    style: Font.Style = .normal,
    /// Pixels per em of the face, to which a fallback's face is sized.
    em_px: f32 = 0,
    /// The faces of other fonts its glyphs were drawn from, opened as they
    /// were needed; a glyph's `face` is one more than its index here.
    fallbacks: std.ArrayList(Fallback) = .empty,

    /// HarfBuzz's font of each face it shaped with, by the face's number in
    /// `GlyphInfo.face`, null for one not shaped with yet.
    hb_fonts: if (dvui.useHarfBuzz) std.ArrayList(?*HbFont) else void = if (dvui.useHarfBuzz) .empty else {},
    /// What each segment was shaped into, by `shapeKey`.  A segment not used
    /// in a frame is dropped at its end, by `Cache.reset`.
    shaped: if (dvui.useHarfBuzz) dvui.TrackingAutoHashMap(u64, Shaped, .get_and_put, void) else void =
        if (dvui.useHarfBuzz) .empty else {},

    const ascii_size = 127;
    const ascii_start = 32;
    const max_fallbacks = std.math.maxInt(u8);

    pub const GlyphInfo = struct {
        advance: f32, // horizontal distance to move the pen
        leftBearing: f32, // horizontal distance from pen to glyph pixels left edge (integer)
        topBearing: f32, // vertical distance from pen to glyph pixels top edge (integer)
        w: f32, // width of bounding box (integer)
        h: f32, // height of bounding box (integer)
        uv: @Vector(2, f32),
        /// The face it is drawn from: 0 for the entry's own, else one more
        /// than its index in `fallbacks`.
        face: u8 = 0,
        /// The glyph's index in that face, or `no_glyph` where nothing is drawn.
        glyph: u32 = 0,
        /// True if it is drawn in its own colours, not in the text's.
        colour: bool = false,
    };

    /// The glyph of a code point that is drawn as nothing.
    pub const no_glyph = std.math.maxInt(u32);

    /// Load the underlying font at an integer size <= font.size (guaranteed to have a minimum pixel size of 1)
    pub fn init(
        gpa: std.mem.Allocator,
        source: Source,
        font: Font,
        embolden: bool,
    ) (Error || std.mem.Allocator.Error)!Entry {
        const min_pixel_size = 1;

        var fname = source.name(gpa);
        if (embolden) {
            const old = fname;
            defer gpa.free(old);
            fname = std.fmt.allocPrint(gpa, "{s} Bold Synth", .{old}) catch "OOM";
        }
        errdefer gpa.free(fname);

        var self: Entry = if (impl == .FreeType) blk: {
            var face: c.FT_Face = undefined;
            var args: c.FT_Open_Args = undefined;
            args.flags = @as(u32, @bitCast(FreeType.OpenFlags{ .memory = true }));
            args.memory_base = source.bytes.ptr;
            args.memory_size = @as(u31, @intCast(source.bytes.len));
            FreeType.intToError(c.FT_Open_Face(dvui.ft2lib, &args, @intCast(source.index), &face)) catch |err| {
                dvui.log.warn("Font.Cache.Entry.init() freetype error {any} trying to FT_Open_Face font {s}\n", .{ err, fname });
                return Error.FontError;
            };

            // "pixel size" for freetype doesn't actually mean you'll get that height, it's more like using pts
            // so we search for a font that has a height <= font.size
            var pixel_size = @as(u32, @trunc(@max(min_pixel_size, @floor(font.size))));
            pixel_size += 20;

            while (true) : (pixel_size -= 1) {
                FreeType.intToError(c.FT_Set_Pixel_Sizes(face, pixel_size, pixel_size)) catch |err| {
                    dvui.log.warn("Font.Cache.Entry.init() freetype error {any} trying to FT_Set_Pixel_Sizes font {s}\n", .{ err, fname });
                    return Error.FontError;
                };

                const ascender = @as(f32, @floatFromInt(face.*.ascender)) / 64.0;
                const ss = @as(f32, @floatFromInt(face.*.size.*.metrics.y_scale)) / 0x10000;
                const fascent = ascender * ss;
                const descender = @as(f32, @floatFromInt(face.*.descender)) / 64.0;
                const descent = descender * ss;

                var entry: Entry = .{
                    .face = face,
                    .name = fname,
                    .scaleFactor = 1.0, // not used with freetype
                    .height = fascent - descent,
                    .ascent = @ceil(fascent), // must be an integer
                    .em_height = undefined, // below
                    .glyph_info_ascii = undefined,
                };

                const M = try entry.glyphInfoGenerate('M');
                if (M.h <= 0) {
                    dvui.log.warn("Font.Cache.Entry.init() freetype error getting M font {s} size {d}\n", .{ fname, font.size });
                    return error.FontError;
                }

                if (M.h <= font.size or pixel_size == min_pixel_size) {
                    //std.debug.print("{s} pixel_size {d} ascent {d} descent {d} height {d}\n", .{fname, pixel_size, ascent, descent, ascent - descent});
                    entry.em_height = M.h;
                    entry.em_px = @floatFromInt(pixel_size);
                    // set after sizing so synthetic bold renders at the correct size
                    entry.embolden = embolden;
                    break :blk entry;
                }
            }
        } else blk: {
            const offset = c.stbtt_GetFontOffsetForIndex(source.bytes.ptr, @intCast(source.index & 0xffff));
            if (offset < 0) {
                dvui.log.warn("Font.Cache.Entry.init() stbtt error when calling stbtt_GetFontOffsetForIndex font {s}\n", .{fname});
                return Error.FontError;
            }
            var face: c.stbtt_fontinfo = undefined;
            if (c.stbtt_InitFont(&face, source.bytes.ptr, offset) != 1) {
                dvui.log.warn("Font.Cache.Entry.init() stbtt error when calling stbtt_InitFont font {s}\n", .{fname});
                return Error.FontError;
            }

            var face_ascent: c_int = undefined;
            var face_descent: c_int = undefined;
            c.stbtt_GetFontVMetrics(&face, &face_ascent, &face_descent, null);

            var entry: Entry = .{
                .face = face,
                .name = fname,
                .scaleFactor = 1.0, // adjusted below
                .height = 1.0, // adjusted below
                .ascent = 1.0, // adjusted below
                .em_height = undefined, // below
                .glyph_info_ascii = undefined,
            };

            const M = try entry.glyphInfoGenerate('M');
            if (M.h <= 0) {
                dvui.log.warn("Font.Cache.Entry.init() stbtt error getting M font {s} size {d}\n", .{ fname, font.size });
                return error.FontError;
            }
            entry.scaleFactor = @max(min_pixel_size, @floor(font.size)) / M.h;
            const ascender = entry.scaleFactor * @as(f32, @floatFromInt(face_ascent));
            const descender = entry.scaleFactor * @as(f32, @floatFromInt(face_descent));
            entry.ascent = @ceil(ascender); // must be integer
            entry.height = ascender - descender;
            entry.em_height = entry.scaleFactor * M.h;
            entry.em_px = entry.scaleFactor / c.stbtt_ScaleForMappingEmToPixels(&entry.face, 1.0);
            entry.embolden = embolden;

            //std.debug.print("{s} ascent {d} descent {d} computed ascent {d} height {d}\n", .{fname, ascender, descender, entry.ascent, entry.height});
            break :blk entry;
        };

        self.bytes = source.bytes;
        self.index = source.index;
        self.weight = font.weight;
        self.style = font.style;
        errdefer self.closeFallbacks(gpa);

        // Pre-generate the ascii glyphs
        //std.debug.print("char,codepoint,hx,w,hy,h,adv\n", .{});
        for (0..self.glyph_info_ascii.len) |i| {
            self.glyph_info_ascii[i] = try self.resolve(gpa, @intCast(i + ascii_start));
        }

        //const gi = self.glyph_info_ascii['M' - ascii_start];
        //std.debug.print("{s} size {d} height {d} M left {d} top {d} wxh {d}x{d}\n", .{ fname, font.size, self.height, gi.leftBearing, gi.topBearing, gi.w, gi.h});

        return self;
    }

    pub fn deinit(self: *Entry, gpa: std.mem.Allocator, backend: Backend) void {
        defer self.* = undefined;
        gpa.free(self.name);
        self.glyph_info.deinit(gpa);
        if (impl == .FreeType) {
            _ = c.FT_Done_Face(self.face);
        }
        self.closeFallbacks(gpa);
        if (self.texture_atlas_cache) |tex| backend.textureDestroy(tex);
    }

    /// Drop what was shaped and not used since the last call.
    pub fn resetShaped(self: *Entry, gpa: std.mem.Allocator) void {
        if (!dvui.useHarfBuzz) return;
        var it = self.shaped.iterator();
        while (it.next_resetting()) |kv| kv.value.deinit(gpa);
    }

    fn closeFallbacks(self: *Entry, gpa: std.mem.Allocator) void {
        if (dvui.useHarfBuzz) {
            var it = self.shaped.iterator();
            while (it.next()) |e| e.value_ptr.deinit(gpa);
            self.shaped.deinit(gpa);
            for (self.hb_fonts.items) |maybe| if (maybe) |hf| {
                c.hb_font_destroy(hf.font);
                gpa.destroy(hf);
            };
            self.hb_fonts.deinit(gpa);
        }
        if (impl == .FreeType) {
            for (self.fallbacks.items) |f| _ = c.FT_Done_Face(f.face);
        }
        self.fallbacks.deinit(gpa);
    }

    pub fn invalidateTextureAtlas(self: *Entry) void {
        if (self.texture_atlas_cache) |tex| {
            dvui.textureDestroyLater(tex);
        }
        self.texture_atlas_cache = null;
    }

    fn faceRef(self: *Entry, face: u8) FaceRef {
        if (face == 0) return .{ .face = &self.face, .scale = self.scaleFactor, .embolden = self.embolden };
        const f = &self.fallbacks.items[face - 1];
        return .{
            .face = &f.face,
            .scale = f.scale,
            .embolden = f.embolden,
            .bitmaps = if (f.bitmaps) |*b| b else null,
        };
    }

    /// The index of the glyph of `codepoint` in `face`, 0 where it has none.
    fn glyphIndex(face: *FaceHandle, codepoint: u32) u32 {
        if (impl == .FreeType) return c.FT_Get_Char_Index(face.*, codepoint);
        return @intCast(@max(0, c.stbtt_FindGlyphIndex(face, @intCast(codepoint))));
    }

    /// Load glyph `glyph` of `face` into its glyph slot and leave its bitmap
    /// filled in.  Every path goes through here — metrics and atlas — because
    /// they must agree on the bitmap: the quad, its uv span and the pixels
    /// copied into the atlas are all sized from `slot.bitmap`, and synthetic
    /// bold changes those numbers, so the order (hinted outline, embolden,
    /// raster) has to be the same everywhere.
    fn loadGlyph(self: *Entry, face: u8, glyph: u32) Error!void {
        const ref = self.faceRef(face);
        const ft = ref.face.*;
        var load_flags = FreeType.glyph_load_flags;
        // FreeType draws the layers of COLR v0 in their colours, into a bitmap of BGRA
        load_flags.color = ft.*.face_flags & c.FT_FACE_FLAG_COLOR != 0;
        const flags: i32 = @bitCast(load_flags);
        FreeType.intToError(c.FT_Load_Glyph(ft, glyph, flags)) catch |err| {
            dvui.log.warn("freetype error {any} font {s} trying to FT_Load_Glyph glyph {d}", .{ err, self.name, glyph });
            return Error.FontError;
        };
        if (ref.embolden) c.FT_GlyphSlot_Embolden(ft.*.glyph);

        // https://freetype.org/freetype2/docs/tutorial/step1.html#section-6
        if (ft.*.glyph.*.format != c.FT_GLYPH_FORMAT_BITMAP) {
            FreeType.intToError(c.FT_Render_Glyph(ft.*.glyph, c.FT_RENDER_MODE_NORMAL)) catch |err| {
                dvui.log.warn("freetype error {any} font {s} trying to FT_Render_Glyph glyph {d}", .{ err, self.name, glyph });
                return Error.FontError;
            };
        }
    }

    /// The glyph `codepoint` is drawn with: from the entry's own face where it
    /// has one, else from the first face of a fallback that has one (the
    /// families of `Cache.fallbacks`, then the system's), else nothing for a
    /// code point that is default ignorable, else the replacement character.
    /// A control character is always the entry's own face's.
    fn resolve(self: *Entry, gpa: std.mem.Allocator, codepoint: u32) (Error || std.mem.Allocator.Error)!GlyphInfo {
        const own = glyphIndex(&self.face, codepoint);
        // an emoji is drawn from a face of colour where there is one, even where a face of text has it
        if (impl == .FreeType and dvui.grapheme.isEmojiPresentation(codepoint) and !self.isColour(0)) {
            if (try self.colourFaceFor(gpa, codepoint)) |found| return self.generate(found.face, found.glyph);
        }
        if (own != 0 or isControl(codepoint)) return self.generate(0, own);
        if (try self.fallbackFor(gpa, codepoint)) |found| return self.generate(found.face, found.glyph);
        if (isDefaultIgnorable(codepoint)) return .{
            .advance = 0,
            .leftBearing = 0,
            .topBearing = 0,
            .w = 0,
            .h = 0,
            .uv = .{ 0, 0 },
            .glyph = no_glyph,
        };
        const replacement = std.unicode.replacement_character;
        if (codepoint != replacement) {
            const r = glyphIndex(&self.face, replacement);
            if (r != 0) return self.generate(0, r);
            if (try self.fallbackFor(gpa, replacement)) |found| return self.generate(found.face, found.glyph);
        }
        return self.generate(0, 0);
    }

    fn isControl(codepoint: u32) bool {
        return codepoint < 0x20 or (codepoint >= 0x7f and codepoint <= 0x9f);
    }

    /// Unicode's Default_Ignorable_Code_Point, which is drawn as nothing
    /// where no font has a glyph for it.
    fn isDefaultIgnorable(cp: u32) bool {
        return switch (cp) {
            0x00AD, 0x034F, 0x061C, 0x115F...0x1160, 0x17B4...0x17B5, 0x180B...0x180F => true,
            0x200B...0x200F, 0x202A...0x202E, 0x2060...0x206F, 0x3164 => true,
            0xFE00...0xFE0F, 0xFEFF, 0xFFA0, 0xFFF0...0xFFF8 => true,
            0x1BCA0...0x1BCA3, 0x1D173...0x1D17A, 0xE0000...0xE0FFF => true,
            else => false,
        };
    }

    const Found = struct { face: u8, glyph: u32 };

    /// The first face of a fallback with a glyph for `codepoint`.
    fn fallbackFor(self: *Entry, gpa: std.mem.Allocator, codepoint: u32) std.mem.Allocator.Error!?Found {
        const cw = dvui.current_window orelse return null;
        const cache = &cw.fonts;
        for (cache.fallbacks.items) |*family| {
            const font: Font = .{ .family = family.*, .weight = self.weight, .style = self.style };
            const source = (try cache.sourceFor(gpa, font)) orelse continue;
            if (try self.foundIn(gpa, source.@"0", codepoint)) |found| return found;
        }
        const source = (try cache.systemSource(gpa, .{ .codepoint = codepoint }, self.weight, self.style)) orelse
            return null;
        return self.foundIn(gpa, source, codepoint);
    }

    /// True if face `face` has glyphs of colour: layers FreeType draws, or
    /// bitmaps dvui draws.
    fn isColour(self: *Entry, face: u8) bool {
        if (impl != .FreeType) return false;
        const ref = self.faceRef(face);
        return ref.bitmaps != null or ref.face.*.*.face_flags & c.FT_FACE_FLAG_COLOR != 0;
    }

    /// The first face of colour with a glyph for `codepoint`: among the
    /// fallbacks opened, then the families of `Cache.fallbacks`, then the
    /// system's font of colour for it.
    fn colourFaceFor(self: *Entry, gpa: std.mem.Allocator, codepoint: u32) std.mem.Allocator.Error!?Found {
        for (1..self.fallbacks.items.len + 1) |i| {
            const face: u8 = @intCast(i);
            if (!self.isColour(face)) continue;
            const glyph = glyphIndex(self.faceRef(face).face, codepoint);
            if (glyph != 0) return .{ .face = face, .glyph = glyph };
        }
        const cw = dvui.current_window orelse return null;
        const cache = &cw.fonts;
        for (cache.fallbacks.items) |*family| {
            const font: Font = .{ .family = family.*, .weight = self.weight, .style = self.style };
            const source = (try cache.sourceFor(gpa, font)) orelse continue;
            if (try self.foundIn(gpa, source.@"0", codepoint)) |found| if (self.isColour(found.face)) return found;
        }
        const source = (try cache.systemSource(gpa, .{ .emoji = codepoint }, self.weight, self.style)) orelse
            return null;
        const found = (try self.foundIn(gpa, source, codepoint)) orelse return null;
        return if (self.isColour(found.face)) found else null;
    }

    fn foundIn(self: *Entry, gpa: std.mem.Allocator, source: Source, codepoint: u32) std.mem.Allocator.Error!?Found {
        const face = (try self.fallbackFace(gpa, source)) orelse return null;
        const glyph = glyphIndex(self.faceRef(face).face, codepoint);
        return if (glyph == 0) null else .{ .face = face, .glyph = glyph };
    }

    /// The face of `source` in `fallbacks`, opened at the entry's size the
    /// first time; null for the entry's own source and for one that can't be
    /// opened.
    fn fallbackFace(self: *Entry, gpa: std.mem.Allocator, source: Source) std.mem.Allocator.Error!?u8 {
        if (source.bytes.ptr == self.bytes.ptr and source.index == self.index) return null;
        for (self.fallbacks.items, 1..) |f, i| {
            if (f.bytes.ptr == source.bytes.ptr and f.index == source.index) return @intCast(i);
        }
        if (self.fallbacks.items.len >= max_fallbacks) return null;
        try self.fallbacks.ensureUnusedCapacity(gpa, 1);

        const embolden = self.weight == .bold and source.weight != .bold;
        var fallback: Fallback = .{
            .face = undefined,
            .bytes = source.bytes,
            .index = source.index,
            .scale = 1.0,
            .embolden = embolden,
        };
        if (impl == .FreeType) {
            var args: c.FT_Open_Args = undefined;
            args.flags = @as(u32, @bitCast(FreeType.OpenFlags{ .memory = true }));
            args.memory_base = source.bytes.ptr;
            args.memory_size = @as(u31, @intCast(source.bytes.len));
            FreeType.intToError(c.FT_Open_Face(dvui.ft2lib, &args, @intCast(source.index), &fallback.face)) catch |err| {
                dvui.log.warn("freetype error {any} opening the fallback {s} of {s}", .{ err, source.familyName(), self.name });
                return null;
            };
            const px: u32 = @intFromFloat(@max(1, @round(self.em_px)));
            if (colour_bitmaps) fallback.bitmaps = self.bitmapsOf(source);
            const colour = fallback.face.*.face_flags & c.FT_FACE_FLAG_COLOR != 0 or fallback.bitmaps != null;
            // synthetic bold would smear a colour glyph's first layer alone
            if (colour) fallback.embolden = false;
            FreeType.intToError(c.FT_Set_Pixel_Sizes(fallback.face, px, px)) catch |err| sized: {
                // a face of bitmaps alone is sized to one of its strikes, and its bitmaps scaled
                if (fallback.bitmaps != null and selectSize(fallback.face, px)) break :sized;
                dvui.log.warn("freetype error {any} sizing the fallback {s} of {s}", .{ err, source.familyName(), self.name });
                _ = c.FT_Done_Face(fallback.face);
                return null;
            };
        } else {
            const offset = c.stbtt_GetFontOffsetForIndex(source.bytes.ptr, @intCast(source.index & 0xffff));
            if (offset < 0 or c.stbtt_InitFont(&fallback.face, source.bytes.ptr, offset) != 1) {
                dvui.log.warn("stbtt could not open the fallback {s} of {s}", .{ source.familyName(), self.name });
                return null;
            }
            fallback.scale = c.stbtt_ScaleForMappingEmToPixels(&fallback.face, self.em_px);
        }
        self.fallbacks.appendAssumeCapacity(fallback);
        return @intCast(self.fallbacks.items.len);
    }

    /// Returns the colour bitmaps of `source` in the strike nearest the
    /// entry's size, scaled to its pixels per em and at most to its line's
    /// height, or null if it has none.
    fn bitmapsOf(self: *const Entry, source: Source) ?Bitmaps {
        const tables = colorbitmap.find(source.bytes, source.index & 0xffff) orelse return null;
        const strike = colorbitmap.strike(tables, self.em_px) orelse return null;
        var scale = self.em_px / @as(f32, @floatFromInt(@max(1, strike.ppem)));
        if (strike.line_height > 0) scale = @min(scale, self.height / @as(f32, @floatFromInt(strike.line_height)));
        return .{ .tables = tables, .strike = strike, .scale = scale };
    }

    /// Sizes `face`, one of fixed sizes, to its smallest size of at least
    /// `px` pixels, else its largest.  Returns false if it has none.
    fn selectSize(face: c.FT_Face, px: u32) bool {
        const n: usize = @intCast(@max(0, face.*.num_fixed_sizes));
        if (n == 0) return false;
        var best: usize = 0;
        for (0..n) |i| {
            const size = face.*.available_sizes[i].y_ppem;
            const b = face.*.available_sizes[best].y_ppem;
            const want: c.FT_Pos = @as(c.FT_Pos, @intCast(px)) * 64;
            if (size >= want and (b < want or size < b)) best = i;
            if (size < want and b < want and size > b) best = i;
        }
        return c.FT_Select_Size(face, @intCast(best)) == 0;
    }

    /// This needs to be called before rendering of glyphs as the uv coordinates
    /// of the glyphs will not be correct if the atlas needs to be generated.
    pub fn getTextureAtlas(self: *Entry, gpa: std.mem.Allocator, backend: Backend) Backend.TextureError!Texture {
        if (self.texture_atlas_cache) |tex| {
            if (!tex.lost()) return tex;

            self.texture_atlas_cache = null;
        }

        // number of extra pixels to add on each side of each glyph
        const pad = 1;

        const total = self.glyph_info_ascii.len + self.glyph_info.count();
        const row_glyphs: u32 = @ceil(@as(f32, @sqrt(@as(f32, @floatFromInt(total)))));

        var s = Size{};
        {
            var i: u32 = 0;
            var row: Size = .{};
            var it = self.glyph_info.iterator();

            while (i < total) {
                const gi, const codepoint = if (i < self.glyph_info_ascii.len) .{ &self.glyph_info_ascii[i], i + ascii_start } else blk: {
                    const e = it.next().?;
                    break :blk .{ e.value_ptr, e.key_ptr.* };
                };
                _ = codepoint;

                row.w += gi.w + 2 * pad;
                row.h = @max(row.h, gi.h + 2 * pad);

                i += 1;
                if (i % row_glyphs == 0) {
                    s.w = @max(s.w, row.w);
                    s.h += row.h;
                    row = .{};
                }
            } else {
                s.w = @max(s.w, row.w);
                s.h += row.h;
            }

            s = s.ceil();
        }

        // also add an extra padding around whole texture
        s.w += 2 * pad;
        s.h += 2 * pad;

        var pixels = try gpa.alloc(dvui.Color.PMA, @as(usize, @trunc(s.w * s.h)));
        defer gpa.free(pixels);
        // set all pixels to zero alpha
        @memset(pixels, .transparent);

        //const num_glyphs = fce.glyph_info.count();
        //std.debug.print("font size {d} regen glyph atlas num {d} max size {}\n", .{ sized_font.size, num_glyphs, s });

        var x: i32 = pad;
        var y: i32 = pad;
        var it = self.glyph_info.iterator();
        var row_height: u32 = 0;
        var i: u32 = 0;
        while (i < total) {
            const gi = if (i < self.glyph_info_ascii.len) &self.glyph_info_ascii[i] else it.next().?.value_ptr;

            gi.uv[0] = @as(f32, @floatFromInt(x + pad)) / s.w;
            gi.uv[1] = @as(f32, @floatFromInt(y + pad)) / s.h;
            const ref = self.faceRef(gi.face);

            if (gi.glyph == no_glyph) {
                // drawn as nothing
            } else if (colour_bitmaps and gi.colour and ref.bitmaps != null) {
                const stride: usize = @trunc(s.w);
                const at = @as(usize, @intCast(y + pad)) * stride + @as(usize, @intCast(x + pad));
                if (try drawBitmap(gpa, ref.bitmaps.?, gi, pixels[at..], stride)) {
                    row_height = @max(row_height, @as(u32, @trunc(gi.h)));
                }
            } else if (impl == .FreeType) blk: {
                self.loadGlyph(gi.face, gi.glyph) catch {
                    break :blk; // will skip the failing glyph
                };

                const bitmap = ref.face.*.*.glyph.*.bitmap;
                //std.debug.print("bitmap,{d},{d},{d}\n", .{codepoint, bitmap.width, bitmap.rows});
                row_height = @max(row_height, bitmap.rows);
                var row: i32 = 0;
                const bgra = bitmap.pixel_mode == c.FT_PIXEL_MODE_BGRA;
                while (row < bitmap.rows) : (row += 1) {
                    var col: i32 = 0;
                    while (col < bitmap.width) : (col += 1) {
                        // because of the extra edge, offset by 1 row and 1 col
                        const di = @as(usize, @intCast((y + row + pad) * @as(i32, @trunc(s.w)) + (x + col + pad)));

                        if (bgra) {
                            // FreeType's BGRA is premultiplied already
                            const p = bitmap.buffer + @as(usize, @intCast(row * bitmap.pitch + col * 4));
                            pixels[di] = .{ .r = p[2], .g = p[1], .b = p[0], .a = p[3] };
                        } else {
                            const src = bitmap.buffer[@as(usize, @intCast(row * bitmap.pitch + col))];
                            // premultiplied white
                            pixels[di] = .{ .r = src, .g = src, .b = src, .a = src };
                        }
                    }
                }
            } else {
                //var ow: c_int = undefined;
                //var oh: c_int = undefined;
                //const bm = c.stbtt_GetCodepointBitmap(&self.face, self.scaleFactor, self.scaleFactor, @as(c_int, @intCast(codepoint)), &ow, &oh, null, null);
                //std.debug.print("bitmap,{d},{d},{d}\n", .{codepoint, ow, oh});

                //c.stbtt_FreeBitmap(bm, null);

                const out_w: u32 = @trunc(gi.w);
                const out_h: u32 = @trunc(gi.h);
                row_height = @max(row_height, out_h);

                // single channel
                const bitmap = try gpa.alloc(u8, @as(usize, out_w * out_h));
                defer gpa.free(bitmap);

                //log.debug("makecodepointBitmap size x {d} y {d} w {d} h {d} out w {d} h {d}", .{ x, y, s.w, s.h, out_w, out_h });

                const w: c_int = @intCast(out_w);
                const h: c_int = @intCast(out_h);
                c.stbtt_MakeGlyphBitmapSubpixel(ref.face, bitmap.ptr, w, h, w, ref.scale, ref.scale, 0.0, 0.0, @intCast(gi.glyph));

                if (ref.embolden) {
                    // glyphInfoGenerate already widened gi.w by k, so the smear has room
                    const k = emboldenPx(ref);
                    for (0..out_h) |row| {
                        const line = bitmap[row * out_w ..][0..out_w];
                        var col = out_w;
                        while (col > 0) {
                            col -= 1;
                            var v = line[col];
                            for (1..k + 1) |shift| {
                                if (col >= shift) v = @max(v, line[col - shift]);
                            }
                            line[col] = v;
                        }
                    }
                }

                const stride: usize = @trunc(s.w);
                const di = @as(usize, @intCast(y)) * stride + @as(usize, @intCast(x));
                for (0..out_h) |row| {
                    for (0..out_w) |col| {
                        const src = bitmap[row * out_w + col];
                        const dest = di + (row + pad) * stride + (col + pad);

                        // premultiplied white
                        pixels[dest] = .{ .r = src, .g = src, .b = src, .a = src };
                    }
                }
            }

            x += @as(i32, @trunc(gi.w)) + 2 * pad;

            i += 1;
            if (i % row_glyphs == 0) {
                x = pad;
                y += @intCast(row_height + 2 * pad);
                row_height = 0;
            }
        }

        self.texture_atlas_cache = try backend.textureCreate(@ptrCast(pixels.ptr), .{
            .width = @trunc(s.w),
            .height = @trunc(s.h),
            .format = .rgba_32,
            .color_space = .srgb,
        });
        return self.texture_atlas_cache.?;
    }

    /// Decodes the PNG of colour glyph `gi` and draws it scaled to its size
    /// into `out`, whose rows are `stride` pixels apart.  Each pixel is the
    /// mean of the PNG's pixels it covers.  Returns false if the PNG can't be
    /// read, which leaves the glyph empty.
    fn drawBitmap(
        gpa: std.mem.Allocator,
        b: *const Bitmaps,
        gi: *const GlyphInfo,
        out: []dvui.Color.PMA,
        stride: usize,
    ) std.mem.Allocator.Error!bool {
        const bm = colorbitmap.glyph(b.tables, b.strike, gi.glyph) orelse return false;
        const img = dvui.Color.PMAImage.fromImageFile("colour glyph", gpa, bm.png) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return false,
        };
        defer gpa.free(img.pma);
        const dw: usize = @trunc(gi.w);
        const dh: usize = @trunc(gi.h);
        const sw: usize = img.width;
        const sh: usize = img.height;
        if (sw == 0 or sh == 0) return false;
        for (0..dh) |dy| {
            const y0 = dy * sh / dh;
            const y1 = @max(y0 + 1, (dy + 1) * sh / dh);
            for (0..dw) |dx| {
                const x0 = dx * sw / dw;
                const x1 = @max(x0 + 1, (dx + 1) * sw / dw);
                var sum: [4]u32 = @splat(0);
                for (y0..y1) |sy| for (x0..x1) |sx| {
                    const p = img.pma[sy * sw + sx];
                    sum[0] += p.r;
                    sum[1] += p.g;
                    sum[2] += p.b;
                    sum[3] += p.a;
                };
                const n: u32 = @intCast((y1 - y0) * (x1 - x0));
                out[dy * stride + dx] = .{
                    .r = @intCast(sum[0] / n),
                    .g = @intCast(sum[1] / n),
                    .b = @intCast(sum[2] / n),
                    .a = @intCast(sum[3] / n),
                };
            }
        }
        return true;
    }

    /// The glyph `codepoint` is drawn with, as `glyphInfoGet`; where reading
    /// it fails, the glyph for `std.unicode.replacement_character`.
    pub fn glyphInfoGetOrReplacement(
        self: *Entry,
        gpa: std.mem.Allocator,
        codepoint: u32,
    ) std.mem.Allocator.Error!GlyphInfo {
        return self.glyphInfoGet(gpa, codepoint) catch |err| switch (err) {
            Error.FontError => self.glyphInfoGet(gpa, std.unicode.replacement_character) catch |e| switch (e) {
                Error.FontError => .{ .advance = 0, .leftBearing = 0, .topBearing = 0, .w = 0, .h = 0, .uv = .{ 0, 0 }, .glyph = no_glyph },
                else => |oom| oom,
            },
            else => |e| e,
        };
    }

    /// The glyph `codepoint` is drawn with: of the entry's own face where it
    /// has one, else of the first fallback that has one (`Cache.fallbacks`,
    /// then the system's fonts), else nothing for a code point that is
    /// default ignorable, else the replacement character.
    pub fn glyphInfoGet(self: *Entry, gpa: std.mem.Allocator, codepoint: u32) (std.mem.Allocator.Error || Error)!GlyphInfo {
        if (ascii_start <= codepoint and codepoint < ascii_size)
            return self.glyph_info_ascii[codepoint - ascii_start];

        if (self.glyph_info.get(codepoint)) |gi| return gi;

        try self.glyph_info.ensureUnusedCapacity(gpa, 1);
        const gi = try self.resolve(gpa, codepoint);

        // new glyph, need to regen texture atlas on next render
        //std.debug.print("new glyph {}\n", .{codepoint});
        self.invalidateTextureAtlas();

        self.glyph_info.putAssumeCapacity(codepoint, gi);
        return gi;
    }

    /// The glyph a code point has been drawn with, if it was asked before.
    fn glyphInfoCached(self: *const Entry, codepoint: u32) ?GlyphInfo {
        if (ascii_start <= codepoint and codepoint < ascii_size)
            return self.glyph_info_ascii[codepoint - ascii_start];
        return self.glyph_info.get(codepoint);
    }

    fn emboldenPx(ref: FaceRef) usize {
        const em_px = ref.scale / c.stbtt_ScaleForMappingEmToPixels(ref.face, 1.0);
        return @max(1, @as(usize, @intFromFloat(@round(em_px / 24.0))));
    }

    /// The glyph of `codepoint` in the entry's own face, whether or not it has one.
    pub fn glyphInfoGenerate(self: *Entry, codepoint: u32) Error!GlyphInfo {
        return self.generate(0, glyphIndex(&self.face, codepoint));
    }

    fn generate(self: *Entry, face: u8, glyph: u32) Error!GlyphInfo {
        const ref = self.faceRef(face);
        const gi: GlyphInfo = if (impl == .FreeType) blk: {
            if (ref.bitmaps) |b| if (colorbitmap.glyph(b.tables, b.strike, glyph)) |bm| {
                const w: f32 = @floatFromInt(bm.width);
                const h: f32 = @floatFromInt(bm.height);
                break :blk .{
                    .advance = bm.advance * b.scale,
                    .leftBearing = @round(@as(f32, @floatFromInt(bm.left)) * b.scale),
                    .topBearing = @round(@as(f32, @floatFromInt(bm.top)) * b.scale),
                    .w = @max(1, @round(w * b.scale)),
                    .h = @max(1, @round(h * b.scale)),
                    .uv = .{ 0, 0 },
                    .face = face,
                    .glyph = glyph,
                    .colour = true,
                };
            };

            // Metrics come from the rasterized bitmap, so the quad, its uv span
            // and the atlas pixels are all the same numbers by construction.
            try self.loadGlyph(face, glyph);

            const slot = ref.face.*.*.glyph;
            const bitmap = slot.*.bitmap;
            const adv = @as(f32, @floatFromInt(slot.*.advance.x)) / 64.0;

            break :blk .{
                .advance = adv,
                .leftBearing = @floatFromInt(slot.*.bitmap_left),
                .topBearing = @floatFromInt(slot.*.bitmap_top),
                .w = @floatFromInt(bitmap.width),
                .h = @floatFromInt(bitmap.rows),
                .uv = .{ 0, 0 },
                .face = face,
                .glyph = glyph,
                .colour = bitmap.pixel_mode == c.FT_PIXEL_MODE_BGRA,
            };
        } else blk: {
            const g: c_int = @intCast(glyph);
            const scale = ref.scale;
            var advanceWidth: c_int = undefined;
            c.stbtt_GetGlyphHMetrics(ref.face, g, &advanceWidth, null);
            var ix0: c_int = undefined;
            var iy0: c_int = undefined;
            var ix1: c_int = undefined;
            var iy1: c_int = undefined;
            const ret = c.stbtt_GetGlyphBox(ref.face, g, &ix0, &iy0, &ix1, &iy1);
            const x0: f32 = if (ret == 0) 0 else scale * @as(f32, @floatFromInt(ix0));
            const y0: f32 = if (ret == 0) 0 else scale * @as(f32, @floatFromInt(iy0));
            const x1: f32 = if (ret == 0) 0 else scale * @as(f32, @floatFromInt(ix1));
            const y1: f32 = if (ret == 0) 0 else scale * @as(f32, @floatFromInt(iy1));
            const adv: f32 = scale * @as(f32, @floatFromInt(advanceWidth));
            const k: f32 = if (ref.embolden) @floatFromInt(emboldenPx(ref)) else 0;

            //std.debug.print("{c},{d},{d},{d},{d},{d},{d}\n", .{@as(u8, @intCast(codepoint)), codepoint, x0, x1, y0, y1, adv});
            //std.debug.print("{d} codepoint {d} stbtt x0 {d} {d} x1 {d} {d} y0 {d} {d} y1 {d} {d}\n", .{ self.ascent, codepoint, ix0, x0, ix1, x1, iy0, y0, iy1, y1 });

            // bitmap assumes pen position is at a pixel boundary, so we
            // extend the box in each direction to a full pixel (so floor
            // x0/y0, and ceil x1/y1)

            break :blk .{
                .advance = adv + k,
                .leftBearing = @floor(x0),
                .topBearing = @ceil(y1),
                .w = @ceil(x1 + k) - @floor(x0),
                .h = @ceil(y1) - @floor(y0),
                .uv = .{ 0, 0 },
                .face = face,
                .glyph = glyph,
            };
        };
        //std.debug.print("codepoint {d} advance {d} leftBearing {d} topBearing {d} w {d} h {d}\n", .{ codepoint, gi.advance, gi.leftBearing, gi.topBearing, gi.w, gi.h });
        return gi;
    }

    /// The kerning between two code points, in the face they are drawn from;
    /// none between glyphs of two faces.
    pub fn kern(fce: *Entry, codepoint1: u32, codepoint2: u32) f32 {
        var face: u8 = 0;
        var index1: u32 = undefined;
        var index2: u32 = undefined;
        // Glyphs asked for before hold their indexes, so the face's table of
        // characters is read only for the others.
        const cached1 = fce.glyphInfoCached(codepoint1);
        const cached2 = fce.glyphInfoCached(codepoint2);
        if (cached1 != null and cached2 != null) {
            const g1 = cached1.?;
            const g2 = cached2.?;
            if (g1.face != g2.face or g1.glyph == no_glyph or g2.glyph == no_glyph) return 0;
            face = g1.face;
            index1 = g1.glyph;
            index2 = g2.glyph;
        } else {
            index1 = glyphIndex(&fce.face, codepoint1);
            index2 = glyphIndex(&fce.face, codepoint2);
        }
        const ref = fce.faceRef(face);
        if (impl == .FreeType) {
            var k: c.FT_Vector = undefined;
            FreeType.intToError(c.FT_Get_Kerning(ref.face.*, index1, index2, c.FT_KERNING_DEFAULT, &k)) catch |err| {
                dvui.log.warn("renderText freetype error {any} trying to FT_Get_Kerning font {s} codepoints {d} {d}\n", .{ err, fce.name, codepoint1, codepoint2 });
                k.x = 0;
                k.y = 0;
            };

            return @as(f32, @floatFromInt(k.x)) / 64.0;
        } else {
            const kern_adv: c_int = c.stbtt_GetGlyphKernAdvance(ref.face, @intCast(index1), @intCast(index2));
            return ref.scale * @as(f32, @floatFromInt(kern_adv));
        }
    }

    /// Doesn't scale the font or max_width, always stops at newlines
    ///
    /// Assumes the text is valid utf8. Will exit early with non-full
    /// size on invalid utf8
    pub fn textSizeRaw(
        self: *Entry,
        gpa: std.mem.Allocator,
        text: []const u8,
        opts: Font.TextSizeOptions,
        letter_spacing: f32,
    ) std.mem.Allocator.Error!dvui.Font.TextSize {
        const mwidth = opts.max_width orelse dvui.max_float_safe;

        const snap = dvui.snapToPixels();
        var x: f32 = 0;
        var minx: f32 = 0;
        var maxx: f32 = 0;
        var maxadv: f32 = 0;
        var miny: f32 = 0;
        var maxy: f32 = self.height;

        var ei: usize = 0;
        var nearest_break: bool = false;

        var it = self.pieces(gpa, text, .{
            .kerning = opts.kerning orelse true,
            .kern_in = opts.kern_in,
            .kern_out = opts.kern_out,
        });
        while (true) {
            if (it.pos < text.len and text[it.pos] == '\n') {
                // newlines always terminate, and don't use any space
                ei += 1;
                break;
            }
            const piece = (try it.next()) orelse break;
            x += if (snap) @round(piece.kern) else piece.kern;

            const spacing = letter_spacing * self.em_height;
            const raw_adv = if (piece.end == text.len - 1) piece.advance else piece.advance + spacing;
            const adv = if (snap) @round(raw_adv) else raw_adv;

            // check if we want to include this cluster before updating stats
            if ((x + adv) > mwidth) {
                switch (opts.end_metric) {
                    .before => break, // went too far
                    .nearest => {
                        if ((x + adv) - mwidth >= mwidth - x) {
                            break; // last glyph is closest
                        } else {
                            // get the current glyph and then break
                            nearest_break = true;
                        }
                    },
                }
            }

            // record that we processed this cluster
            for (piece.glyphs) |g| {
                const gx = if (snap) @round(x + g.x) else x + g.x;
                minx = @min(minx, gx + g.gi.leftBearing);
                maxx = @max(maxx, gx + g.gi.leftBearing + g.gi.w);
                miny = @min(miny, self.ascent - g.gi.topBearing + g.y);
                maxy = @max(maxy, self.ascent - g.gi.topBearing + g.gi.h + g.y);
            }
            maxadv = @max(maxadv, x + adv);
            maxx = @max(maxx, x + adv);

            ei += piece.end - piece.start;
            x += adv;

            if (nearest_break) break;
        }

        if (opts.end_idx) |endout| {
            endout.* = ei;
        }

        if (opts.kern_out) |ko| {
            // fill in first 0
            for (ko) |*k| {
                if (k.* == 0) {
                    k.* = @intCast(it.pos);
                    break;
                }
            }
        }

        //std.debug.print("textSizeRaw size {d} for \"{s}\" {d}x{d} {d}\n", .{ self.size, text, tw, th, ei });
        return .{
            .size = .{ .w = maxadv, .h = self.height },
            .bleed = .{
                .x = -minx,
                .y = -miny,
                .w = maxx - maxadv,
                .h = maxy - self.height,
            },
        };
    }

    /// Returns the key in `glyph_info` of glyph `glyph` of face `face`, which
    /// is apart from the code points' keys.
    fn indexKey(face: u8, glyph: u32) u32 {
        return 0x8000_0000 | @as(u32, face) << 16 | (glyph & 0xffff);
    }

    /// Returns glyph `glyph` of face `face`, generated the first time.
    pub fn glyphOf(
        self: *Entry,
        gpa: std.mem.Allocator,
        face: u8,
        glyph: u32,
    ) (std.mem.Allocator.Error || Error)!GlyphInfo {
        const key = indexKey(face, glyph);
        if (self.glyph_info.get(key)) |gi| return gi;
        try self.glyph_info.ensureUnusedCapacity(gpa, 1);
        const gi = try self.generate(face, glyph);
        // new glyph, need to regen texture atlas on next render
        self.invalidateTextureAtlas();
        self.glyph_info.putAssumeCapacity(key, gi);
        return gi;
    }

    /// Returns the glyph of key `key` of `glyph_info`, a code point's or a
    /// glyph's of a face, and nothing where it can't be read.
    fn glyphByKey(self: *Entry, gpa: std.mem.Allocator, key: u32) std.mem.Allocator.Error!GlyphInfo {
        if (key & 0x8000_0000 == 0) return self.glyphInfoGetOrReplacement(gpa, key);
        return self.glyphOf(gpa, @intCast((key >> 16) & 0xff), key & 0xffff) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            Error.FontError => .{
                .advance = 0,
                .leftBearing = 0,
                .topBearing = 0,
                .w = 0,
                .h = 0,
                .uv = .{ 0, 0 },
                .glyph = no_glyph,
            },
        };
    }

    fn hbFuncs() *c.hb_font_funcs_t {
        if (hb_funcs) |f| return f;
        const f = c.hb_font_funcs_create().?;
        c.hb_font_funcs_set_glyph_h_advance_func(f, hbAdvance, null, null);
        c.hb_font_funcs_make_immutable(f);
        hb_funcs = f;
        return f;
    }

    /// Returns HarfBuzz's font of face `face`, made the first time: one that
    /// reads the face's tables from its bytes and the advances of its glyphs
    /// from FreeType, as they are drawn.
    fn hbFont(self: *Entry, gpa: std.mem.Allocator, face: u8) std.mem.Allocator.Error!*HbFont {
        while (self.hb_fonts.items.len <= face) try self.hb_fonts.append(gpa, null);
        if (self.hb_fonts.items[face]) |hf| {
            hf.entry = self;
            hf.gpa = gpa;
            return hf;
        }
        const hf = try gpa.create(HbFont);
        errdefer gpa.destroy(hf);

        const bytes, const index = if (face == 0)
            .{ self.bytes, self.index }
        else
            .{ self.fallbacks.items[face - 1].bytes, self.fallbacks.items[face - 1].index };
        const blob = c.hb_blob_create(bytes.ptr, @intCast(bytes.len), c.HB_MEMORY_MODE_READONLY, null, null);
        defer c.hb_blob_destroy(blob);
        const hb_face = c.hb_face_create(blob, index & 0xffff);
        defer c.hb_face_destroy(hb_face);
        const parent = c.hb_font_create(hb_face);
        defer c.hb_font_destroy(parent);
        // the faces are sized to whole pixels per em, and the positions are in 64ths of a pixel
        const px: c_int = @intFromFloat(@max(1, @round(self.em_px)));
        c.hb_font_set_scale(parent, px * 64, px * 64);
        c.hb_font_set_ppem(parent, @intCast(px), @intCast(px));
        if (index >> 16 != 0) c.hb_font_set_var_named_instance(parent, (index >> 16) - 1);

        hf.* = .{
            .font = c.hb_font_create_sub_font(parent).?,
            .entry = self,
            .gpa = gpa,
            .face = face,
            .simple = c.hb_ot_layout_has_substitution(hb_face) == 0 and c.hb_ot_layout_has_positioning(hb_face) == 0,
        };
        c.hb_font_set_funcs(hf.font, hbFuncs(), hf, null);
        self.hb_fonts.items[face] = hf;
        return hf;
    }

    /// The longest segment shaped as one, in bytes, past which it is cut at
    /// the end of a grapheme cluster.
    const max_segment = 128;

    fn isControlByte(b: u8) bool {
        return b < 0x20 or b == 0x7f;
    }

    /// Returns the length of the segment `text` starts with, which is shaped
    /// on its own and kept: a control character alone, else a word with the
    /// spaces after it, cut before a control character and after
    /// `max_segment` bytes.  `text` is not empty.
    fn segmentLen(text: []const u8) usize {
        if (isControlByte(text[0])) return 1;
        var i: usize = 0;
        while (i < text.len and !isControlByte(text[i])) {
            const space = text[i] == ' ';
            i = dvui.grapheme.next(text, i);
            if (space and (i >= text.len or text[i] != ' ')) break;
            if (i >= max_segment) break;
        }
        return i;
    }

    /// Returns the length of the run of printable ASCII that `text` starts
    /// with and that ends where a segment of `segmentLen` ends: at the end of
    /// `text`, before a control character, or else at the last word before a
    /// byte that is not ASCII.  Returns 0 if no such run ends in the first word.
    /// `text` starts where a segment does.
    fn asciiRunLen(text: []const u8) usize {
        var cut: usize = 0;
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            const b = text[i];
            if (b < 0x20 or b > 0x7e) break;
            // a word after a space starts a segment, the space being a cluster alone
            if (b != ' ' and i > 0 and text[i - 1] == ' ') cut = i;
        }
        if (i == text.len or text[i] < 0x80) return i;
        return cut;
    }

    /// True if `segment` is drawn the same unshaped: a control character, or
    /// printable ASCII in a face with no OpenType substitutions nor
    /// positionings, which is kerned by its table of kerning, as HarfBuzz
    /// kerns it.
    fn drawnUnshaped(self: *Entry, gpa: std.mem.Allocator, segment: []const u8) std.mem.Allocator.Error!bool {
        if (isControlByte(segment[0])) return true;
        for (segment) |b| if (b > 0x7e) return false;
        return (try self.hbFont(gpa, 0)).simple;
    }

    fn shapeKey(segment: []const u8, kerning: bool) u64 {
        var h = dvui.Hasher.init(@intFromBool(kerning));
        h.update(segment);
        return h.final();
    }

    /// Returns what `segment` is drawn as, shaped by HarfBuzz the first time
    /// it is asked and kept while it is asked in each frame.
    fn shape(self: *Entry, gpa: std.mem.Allocator, segment: []const u8, kerning: bool) std.mem.Allocator.Error!Shaped {
        const key = shapeKey(segment, kerning);
        if (self.shaped.get(key)) |s| return s;
        const s = try self.shapeNew(gpa, segment, kerning);
        errdefer s.deinit(gpa);
        try self.shaped.put(gpa, key, s);
        return s;
    }

    /// Shapes `segment`.  Each grapheme cluster is drawn from the face of its
    /// first code point, and the clusters of one face are shaped as one run.
    /// A cluster no face has a glyph for, a control character, and one a
    /// glyph HarfBuzz gives for is missing from its face, are drawn unshaped,
    /// each code point with its own glyph, as a font lacking it is.
    fn shapeNew(
        self: *Entry,
        gpa: std.mem.Allocator,
        segment: []const u8,
        kerning: bool,
    ) std.mem.Allocator.Error!Shaped {
        var out: ShapedLists = .{};
        errdefer out.deinit(gpa);
        var at: usize = 0;
        while (at < segment.len) {
            const first_end = dvui.grapheme.next(segment, at);
            const face = try self.clusterFace(gpa, segment[at..first_end]);
            var run_end = first_end;
            while (run_end < segment.len) {
                const e = dvui.grapheme.next(segment, run_end);
                if (try self.clusterFace(gpa, segment[run_end..e]) != face) break;
                run_end = e;
            }
            if (face) |f| {
                try self.shapeRun(gpa, segment, at, run_end, f, kerning, &out);
            } else {
                try self.unshaped(gpa, segment, at, run_end, &out);
            }
            at = run_end;
        }
        const piece_list = try out.pieces.toOwnedSlice(gpa);
        errdefer gpa.free(piece_list);
        return .{ .pieces = piece_list, .glyphs = try out.glyphs.toOwnedSlice(gpa) };
    }

    const ShapedLists = struct {
        pieces: std.ArrayList(ShapedPiece) = .empty,
        glyphs: std.ArrayList(ShapedGlyph) = .empty,

        fn deinit(self: *ShapedLists, gpa: std.mem.Allocator) void {
            self.pieces.deinit(gpa);
            self.glyphs.deinit(gpa);
        }
    };

    /// Returns the face grapheme cluster `cluster` is shaped with, that of its
    /// first code point, or null where it is drawn unshaped.
    fn clusterFace(self: *Entry, gpa: std.mem.Allocator, cluster: []const u8) std.mem.Allocator.Error!?u8 {
        const len = std.unicode.utf8ByteSequenceLength(cluster[0]) catch return null;
        if (len > cluster.len) return null;
        const cp = std.unicode.utf8Decode(cluster[0..len]) catch return null;
        if (isControl(cp)) return null;
        // a cluster that asks for an emoji by U+FE0F is shaped with a face of colour where one has it
        if (impl == .FreeType and dvui.grapheme.asksEmoji(cluster) and !self.isColour(0)) {
            if (try self.colourFaceFor(gpa, cp)) |found| return found.face;
        }
        const gi = try self.glyphInfoGetOrReplacement(gpa, cp);
        if (gi.glyph == no_glyph or gi.glyph == 0) return null;
        // a code point no face has is drawn with the replacement character
        if (glyphIndex(self.faceRef(gi.face).face, cp) != gi.glyph) return null;
        return gi.face;
    }

    /// Adds the grapheme clusters of `segment[start..end]`, each code point
    /// drawn with its own glyph, one after the other.
    fn unshaped(
        self: *Entry,
        gpa: std.mem.Allocator,
        segment: []const u8,
        start: usize,
        end: usize,
        out: *ShapedLists,
    ) std.mem.Allocator.Error!void {
        var at = start;
        while (at < end) {
            const cluster_end = @min(end, dvui.grapheme.next(segment, at));
            const glyph_start = out.glyphs.items.len;
            var x: f32 = 0;
            var utf8it = std.unicode.Utf8View.initUnchecked(segment[at..cluster_end]).iterator();
            while (utf8it.nextCodepoint()) |cp| {
                const gi = try self.glyphInfoGetOrReplacement(gpa, cp);
                try out.glyphs.append(gpa, .{ .key = cp, .x = x, .y = 0 });
                x += gi.advance;
            }
            try out.pieces.append(gpa, .{
                .end = @intCast(cluster_end),
                .advance = x,
                .glyph_start = @intCast(glyph_start),
                .glyph_end = @intCast(out.glyphs.items.len),
            });
            at = cluster_end;
        }
    }

    /// Adds the grapheme clusters of `segment[start..end]` shaped by HarfBuzz
    /// in face `face`, with the rest of the segment around them as context.
    /// A glyph is put in the first cluster of those HarfBuzz made it of, and
    /// each of them moves the pen by an even part of their advance.
    fn shapeRun(
        self: *Entry,
        gpa: std.mem.Allocator,
        segment: []const u8,
        start: usize,
        end: usize,
        face: u8,
        kerning: bool,
        out: *ShapedLists,
    ) std.mem.Allocator.Error!void {
        const hf = try self.hbFont(gpa, face);
        const buf = c.hb_buffer_create();
        defer c.hb_buffer_destroy(buf);
        c.hb_buffer_add_utf8(buf, segment.ptr, @intCast(segment.len), @intCast(start), @intCast(end - start));
        c.hb_buffer_guess_segment_properties(buf);
        // text is laid out from left to right only
        c.hb_buffer_set_direction(buf, c.HB_DIRECTION_LTR);
        const no_kerning: c.hb_feature_t = .{
            .tag = 'k' << 24 | 'e' << 16 | 'r' << 8 | 'n',
            .value = 0,
            .start = 0,
            .end = std.math.maxInt(c_uint),
        };
        c.hb_shape(hf.font, buf, if (kerning) null else &no_kerning, if (kerning) 0 else 1);
        if (c.hb_buffer_allocation_successful(buf) == 0) return error.OutOfMemory;

        var n: c_uint = 0;
        const infos_ptr = c.hb_buffer_get_glyph_infos(buf, &n);
        const positions_ptr = c.hb_buffer_get_glyph_positions(buf, null);
        const infos: []const c.hb_glyph_info_t = if (n == 0) &.{} else infos_ptr[0..n];
        const positions: []const c.hb_glyph_position_t = if (n == 0) &.{} else positions_ptr[0..n];

        var g: usize = 0;
        var at = start;
        while (at < end) {
            // the clusters of HarfBuzz and the grapheme clusters joined, so
            // that each holds the glyphs of whole clusters of both
            var unit_end = dvui.grapheme.next(segment, at);
            var k = g;
            while (true) {
                while (k < infos.len and infos[k].cluster < unit_end) k += 1;
                const next_cluster: usize = if (k < infos.len) infos[k].cluster else end;
                if (next_cluster <= unit_end or unit_end >= end) break;
                unit_end = @min(end, dvui.grapheme.boundaryAtOrAfter(segment, unit_end, next_cluster));
            }
            const glyphs = infos[g..k];

            var missing = false;
            for (glyphs) |info| missing = missing or info.codepoint == 0;
            if (missing) {
                try self.unshaped(gpa, segment, at, unit_end, out);
            } else {
                const glyph_start = out.glyphs.items.len;
                var pen: f32 = 0;
                for (glyphs, positions[g..k]) |info, pos| {
                    try out.glyphs.append(gpa, .{
                        .key = indexKey(face, info.codepoint),
                        .x = pen + @as(f32, @floatFromInt(pos.x_offset)) / 64,
                        .y = -@as(f32, @floatFromInt(pos.y_offset)) / 64,
                    });
                    pen += @as(f32, @floatFromInt(pos.x_advance)) / 64;
                }
                const clusters = dvui.grapheme.count(segment[at..unit_end]);
                var c_at = at;
                for (0..clusters) |i| {
                    c_at = dvui.grapheme.next(segment[0..unit_end], c_at);
                    try out.pieces.append(gpa, .{
                        .end = @intCast(c_at),
                        .advance = pen / @as(f32, @floatFromInt(clusters)),
                        .glyph_start = @intCast(if (i == 0) glyph_start else out.glyphs.items.len),
                        .glyph_end = @intCast(out.glyphs.items.len),
                    });
                }
            }
            g = k;
            at = unit_end;
        }
    }

    /// A grapheme cluster of a line as it is drawn.
    pub const Piece = struct {
        /// Its bytes in the line.
        start: usize,
        end: usize,
        /// The kerning added to the pen before it.
        kern: f32,
        /// How far it moves the pen, the kerning before it left out.
        advance: f32,
        /// Its glyphs, placed from the pen where it starts.
        glyphs: []const Placed,
    };

    pub const Placed = struct {
        gi: GlyphInfo,
        /// Right and down from the pen where its piece starts, in pixels.
        x: f32,
        y: f32,
    };

    pub const PiecesOptions = struct {
        kerning: bool = true,
        /// True to draw '\n' and '\r' as half a space, as `dvui.renderText` does.
        halfspace: bool = false,
        /// The byte offsets kerning is applied at, as `Font.TextSizeOptions` has them.
        kern_in: ?[]u32 = null,
        kern_out: ?[]u32 = null,
    };

    /// Returns an iterator over the grapheme clusters of `text` as they are
    /// drawn.  With HarfBuzz, `text` is cut into segments that are shaped
    /// and kept, else each code point is drawn with its own glyph, kerned
    /// with the one before it.
    pub fn pieces(self: *Entry, gpa: std.mem.Allocator, text: []const u8, opts: PiecesOptions) Pieces {
        var it: Pieces = .{ .entry = self, .gpa = gpa, .text = text, .opts = opts };
        if (opts.kern_in) |ki| {
            it.next_kern_byte = ki[0];
            it.next_kern_idx = 1;
        }
        return it;
    }

    pub const Pieces = struct {
        entry: *Entry,
        gpa: std.mem.Allocator,
        text: []const u8,
        opts: PiecesOptions,
        /// The byte offset where the next piece starts.
        pos: usize = 0,
        last_codepoint: u32 = 0,
        next_kern_idx: usize = 0,
        next_kern_byte: usize = 0,
        /// The segment being read, shaped, which starts at `seg_start`, and
        /// the index of its next piece.
        seg: ?Shaped = null,
        seg_start: usize = 0,
        seg_piece: usize = 0,
        /// The end of the segment being read unshaped.
        direct_end: usize = 0,
        /// True if the entry's face has no OpenType substitutions nor
        /// positionings, null until it is asked.
        simple: ?bool = null,
        /// True if the pieces are read only for their glyphs to be cached,
        /// which leaves their kerning out.
        glyphs_only: bool = false,
        buf: [max_glyphs]Placed = undefined,

        /// The most glyphs of a piece that are drawn.
        const max_glyphs = 32;

        /// Returns the next piece, or null at the end of the text.  Its
        /// glyphs are valid until the next call.
        pub fn next(it: *Pieces) std.mem.Allocator.Error!?Piece {
            if (it.pos >= it.text.len) return null;
            if (dvui.useHarfBuzz) {
                if (it.seg) |seg| {
                    if (it.seg_piece < seg.pieces.len) return try it.shapedPiece(seg);
                    it.seg = null;
                }
                if (it.pos >= it.direct_end) {
                    const simple = it.simple orelse blk: {
                        const s = (try it.entry.hbFont(it.gpa, 0)).simple;
                        it.simple = s;
                        break :blk s;
                    };
                    const run = if (simple) asciiRunLen(it.text[it.pos..]) else 0;
                    if (run > 0) {
                        it.direct_end = it.pos + run;
                        return try it.directPiece();
                    }
                    const segment = it.text[it.pos..][0..segmentLen(it.text[it.pos..])];
                    if (try it.entry.drawnUnshaped(it.gpa, segment)) {
                        it.direct_end = it.pos + segment.len;
                    } else {
                        it.seg = try it.entry.shape(it.gpa, segment, it.opts.kerning);
                        it.seg_start = it.pos;
                        it.seg_piece = 0;
                        // no kerning between a shaped segment and the next
                        it.last_codepoint = 0;
                        return try it.shapedPiece(it.seg.?);
                    }
                }
            }
            return try it.directPiece();
        }

        fn shapedPiece(it: *Pieces, seg: Shaped) std.mem.Allocator.Error!Piece {
            const sp = seg.pieces[it.seg_piece];
            it.seg_piece += 1;
            const start = it.pos;
            it.pos = it.seg_start + sp.end;
            var n: usize = 0;
            for (seg.glyphs[sp.glyph_start..sp.glyph_end]) |g| {
                if (n == max_glyphs) break;
                it.buf[n] = .{ .gi = try it.entry.glyphByKey(it.gpa, g.key), .x = g.x, .y = g.y };
                n += 1;
            }
            return .{ .start = start, .end = it.pos, .kern = 0, .advance = sp.advance, .glyphs = it.buf[0..n] };
        }

        /// Returns the grapheme cluster at `pos`, each code point drawn with
        /// its own glyph, or the control character there alone.
        fn directPiece(it: *Pieces) std.mem.Allocator.Error!Piece {
            const text = it.text;
            const start = it.pos;
            const b = text[start];
            if (b >= ascii_start and b < ascii_size and (start + 1 == text.len or text[start + 1] < 0x80)) {
                // printable ASCII before ASCII is a cluster of one glyph, always cached
                const gi = it.entry.glyph_info_ascii[b - ascii_start];
                const kern_before = if (it.kerns(start)) it.kernAt(start, b) else 0;
                it.buf[0] = .{ .gi = gi, .x = 0, .y = 0 };
                it.last_codepoint = b;
                it.pos = start + 1;
                return .{
                    .start = start,
                    .end = start + 1,
                    .kern = kern_before,
                    .advance = gi.advance,
                    .glyphs = it.buf[0..1],
                };
            }
            const end = if (isControlByte(b)) start + 1 else dvui.grapheme.next(text, start);
            var kern_before: f32 = 0;
            var x: f32 = 0;
            var n: usize = 0;
            var i = start;
            while (i < end) {
                const cplen = std.unicode.utf8ByteSequenceLength(text[i]) catch unreachable;
                const codepoint = std.unicode.utf8Decode(text[i..][0..cplen]) catch unreachable;

                // see `dvui.renderText`
                const halfspace = it.opts.halfspace and (codepoint == '\n' or codepoint == '\r');
                var gi = try it.entry.glyphInfoGetOrReplacement(it.gpa, if (halfspace) ' ' else codepoint);
                if (halfspace) gi.advance = @round(gi.advance * 0.5);

                if (it.kerns(i)) {
                    const kk = it.kernAt(i, codepoint);
                    if (i == start) kern_before = kk else x += kk;
                }

                if (n < max_glyphs) {
                    it.buf[n] = .{ .gi = gi, .x = x, .y = 0 };
                    n += 1;
                }
                x += gi.advance;
                it.last_codepoint = codepoint;
                i += cplen;
            }
            it.pos = end;
            return .{ .start = start, .end = end, .kern = kern_before, .advance = x, .glyphs = it.buf[0..n] };
        }

        /// True if the code point at byte `i` is kerned with the one before it.
        inline fn kerns(it: *const Pieces, i: usize) bool {
            return it.opts.kerning and !it.glyphs_only and it.last_codepoint != 0 and i >= it.next_kern_byte;
        }

        /// Returns the kerning between the last code point and `codepoint`,
        /// which starts at byte `i`, and moves on to the next byte of
        /// `kern_in` and records `i` in `kern_out` as the options ask.
        inline fn kernAt(it: *Pieces, i: usize, codepoint: u32) f32 {
            const kk = it.entry.kern(it.last_codepoint, codepoint);
            if (it.opts.kern_in) |ki| {
                if (it.next_kern_idx < ki.len) {
                    it.next_kern_byte = ki[it.next_kern_idx];
                    it.next_kern_idx += 1;
                }
            }
            if (kk != 0) if (it.opts.kern_out) |ko| {
                // fill in first 0
                for (ko) |*k| {
                    if (k.* == 0) {
                        k.* = @intCast(i);
                        break;
                    }
                }
            };
            return kk;
        }
    };

    /// Caches the glyphs `text` is drawn with, as `pieces` reads them, with
    /// no kerning measured.
    pub fn cacheGlyphs(
        self: *Entry,
        gpa: std.mem.Allocator,
        text: []const u8,
        opts: PiecesOptions,
    ) std.mem.Allocator.Error!void {
        var it = self.pieces(gpa, text, opts);
        it.glyphs_only = true;
        while (try it.next()) |_| {}
    }
};
