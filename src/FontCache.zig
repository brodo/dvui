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
};

fn systemKey(question: SystemQuestion, weight: Font.Weight, style: Font.Style) u64 {
    var h = dvui.Hasher.init(0);
    h.update(&.{ @backingInt(question), @backingInt(weight), @backingInt(style) });
    switch (question) {
        .family => |f| h.update(f),
        .codepoint => |cp| h.update(std.mem.asBytes(&cp)),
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
        .codepoint = if (question == .codepoint) question.codepoint else null,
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
    bytes: [*]const u8,
    index: u32,
    /// stb_truetype: font units to pixels.  FreeType: 1.
    scale: f32,
    embolden: bool,
};

/// A face of an entry, its own or a fallback's.
const FaceRef = struct {
    face: *FaceHandle,
    scale: f32,
    embolden: bool,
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
    bytes: [*]const u8 = undefined,
    index: u32 = 0,
    /// The weight and style asked, in which fallbacks are looked for.
    weight: Font.Weight = .normal,
    style: Font.Style = .normal,
    /// Pixels per em of the face, to which a fallback's face is sized.
    em_px: f32 = 0,
    /// The faces of other fonts its glyphs were drawn from, opened as they
    /// were needed; a glyph's `face` is one more than its index here.
    fallbacks: std.ArrayList(Fallback) = .empty,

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

        self.bytes = source.bytes.ptr;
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

    fn closeFallbacks(self: *Entry, gpa: std.mem.Allocator) void {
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
        return .{ .face = &f.face, .scale = f.scale, .embolden = f.embolden };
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
        const flags: i32 = @bitCast(FreeType.glyph_load_flags);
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

    fn foundIn(self: *Entry, gpa: std.mem.Allocator, source: Source, codepoint: u32) std.mem.Allocator.Error!?Found {
        const face = (try self.fallbackFace(gpa, source)) orelse return null;
        const glyph = glyphIndex(self.faceRef(face).face, codepoint);
        return if (glyph == 0) null else .{ .face = face, .glyph = glyph };
    }

    /// The face of `source` in `fallbacks`, opened at the entry's size the
    /// first time; null for the entry's own source and for one that can't be
    /// opened.
    fn fallbackFace(self: *Entry, gpa: std.mem.Allocator, source: Source) std.mem.Allocator.Error!?u8 {
        if (source.bytes.ptr == self.bytes and source.index == self.index) return null;
        for (self.fallbacks.items, 1..) |f, i| {
            if (f.bytes == source.bytes.ptr and f.index == source.index) return @intCast(i);
        }
        if (self.fallbacks.items.len >= max_fallbacks) return null;
        try self.fallbacks.ensureUnusedCapacity(gpa, 1);

        const embolden = self.weight == .bold and source.weight != .bold;
        var fallback: Fallback = .{
            .face = undefined,
            .bytes = source.bytes.ptr,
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
            FreeType.intToError(c.FT_Set_Pixel_Sizes(fallback.face, px, px)) catch |err| {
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
            } else if (impl == .FreeType) blk: {
                self.loadGlyph(gi.face, gi.glyph) catch {
                    break :blk; // will skip the failing glyph
                };

                const bitmap = ref.face.*.*.glyph.*.bitmap;
                //std.debug.print("bitmap,{d},{d},{d}\n", .{codepoint, bitmap.width, bitmap.rows});
                row_height = @max(row_height, bitmap.rows);
                var row: i32 = 0;
                while (row < bitmap.rows) : (row += 1) {
                    var col: i32 = 0;
                    while (col < bitmap.width) : (col += 1) {
                        const src = bitmap.buffer[@as(usize, @intCast(row * bitmap.pitch + col))];

                        // because of the extra edge, offset by 1 row and 1 col
                        const di = @as(usize, @intCast((y + row + pad) * @as(i32, @trunc(s.w)) + (x + col + pad)));

                        // premultiplied white
                        pixels[di] = .{ .r = src, .g = src, .b = src, .a = src };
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
        var index1 = glyphIndex(&fce.face, codepoint1);
        var index2 = glyphIndex(&fce.face, codepoint2);
        if (fce.glyphInfoCached(codepoint1)) |g1| if (fce.glyphInfoCached(codepoint2)) |g2| {
            if (g1.face != g2.face or g1.glyph == no_glyph or g2.glyph == no_glyph) return 0;
            face = g1.face;
            index1 = g1.glyph;
            index2 = g2.glyph;
        };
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

        const kerning: bool = opts.kerning orelse true;
        var last_codepoint: u32 = 0;
        var next_kern_idx: u32 = 0;
        var next_kern_byte: u32 = 0;
        if (opts.kern_in) |ki| {
            next_kern_byte = ki[next_kern_idx];
            next_kern_idx += 1;
        }

        var i: usize = 0;
        while (i < text.len) {
            const cplen = std.unicode.utf8ByteSequenceLength(text[i]) catch unreachable;
            const codepoint = std.unicode.utf8Decode(text[i..][0..cplen]) catch unreachable;

            if (codepoint == '\n') {
                // newlines always terminate, and don't use any space
                ei += 1;
                break;
            }

            const gi = try self.glyphInfoGetOrReplacement(gpa, codepoint);

            if (kerning and last_codepoint != 0 and i >= next_kern_byte) {
                const kk = self.kern(last_codepoint, codepoint);
                x += if (snap) @round(kk) else kk;

                if (opts.kern_in) |ki| {
                    if (next_kern_idx < ki.len) {
                        next_kern_byte = ki[next_kern_idx];
                        next_kern_idx += 1;
                    }
                }

                if (kk != 0) {
                    if (opts.kern_out) |ko| {
                        // fill in first 0
                        for (ko) |*k| {
                            if (k.* == 0) {
                                k.* = @intCast(i);
                                break;
                            }
                        }
                    }
                }
            }

            i += cplen;
            last_codepoint = codepoint;

            const raw_adv = if (i == text.len - 1) gi.advance else gi.advance + letter_spacing * self.em_height;
            const adv = if (snap) @round(raw_adv) else raw_adv;

            // check if we want to include this glyph before updating stats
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

            // record that we processed this codepoint
            minx = @min(minx, x + gi.leftBearing);
            maxx = @max(maxx, x + gi.leftBearing + gi.w);
            maxadv = @max(maxadv, x + adv);
            maxx = @max(maxx, x + adv);

            miny = @min(miny, self.ascent - gi.topBearing);
            maxy = @max(maxy, self.ascent - gi.topBearing + gi.h);

            ei += cplen;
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
                    k.* = @intCast(i);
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
};
