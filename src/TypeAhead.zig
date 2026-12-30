//! What a person types to reach an item of a menu or a dropdown by its words:
//! the characters typed within `timeout_ns` of each other are one search, which
//! reaches the item whose words start with them, case ignored.  A letter typed
//! again and again reaches the next item that starts with it each time, as
//! Windows' and GTK's lists and dropdowns have it.
//!
//! A widget keeps its search by an id of its own: `typed` adds a key to it, and
//! `keep` keeps it from one frame to the next while no key is typed.

/// The characters typed, folded by `fold`.
keys: [max]u21 = undefined,
len: u8 = 0,
/// When the last of them was typed, `dvui.frameTimeNS`.
last_ns: i128 = 0,

const TypeAhead = @This();

/// The time within which keys typed are one search: a second.
pub const timeout_ns: i128 = std.time.ns_per_s;

/// The most characters a search holds; those typed after are dropped.
pub const max = 32;

const data_key = "_type_ahead";

/// The search of `id` with `key` typed now added: a search of its own where the
/// last key was typed more than `timeout_ns` ago.
///
/// Only valid between `Window.begin`and `Window.end`.
pub fn typed(id: dvui.Id, key: u21) TypeAhead {
    const now = dvui.frameTimeNS();
    var search = dvui.dataGet(null, id, data_key, TypeAhead) orelse TypeAhead{};
    if (now - search.last_ns > timeout_ns) search.len = 0;
    if (search.len < max) {
        search.keys[search.len] = fold(key);
        search.len += 1;
    }
    search.last_ns = now;
    dvui.dataSet(null, id, data_key, search);
    return search;
}

/// Keeps the search of `id` to the next frame.  Call it in each frame the
/// widget is drawn in.
///
/// Only valid between `Window.begin`and `Window.end`.
pub fn keep(id: dvui.Id) void {
    _ = dvui.dataGet(null, id, data_key, TypeAhead);
}

/// Ends the search of `id`: the next key starts one.
///
/// Only valid between `Window.begin`and `Window.end`.
pub fn end(id: dvui.Id) void {
    dvui.dataRemove(null, id, data_key);
}

/// Whether every key of the search is one character, which then reaches the
/// next item that starts with it.
pub fn cycles(self: *const TypeAhead) bool {
    for (self.keys[1..self.len]) |k| if (k != self.keys[0]) return false;
    return self.len > 0;
}

/// Whether `words` start with the search, case ignored; with its first
/// character alone where it `cycles`.
pub fn matches(self: *const TypeAhead, words: []const u8) bool {
    const want = if (self.cycles()) self.keys[0..1] else self.keys[0..self.len];
    var it = (std.unicode.Utf8View.init(words) catch return false).iterator();
    for (want) |k| {
        const cp = it.nextCodepoint() orelse return false;
        if (fold(cp) != k) return false;
    }
    return true;
}

/// Of `count` items, the one the search reaches from `current`, the item
/// highlighted or chosen, or null for none: where it `cycles`, the next after
/// `current` that `matches`, from the first again past the last; otherwise
/// `current` where it still matches, else the next that does.  `context.words(i)`
/// gives the words of item `i`, or null for one the keys can't reach, as one
/// disabled.  Null where none matches.
pub fn pick(self: *const TypeAhead, count: usize, current: ?usize, context: anytype) ?usize {
    if (count == 0 or self.len == 0) return null;
    const start: usize = if (current) |c|
        (if (self.cycles()) c + 1 else c) % count
    else
        0;
    for (0..count) |n| {
        const i = (start + n) % count;
        const words = context.words(i) orelse continue;
        if (self.matches(words)) return i;
    }
    return null;
}

/// The items of `pick` as a slice of their words, each reachable.
pub const Words = struct {
    items: []const []const u8,

    pub fn words(self: Words, i: usize) ?[]const u8 {
        return self.items[i];
    }
};

/// The character a key event types for a search or an access key: the letter
/// or digit of a key, in lower case, or the one character of a text that is
/// not ASCII.  A key with Control, Command or AltGr types none.
pub fn typedKey(e: *const dvui.Event) ?u21 {
    switch (e.evt) {
        .key => |ke| {
            if (ke.action != .down) return null;
            if (ke.mod.control() or ke.mod.command() or ke.mod.has(.altgr)) return null;
            const n: u21 = @backingInt(ke.code);
            if (n <= @backingInt(dvui.enums.Key.z)) return 'a' + n;
            const zero: u21 = @backingInt(dvui.enums.Key.zero);
            if (n >= zero and n <= @backingInt(dvui.enums.Key.nine)) return '0' + (n - zero);
            return null;
        },
        .text => |te| {
            const txt = switch (te.action) {
                .value => |v| v.txt,
                .selection => return null,
            };
            const mod = dvui.currentWindow().modifiers;
            if (mod.control() or mod.command() or mod.has(.altgr)) return null;
            const len = std.unicode.utf8ByteSequenceLength(if (txt.len > 0) txt[0] else return null) catch return null;
            if (len != txt.len or len == 1) return null;
            return std.unicode.utf8Decode(txt) catch null;
        },
        else => return null,
    }
}

/// The character `cp` with its case folded, of any script: its simple case
/// folding, the one character Unicode folds it to, else its lower case of one
/// character, else itself.  Two characters that differ by their case alone
/// fold to one.
pub fn fold(cp: u21) u21 {
    if (cp < 128) return std.ascii.toLower(@intCast(cp));
    for (folds) |r| {
        if (r.first > cp) break;
        if (cp <= r.last and (cp - r.first) % r.stride == 0)
            return @intCast(@as(i32, cp) + r.delta);
    }
    return cp;
}

/// A range of characters `first` to `last`, every `stride`-th of them, that
/// fold to the character `delta` away.
const Fold = struct { first: u21, last: u21, delta: i32, stride: u2 };

/// The characters beyond ASCII whose case folds, in their order, from
/// Unicode 13.0's simple case folding and lower case.
const folds = [_]Fold{
    .{ .first = 0xB5, .last = 0xB5, .delta = 775, .stride = 1 },
    .{ .first = 0xC0, .last = 0xD6, .delta = 32, .stride = 1 },
    .{ .first = 0xD8, .last = 0xDE, .delta = 32, .stride = 1 },
    .{ .first = 0x100, .last = 0x12E, .delta = 1, .stride = 2 },
    .{ .first = 0x132, .last = 0x136, .delta = 1, .stride = 2 },
    .{ .first = 0x139, .last = 0x147, .delta = 1, .stride = 2 },
    .{ .first = 0x14A, .last = 0x176, .delta = 1, .stride = 2 },
    .{ .first = 0x178, .last = 0x178, .delta = -121, .stride = 1 },
    .{ .first = 0x179, .last = 0x17D, .delta = 1, .stride = 2 },
    .{ .first = 0x17F, .last = 0x17F, .delta = -268, .stride = 1 },
    .{ .first = 0x181, .last = 0x181, .delta = 210, .stride = 1 },
    .{ .first = 0x182, .last = 0x184, .delta = 1, .stride = 2 },
    .{ .first = 0x186, .last = 0x186, .delta = 206, .stride = 1 },
    .{ .first = 0x187, .last = 0x187, .delta = 1, .stride = 1 },
    .{ .first = 0x189, .last = 0x18A, .delta = 205, .stride = 1 },
    .{ .first = 0x18B, .last = 0x18B, .delta = 1, .stride = 1 },
    .{ .first = 0x18E, .last = 0x18E, .delta = 79, .stride = 1 },
    .{ .first = 0x18F, .last = 0x18F, .delta = 202, .stride = 1 },
    .{ .first = 0x190, .last = 0x190, .delta = 203, .stride = 1 },
    .{ .first = 0x191, .last = 0x191, .delta = 1, .stride = 1 },
    .{ .first = 0x193, .last = 0x193, .delta = 205, .stride = 1 },
    .{ .first = 0x194, .last = 0x194, .delta = 207, .stride = 1 },
    .{ .first = 0x196, .last = 0x196, .delta = 211, .stride = 1 },
    .{ .first = 0x197, .last = 0x197, .delta = 209, .stride = 1 },
    .{ .first = 0x198, .last = 0x198, .delta = 1, .stride = 1 },
    .{ .first = 0x19C, .last = 0x19C, .delta = 211, .stride = 1 },
    .{ .first = 0x19D, .last = 0x19D, .delta = 213, .stride = 1 },
    .{ .first = 0x19F, .last = 0x19F, .delta = 214, .stride = 1 },
    .{ .first = 0x1A0, .last = 0x1A4, .delta = 1, .stride = 2 },
    .{ .first = 0x1A6, .last = 0x1A6, .delta = 218, .stride = 1 },
    .{ .first = 0x1A7, .last = 0x1A7, .delta = 1, .stride = 1 },
    .{ .first = 0x1A9, .last = 0x1A9, .delta = 218, .stride = 1 },
    .{ .first = 0x1AC, .last = 0x1AC, .delta = 1, .stride = 1 },
    .{ .first = 0x1AE, .last = 0x1AE, .delta = 218, .stride = 1 },
    .{ .first = 0x1AF, .last = 0x1AF, .delta = 1, .stride = 1 },
    .{ .first = 0x1B1, .last = 0x1B2, .delta = 217, .stride = 1 },
    .{ .first = 0x1B3, .last = 0x1B5, .delta = 1, .stride = 2 },
    .{ .first = 0x1B7, .last = 0x1B7, .delta = 219, .stride = 1 },
    .{ .first = 0x1B8, .last = 0x1B8, .delta = 1, .stride = 1 },
    .{ .first = 0x1BC, .last = 0x1BC, .delta = 1, .stride = 1 },
    .{ .first = 0x1C4, .last = 0x1C4, .delta = 2, .stride = 1 },
    .{ .first = 0x1C5, .last = 0x1C5, .delta = 1, .stride = 1 },
    .{ .first = 0x1C7, .last = 0x1C7, .delta = 2, .stride = 1 },
    .{ .first = 0x1C8, .last = 0x1C8, .delta = 1, .stride = 1 },
    .{ .first = 0x1CA, .last = 0x1CA, .delta = 2, .stride = 1 },
    .{ .first = 0x1CB, .last = 0x1DB, .delta = 1, .stride = 2 },
    .{ .first = 0x1DE, .last = 0x1EE, .delta = 1, .stride = 2 },
    .{ .first = 0x1F1, .last = 0x1F1, .delta = 2, .stride = 1 },
    .{ .first = 0x1F2, .last = 0x1F4, .delta = 1, .stride = 2 },
    .{ .first = 0x1F6, .last = 0x1F6, .delta = -97, .stride = 1 },
    .{ .first = 0x1F7, .last = 0x1F7, .delta = -56, .stride = 1 },
    .{ .first = 0x1F8, .last = 0x21E, .delta = 1, .stride = 2 },
    .{ .first = 0x220, .last = 0x220, .delta = -130, .stride = 1 },
    .{ .first = 0x222, .last = 0x232, .delta = 1, .stride = 2 },
    .{ .first = 0x23A, .last = 0x23A, .delta = 10795, .stride = 1 },
    .{ .first = 0x23B, .last = 0x23B, .delta = 1, .stride = 1 },
    .{ .first = 0x23D, .last = 0x23D, .delta = -163, .stride = 1 },
    .{ .first = 0x23E, .last = 0x23E, .delta = 10792, .stride = 1 },
    .{ .first = 0x241, .last = 0x241, .delta = 1, .stride = 1 },
    .{ .first = 0x243, .last = 0x243, .delta = -195, .stride = 1 },
    .{ .first = 0x244, .last = 0x244, .delta = 69, .stride = 1 },
    .{ .first = 0x245, .last = 0x245, .delta = 71, .stride = 1 },
    .{ .first = 0x246, .last = 0x24E, .delta = 1, .stride = 2 },
    .{ .first = 0x345, .last = 0x345, .delta = 116, .stride = 1 },
    .{ .first = 0x370, .last = 0x372, .delta = 1, .stride = 2 },
    .{ .first = 0x376, .last = 0x376, .delta = 1, .stride = 1 },
    .{ .first = 0x37F, .last = 0x37F, .delta = 116, .stride = 1 },
    .{ .first = 0x386, .last = 0x386, .delta = 38, .stride = 1 },
    .{ .first = 0x388, .last = 0x38A, .delta = 37, .stride = 1 },
    .{ .first = 0x38C, .last = 0x38C, .delta = 64, .stride = 1 },
    .{ .first = 0x38E, .last = 0x38F, .delta = 63, .stride = 1 },
    .{ .first = 0x391, .last = 0x3A1, .delta = 32, .stride = 1 },
    .{ .first = 0x3A3, .last = 0x3AB, .delta = 32, .stride = 1 },
    .{ .first = 0x3C2, .last = 0x3C2, .delta = 1, .stride = 1 },
    .{ .first = 0x3CF, .last = 0x3CF, .delta = 8, .stride = 1 },
    .{ .first = 0x3D0, .last = 0x3D0, .delta = -30, .stride = 1 },
    .{ .first = 0x3D1, .last = 0x3D1, .delta = -25, .stride = 1 },
    .{ .first = 0x3D5, .last = 0x3D5, .delta = -15, .stride = 1 },
    .{ .first = 0x3D6, .last = 0x3D6, .delta = -22, .stride = 1 },
    .{ .first = 0x3D8, .last = 0x3EE, .delta = 1, .stride = 2 },
    .{ .first = 0x3F0, .last = 0x3F0, .delta = -54, .stride = 1 },
    .{ .first = 0x3F1, .last = 0x3F1, .delta = -48, .stride = 1 },
    .{ .first = 0x3F4, .last = 0x3F4, .delta = -60, .stride = 1 },
    .{ .first = 0x3F5, .last = 0x3F5, .delta = -64, .stride = 1 },
    .{ .first = 0x3F7, .last = 0x3F7, .delta = 1, .stride = 1 },
    .{ .first = 0x3F9, .last = 0x3F9, .delta = -7, .stride = 1 },
    .{ .first = 0x3FA, .last = 0x3FA, .delta = 1, .stride = 1 },
    .{ .first = 0x3FD, .last = 0x3FF, .delta = -130, .stride = 1 },
    .{ .first = 0x400, .last = 0x40F, .delta = 80, .stride = 1 },
    .{ .first = 0x410, .last = 0x42F, .delta = 32, .stride = 1 },
    .{ .first = 0x460, .last = 0x480, .delta = 1, .stride = 2 },
    .{ .first = 0x48A, .last = 0x4BE, .delta = 1, .stride = 2 },
    .{ .first = 0x4C0, .last = 0x4C0, .delta = 15, .stride = 1 },
    .{ .first = 0x4C1, .last = 0x4CD, .delta = 1, .stride = 2 },
    .{ .first = 0x4D0, .last = 0x52E, .delta = 1, .stride = 2 },
    .{ .first = 0x531, .last = 0x556, .delta = 48, .stride = 1 },
    .{ .first = 0x10A0, .last = 0x10C5, .delta = 7264, .stride = 1 },
    .{ .first = 0x10C7, .last = 0x10C7, .delta = 7264, .stride = 1 },
    .{ .first = 0x10CD, .last = 0x10CD, .delta = 7264, .stride = 1 },
    .{ .first = 0x13F8, .last = 0x13FD, .delta = -8, .stride = 1 },
    .{ .first = 0x1C80, .last = 0x1C80, .delta = -6222, .stride = 1 },
    .{ .first = 0x1C81, .last = 0x1C81, .delta = -6221, .stride = 1 },
    .{ .first = 0x1C82, .last = 0x1C82, .delta = -6212, .stride = 1 },
    .{ .first = 0x1C83, .last = 0x1C84, .delta = -6210, .stride = 1 },
    .{ .first = 0x1C85, .last = 0x1C85, .delta = -6211, .stride = 1 },
    .{ .first = 0x1C86, .last = 0x1C86, .delta = -6204, .stride = 1 },
    .{ .first = 0x1C87, .last = 0x1C87, .delta = -6180, .stride = 1 },
    .{ .first = 0x1C88, .last = 0x1C88, .delta = 35267, .stride = 1 },
    .{ .first = 0x1C90, .last = 0x1CBA, .delta = -3008, .stride = 1 },
    .{ .first = 0x1CBD, .last = 0x1CBF, .delta = -3008, .stride = 1 },
    .{ .first = 0x1E00, .last = 0x1E94, .delta = 1, .stride = 2 },
    .{ .first = 0x1E9B, .last = 0x1E9B, .delta = -58, .stride = 1 },
    .{ .first = 0x1E9E, .last = 0x1E9E, .delta = -7615, .stride = 1 },
    .{ .first = 0x1EA0, .last = 0x1EFE, .delta = 1, .stride = 2 },
    .{ .first = 0x1F08, .last = 0x1F0F, .delta = -8, .stride = 1 },
    .{ .first = 0x1F18, .last = 0x1F1D, .delta = -8, .stride = 1 },
    .{ .first = 0x1F28, .last = 0x1F2F, .delta = -8, .stride = 1 },
    .{ .first = 0x1F38, .last = 0x1F3F, .delta = -8, .stride = 1 },
    .{ .first = 0x1F48, .last = 0x1F4D, .delta = -8, .stride = 1 },
    .{ .first = 0x1F59, .last = 0x1F5F, .delta = -8, .stride = 2 },
    .{ .first = 0x1F68, .last = 0x1F6F, .delta = -8, .stride = 1 },
    .{ .first = 0x1F88, .last = 0x1F8F, .delta = -8, .stride = 1 },
    .{ .first = 0x1F98, .last = 0x1F9F, .delta = -8, .stride = 1 },
    .{ .first = 0x1FA8, .last = 0x1FAF, .delta = -8, .stride = 1 },
    .{ .first = 0x1FB8, .last = 0x1FB9, .delta = -8, .stride = 1 },
    .{ .first = 0x1FBA, .last = 0x1FBB, .delta = -74, .stride = 1 },
    .{ .first = 0x1FBC, .last = 0x1FBC, .delta = -9, .stride = 1 },
    .{ .first = 0x1FBE, .last = 0x1FBE, .delta = -7173, .stride = 1 },
    .{ .first = 0x1FC8, .last = 0x1FCB, .delta = -86, .stride = 1 },
    .{ .first = 0x1FCC, .last = 0x1FCC, .delta = -9, .stride = 1 },
    .{ .first = 0x1FD8, .last = 0x1FD9, .delta = -8, .stride = 1 },
    .{ .first = 0x1FDA, .last = 0x1FDB, .delta = -100, .stride = 1 },
    .{ .first = 0x1FE8, .last = 0x1FE9, .delta = -8, .stride = 1 },
    .{ .first = 0x1FEA, .last = 0x1FEB, .delta = -112, .stride = 1 },
    .{ .first = 0x1FEC, .last = 0x1FEC, .delta = -7, .stride = 1 },
    .{ .first = 0x1FF8, .last = 0x1FF9, .delta = -128, .stride = 1 },
    .{ .first = 0x1FFA, .last = 0x1FFB, .delta = -126, .stride = 1 },
    .{ .first = 0x1FFC, .last = 0x1FFC, .delta = -9, .stride = 1 },
    .{ .first = 0x2126, .last = 0x2126, .delta = -7517, .stride = 1 },
    .{ .first = 0x212A, .last = 0x212A, .delta = -8383, .stride = 1 },
    .{ .first = 0x212B, .last = 0x212B, .delta = -8262, .stride = 1 },
    .{ .first = 0x2132, .last = 0x2132, .delta = 28, .stride = 1 },
    .{ .first = 0x2160, .last = 0x216F, .delta = 16, .stride = 1 },
    .{ .first = 0x2183, .last = 0x2183, .delta = 1, .stride = 1 },
    .{ .first = 0x24B6, .last = 0x24CF, .delta = 26, .stride = 1 },
    .{ .first = 0x2C00, .last = 0x2C2E, .delta = 48, .stride = 1 },
    .{ .first = 0x2C60, .last = 0x2C60, .delta = 1, .stride = 1 },
    .{ .first = 0x2C62, .last = 0x2C62, .delta = -10743, .stride = 1 },
    .{ .first = 0x2C63, .last = 0x2C63, .delta = -3814, .stride = 1 },
    .{ .first = 0x2C64, .last = 0x2C64, .delta = -10727, .stride = 1 },
    .{ .first = 0x2C67, .last = 0x2C6B, .delta = 1, .stride = 2 },
    .{ .first = 0x2C6D, .last = 0x2C6D, .delta = -10780, .stride = 1 },
    .{ .first = 0x2C6E, .last = 0x2C6E, .delta = -10749, .stride = 1 },
    .{ .first = 0x2C6F, .last = 0x2C6F, .delta = -10783, .stride = 1 },
    .{ .first = 0x2C70, .last = 0x2C70, .delta = -10782, .stride = 1 },
    .{ .first = 0x2C72, .last = 0x2C72, .delta = 1, .stride = 1 },
    .{ .first = 0x2C75, .last = 0x2C75, .delta = 1, .stride = 1 },
    .{ .first = 0x2C7E, .last = 0x2C7F, .delta = -10815, .stride = 1 },
    .{ .first = 0x2C80, .last = 0x2CE2, .delta = 1, .stride = 2 },
    .{ .first = 0x2CEB, .last = 0x2CED, .delta = 1, .stride = 2 },
    .{ .first = 0x2CF2, .last = 0x2CF2, .delta = 1, .stride = 1 },
    .{ .first = 0xA640, .last = 0xA66C, .delta = 1, .stride = 2 },
    .{ .first = 0xA680, .last = 0xA69A, .delta = 1, .stride = 2 },
    .{ .first = 0xA722, .last = 0xA72E, .delta = 1, .stride = 2 },
    .{ .first = 0xA732, .last = 0xA76E, .delta = 1, .stride = 2 },
    .{ .first = 0xA779, .last = 0xA77B, .delta = 1, .stride = 2 },
    .{ .first = 0xA77D, .last = 0xA77D, .delta = -35332, .stride = 1 },
    .{ .first = 0xA77E, .last = 0xA786, .delta = 1, .stride = 2 },
    .{ .first = 0xA78B, .last = 0xA78B, .delta = 1, .stride = 1 },
    .{ .first = 0xA78D, .last = 0xA78D, .delta = -42280, .stride = 1 },
    .{ .first = 0xA790, .last = 0xA792, .delta = 1, .stride = 2 },
    .{ .first = 0xA796, .last = 0xA7A8, .delta = 1, .stride = 2 },
    .{ .first = 0xA7AA, .last = 0xA7AA, .delta = -42308, .stride = 1 },
    .{ .first = 0xA7AB, .last = 0xA7AB, .delta = -42319, .stride = 1 },
    .{ .first = 0xA7AC, .last = 0xA7AC, .delta = -42315, .stride = 1 },
    .{ .first = 0xA7AD, .last = 0xA7AD, .delta = -42305, .stride = 1 },
    .{ .first = 0xA7AE, .last = 0xA7AE, .delta = -42308, .stride = 1 },
    .{ .first = 0xA7B0, .last = 0xA7B0, .delta = -42258, .stride = 1 },
    .{ .first = 0xA7B1, .last = 0xA7B1, .delta = -42282, .stride = 1 },
    .{ .first = 0xA7B2, .last = 0xA7B2, .delta = -42261, .stride = 1 },
    .{ .first = 0xA7B3, .last = 0xA7B3, .delta = 928, .stride = 1 },
    .{ .first = 0xA7B4, .last = 0xA7BE, .delta = 1, .stride = 2 },
    .{ .first = 0xA7C2, .last = 0xA7C2, .delta = 1, .stride = 1 },
    .{ .first = 0xA7C4, .last = 0xA7C4, .delta = -48, .stride = 1 },
    .{ .first = 0xA7C5, .last = 0xA7C5, .delta = -42307, .stride = 1 },
    .{ .first = 0xA7C6, .last = 0xA7C6, .delta = -35384, .stride = 1 },
    .{ .first = 0xA7C7, .last = 0xA7C9, .delta = 1, .stride = 2 },
    .{ .first = 0xA7F5, .last = 0xA7F5, .delta = 1, .stride = 1 },
    .{ .first = 0xAB70, .last = 0xABBF, .delta = -38864, .stride = 1 },
    .{ .first = 0xFF21, .last = 0xFF3A, .delta = 32, .stride = 1 },
    .{ .first = 0x10400, .last = 0x10427, .delta = 40, .stride = 1 },
    .{ .first = 0x104B0, .last = 0x104D3, .delta = 40, .stride = 1 },
    .{ .first = 0x10C80, .last = 0x10CB2, .delta = 64, .stride = 1 },
    .{ .first = 0x118A0, .last = 0x118BF, .delta = 32, .stride = 1 },
    .{ .first = 0x16E40, .last = 0x16E5F, .delta = 32, .stride = 1 },
    .{ .first = 0x1E900, .last = 0x1E921, .delta = 34, .stride = 1 },
};

test "a character folds with its case, ASCII and beyond" {
    try std.testing.expectEqual(@as(u21, 'a'), fold('A'));
    try std.testing.expectEqual(@as(u21, '7'), fold('7'));
    try std.testing.expectEqual(@as(u21, 'ä'), fold('Ä'));
    try std.testing.expectEqual(@as(u21, 'ä'), fold('ä'));
    try std.testing.expectEqual(@as(u21, 'ł'), fold('Ł'));
    try std.testing.expectEqual(@as(u21, 'σ'), fold('Σ'));
    try std.testing.expectEqual(@as(u21, 'σ'), fold('ς'));
    try std.testing.expectEqual(@as(u21, 'ж'), fold('Ж'));
    try std.testing.expectEqual(@as(u21, 'ё'), fold('Ё'));
    try std.testing.expectEqual(@as(u21, 'ß'), fold('ẞ'));
    try std.testing.expectEqual(@as(u21, '日'), fold('日'));
    // the ranges are in their order and apart, so that the scan may stop
    for (folds[1..], folds[0 .. folds.len - 1]) |r, before| try std.testing.expect(r.first > before.last);
}

test "a search reaches the item that starts with it, a letter again the next" {
    const items = Words{ .items = &.{ "Apache", "BSD", "BSD Zero", "Unlicense", "Älter", "MIT" } };
    var search: TypeAhead = .{};
    search.keys[0] = 'b';
    search.len = 1;
    try std.testing.expectEqual(@as(?usize, 1), search.pick(6, 0, items));
    try std.testing.expectEqual(@as(?usize, 2), search.pick(6, 1, items));
    // past the last, from the first again
    try std.testing.expectEqual(@as(?usize, 1), search.pick(6, 2, items));
    search.keys[1] = 'b';
    search.len = 2;
    try std.testing.expect(search.cycles());
    try std.testing.expectEqual(@as(?usize, 2), search.pick(6, 1, items));
    // more letters keep the item that still starts with them
    search.keys[1] = 's';
    search.keys[2] = 'd';
    search.keys[3] = ' ';
    search.len = 4;
    try std.testing.expectEqual(@as(?usize, 2), search.pick(6, 1, items));
    search.len = 3;
    try std.testing.expectEqual(@as(?usize, 1), search.pick(6, 1, items));
    search.keys[0] = 'x';
    try std.testing.expectEqual(@as(?usize, null), search.pick(6, 1, items));
    // case ignored beyond ASCII
    search.keys[0] = fold('Ä');
    search.len = 1;
    try std.testing.expectEqual(@as(?usize, 4), search.pick(6, null, items));
}

test "an item the keys can't reach is passed over" {
    const Reach = struct {
        pub fn words(_: @This(), i: usize) ?[]const u8 {
            return if (i == 1) null else ([_][]const u8{ "Apple", "Apricot", "Avocado" })[i];
        }
    };
    var search: TypeAhead = .{};
    search.keys[0] = 'a';
    search.len = 1;
    try std.testing.expectEqual(@as(?usize, 2), search.pick(3, 0, Reach{}));
}

const std = @import("std");
const dvui = @import("dvui.zig");
