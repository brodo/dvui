//! The colour bitmaps of an OpenType face, read from its CBLC and CBDT tables
//! or from its sbix table, as colour emoji fonts hold them.  Each bitmap is a
//! PNG, which FreeType decodes only when it is built with libpng; dvui
//! decodes it with stb_image.
const std = @import("std");

/// The tables of a face that hold its colour bitmaps.
pub const Tables = union(enum) {
    cbdt: struct { cblc: []const u8, cbdt: []const u8 },
    sbix: struct { sbix: []const u8, num_glyphs: u16, hmtx: []const u8, num_hmetrics: u16, units_per_em: u16 },
};

/// One size of a face's bitmaps.
pub const Strike = struct {
    /// Pixels per em.
    ppem: u16,
    /// Where its record starts: in CBLC, its BitmapSize; in sbix, the strike.
    offset: u32,
    /// The ascender less the descender in pixels, 0 where the table has none.
    line_height: u16,
};

/// The bitmap of a glyph in a strike, with its place in the strike's pixels.
pub const Bitmap = struct {
    png: []const u8,
    /// From the pen to its left edge, rightwards.
    left: i32,
    /// From the baseline to its top edge, upwards.
    top: i32,
    width: u32,
    height: u32,
    /// How far it moves the pen.
    advance: f32,
};

fn int(comptime T: type, b: []const u8, off: usize) ?T {
    const n = @sizeOf(T);
    if (off > b.len or b.len - off < n) return null;
    return std.mem.readInt(T, b[off..][0..n], .big);
}

fn slice(b: []const u8, off: usize, len: usize) ?[]const u8 {
    if (off > b.len or b.len - off < len) return null;
    return b[off..][0..len];
}

/// Returns the table `tag` of face `index` of the font file `bytes`, or null
/// if it has none.  A collection (`ttcf`) is read at the face's offset.
fn table(bytes: []const u8, index: u32, tag: *const [4]u8) ?[]const u8 {
    var dir: usize = 0;
    if (slice(bytes, 0, 4)) |head| if (std.mem.eql(u8, head, "ttcf")) {
        if (index >= int(u32, bytes, 8) orelse return null) return null;
        dir = int(u32, bytes, 12 + 4 * @as(usize, index)) orelse return null;
    };
    const num = int(u16, bytes, dir + 4) orelse return null;
    for (0..num) |i| {
        const rec = dir + 12 + 16 * i;
        const t = slice(bytes, rec, 4) orelse return null;
        if (!std.mem.eql(u8, t, tag)) continue;
        return slice(bytes, int(u32, bytes, rec + 8) orelse return null, int(u32, bytes, rec + 12) orelse return null);
    }
    return null;
}

/// Returns the colour bitmap tables of face `index` of `bytes`, CBLC and
/// CBDT where it has both, else sbix, else null.
pub fn find(bytes: []const u8, index: u32) ?Tables {
    if (table(bytes, index, "CBLC")) |cblc| if (table(bytes, index, "CBDT")) |cbdt|
        return .{ .cbdt = .{ .cblc = cblc, .cbdt = cbdt } };
    const sbix = table(bytes, index, "sbix") orelse return null;
    const maxp = table(bytes, index, "maxp") orelse return null;
    const hhea = table(bytes, index, "hhea") orelse return null;
    const head = table(bytes, index, "head") orelse return null;
    return .{ .sbix = .{
        .sbix = sbix,
        .num_glyphs = int(u16, maxp, 4) orelse return null,
        .hmtx = table(bytes, index, "hmtx") orelse return null,
        .num_hmetrics = int(u16, hhea, 34) orelse return null,
        .units_per_em = @max(1, int(u16, head, 18) orelse return null),
    } };
}

/// Returns the strike drawn at `ppem` pixels per em: the smallest as large,
/// else the largest; null if the tables have no strike of colour.
pub fn strike(tables: Tables, ppem: f32) ?Strike {
    var best: ?Strike = null;
    var it: StrikeIterator = .{ .tables = tables };
    while (it.next()) |s| {
        const b = best orelse {
            best = s;
            continue;
        };
        const s_fits = @as(f32, @floatFromInt(s.ppem)) >= ppem;
        const b_fits = @as(f32, @floatFromInt(b.ppem)) >= ppem;
        if (s_fits and (!b_fits or s.ppem < b.ppem)) best = s;
        if (!s_fits and !b_fits and s.ppem > b.ppem) best = s;
    }
    return best;
}

const StrikeIterator = struct {
    tables: Tables,
    i: u32 = 0,

    fn next(self: *StrikeIterator) ?Strike {
        while (true) {
            const i = self.i;
            self.i += 1;
            switch (self.tables) {
                .cbdt => |t| {
                    if (i >= int(u32, t.cblc, 4) orelse return null) return null;
                    const rec = 8 + 48 * @as(usize, i);
                    // only the strikes of 32 bits a pixel are of colour
                    if ((int(u8, t.cblc, rec + 46) orelse return null) != 32) continue;
                    const ascender = int(i8, t.cblc, rec + 16) orelse return null;
                    const descender = int(i8, t.cblc, rec + 17) orelse return null;
                    return .{
                        .ppem = int(u8, t.cblc, rec + 45) orelse return null,
                        .offset = @intCast(rec),
                        .line_height = @intCast(@max(0, @as(i16, ascender) - descender)),
                    };
                },
                .sbix => |t| {
                    if (i >= int(u32, t.sbix, 4) orelse return null) return null;
                    const off = int(u32, t.sbix, 8 + 4 * @as(usize, i)) orelse return null;
                    return .{ .ppem = int(u16, t.sbix, off) orelse return null, .offset = off, .line_height = 0 };
                },
            }
        }
    }
};

/// Returns the PNG of glyph `glyph` in strike `s`, or null if the strike has
/// none for it or it is not a PNG.
pub fn glyph(tables: Tables, s: Strike, glyph_id: u32) ?Bitmap {
    return switch (tables) {
        .cbdt => |t| cbdtGlyph(t.cblc, t.cbdt, s, glyph_id),
        .sbix => |t| sbixGlyph(t, s, glyph_id, 0),
    };
}

/// Returns a PNG's width and height, read from its header.
fn pngSize(png: []const u8) ?[2]u32 {
    if (!std.mem.eql(u8, slice(png, 0, 8) orelse return null, "\x89PNG\r\n\x1a\n")) return null;
    return .{ int(u32, png, 16) orelse return null, int(u32, png, 20) orelse return null };
}

/// Glyph metrics of CBDT: height, width, bearing x and y, advance.
fn metrics(b: []const u8, off: usize, png: []const u8) ?Bitmap {
    return .{
        .png = png,
        .height = int(u8, b, off) orelse return null,
        .width = int(u8, b, off + 1) orelse return null,
        .left = int(i8, b, off + 2) orelse return null,
        .top = int(i8, b, off + 3) orelse return null,
        .advance = @floatFromInt(int(u8, b, off + 4) orelse return null),
    };
}

fn cbdtGlyph(cblc: []const u8, cbdt: []const u8, s: Strike, gid: u32) ?Bitmap {
    const array: usize = int(u32, cblc, s.offset) orelse return null;
    const count = int(u32, cblc, s.offset + 8) orelse return null;
    for (0..count) |j| {
        const first = int(u16, cblc, array + 8 * j) orelse return null;
        const last = int(u16, cblc, array + 8 * j + 2) orelse return null;
        if (gid < first or gid > last) continue;
        const sub = array + (int(u32, cblc, array + 8 * j + 4) orelse return null);
        const index_format = int(u16, cblc, sub) orelse return null;
        const image_format = int(u16, cblc, sub + 2) orelse return null;
        const data: usize = int(u32, cblc, sub + 4) orelse return null;
        const body = sub + 8;
        const k: usize = gid - first;
        // the glyph's image in CBDT, and the subtable's metrics for format 19
        var start: usize = undefined;
        var big: ?usize = null;
        switch (index_format) {
            1, 3 => {
                const wide = index_format == 1;
                const a = offsetAt(cblc, body, k, wide) orelse return null;
                if ((offsetAt(cblc, body, k + 1, wide) orelse return null) <= a) return null;
                start = data + a;
            },
            2 => {
                start = data + (int(u32, cblc, body) orelse return null) * k;
                big = body + 4;
            },
            4, 5 => {
                const num = int(u32, cblc, if (index_format == 4) body else body + 12) orelse return null;
                const ids = if (index_format == 4) body + 4 else body + 16;
                const step: usize = if (index_format == 4) 4 else 2;
                const at = for (0..num) |n| {
                    if ((int(u16, cblc, ids + step * n) orelse return null) == gid) break n;
                } else return null;
                if (index_format == 4) {
                    start = data + (int(u16, cblc, ids + 4 * at + 2) orelse return null);
                } else {
                    start = data + (int(u32, cblc, body) orelse return null) * at;
                    big = body + 4;
                }
            },
            else => return null,
        }
        return switch (image_format) {
            17 => metrics(cbdt, start, pngAt(cbdt, start + 5) orelse return null),
            18 => metrics(cbdt, start, pngAt(cbdt, start + 8) orelse return null),
            19 => metrics(cblc, big orelse return null, pngAt(cbdt, start) orelse return null),
            else => null,
        };
    }
    return null;
}

/// Returns offset `k` of the array at `body`, of 32 bits each if `wide`, else of 16.
fn offsetAt(b: []const u8, body: usize, k: usize, wide: bool) ?u32 {
    if (wide) return int(u32, b, body + 4 * k);
    const v = int(u16, b, body + 2 * k) orelse return null;
    return v;
}

/// Returns the PNG at `off` of CBDT, after the length that leads it.
fn pngAt(cbdt: []const u8, off: usize) ?[]const u8 {
    return slice(cbdt, off + 4, int(u32, cbdt, off) orelse return null);
}

fn sbixGlyph(t: @FieldType(Tables, "sbix"), s: Strike, gid: u32, depth: u8) ?Bitmap {
    if (gid >= t.num_glyphs) return null;
    const at = @as(usize, s.offset) + 4 + 4 * @as(usize, gid);
    const a: usize = int(u32, t.sbix, at) orelse return null;
    const b: usize = int(u32, t.sbix, at + 4) orelse return null;
    if (b < a + 8) return null;
    const data = slice(t.sbix, @as(usize, s.offset) + a, b - a) orelse return null;
    const kind = data[4..8];
    // a glyph of type `dupe` is drawn as the glyph it names
    if (std.mem.eql(u8, kind, "dupe") and depth == 0)
        return sbixGlyph(t, s, int(u16, data, 8) orelse return null, 1);
    if (!std.mem.eql(u8, kind, "png ")) return null;
    const png = data[8..];
    const size = pngSize(png) orelse return null;
    const m = @min(gid, t.num_hmetrics -| 1);
    const units = int(u16, t.hmtx, 4 * @as(usize, m)) orelse return null;
    const origin_y = int(i16, data, 2) orelse return null;
    return .{
        .png = png,
        .left = int(i16, data, 0) orelse return null,
        .top = @as(i32, origin_y) + @as(i32, @intCast(size[1])),
        .width = size[0],
        .height = size[1],
        .advance = @as(f32, @floatFromInt(units)) * @as(f32, @floatFromInt(s.ppem)) /
            @as(f32, @floatFromInt(t.units_per_em)),
    };
}

test "a font without colour bitmaps has none" {
    try std.testing.expectEqual(null, find(@embedFile("fonts/bitstream-vera/Vera.ttf"), 0));
    try std.testing.expectEqual(null, find("", 0));
}
