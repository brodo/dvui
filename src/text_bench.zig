//! A benchmark of measuring and drawing text, which runs only when dvui is
//! built with `-Dbench-text=true`, as
//! `zig build test -Dbackend=testing -Doptimize=ReleaseFast -Dbench-text=true -Dtest-filter=bench`.
//!
//! Each case lays out a scroll area of 3000 lines of text in each frame, and
//! prints the milliseconds a frame takes, the best of 5 rounds of 20 frames.

const std = @import("std");
const dvui = @import("dvui.zig");

const lines = 3000;
const rounds = 5;
const frames = 20;

const Case = struct {
    name: []const u8,
    font: dvui.Font,
    line: []const u8,
};

const aleo = "BenchAleo";

const cases = [_]Case{
    .{
        .name = "ASCII in Vera",
        .font = .{ .family = dvui.Font.array("Vera"), .size = 14 },
        .line = "The quick brown fox jumps over the lazy dog, 0123456789 times (said the list of lines).",
    },
    .{
        .name = "Latin with marks in Vera",
        .font = .{ .family = dvui.Font.array("Vera"), .size = 14 },
        .line = "Zoe\u{308} na\u{ef}ve cafe\u{301} \u{c5}ngstr\u{f6}m d\u{e9}j\u{e0} vu, Dvo\u{159}a\u{301}k " ++
            "u\u{308}ber Stra\u{df}e, S\u{30c}ibenik and Ma\u{f1}ana.",
    },
    .{
        .name = "ASCII in Aleo, which has GSUB",
        .font = .{ .family = dvui.Font.array(aleo), .size = 14 },
        .line = "The quick brown fox jumps over the lazy dog, 0123456789 times (said the list of lines).",
    },
};

var case: Case = undefined;

fn frame() !dvui.App.Result {
    if (case.font.findSource() == null) {
        try dvui.addFont(aleo, @embedFile("fonts/Aleo/static/Aleo-Regular.ttf"), null);
    }
    var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both });
    defer scroll.deinit();
    var tl = dvui.textLayout(@src(), .{}, .{ .expand = .horizontal, .font = case.font });
    defer tl.deinit();
    for (0..lines) |_| {
        tl.addText(case.line, .{});
        tl.addText("\n", .{});
    }
    return .ok;
}

test "bench: text measured and drawn" {
    if (!@import("build_options").bench_text) return error.SkipZigTest;

    for (cases) |c| {
        var t = try dvui.testing.init(.{
            .allocator = std.heap.smp_allocator,
            .window_size = .{ .w = 800, .h = 600 },
        });
        defer t.deinit();
        case = c;

        // the first frames fill the caches of glyphs and of what was shaped
        for (0..5) |_| _ = try dvui.testing.step(frame);

        var best: i96 = std.math.maxInt(i96);
        for (0..rounds) |_| {
            const start = std.Io.Clock.awake.now(dvui.io).nanoseconds;
            for (0..frames) |_| _ = try dvui.testing.step(frame);
            best = @min(best, std.Io.Clock.awake.now(dvui.io).nanoseconds - start);
        }
        const ms = @as(f64, @floatFromInt(best)) / frames / std.time.ns_per_ms;
        std.debug.print("bench: {s}: {d:.2} ms a frame\n", .{ c.name, ms });
    }
}
