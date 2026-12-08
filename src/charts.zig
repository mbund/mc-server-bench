//! Charts for the report: for one terrain and scenario, a panel per measure with a line per server
//! over player counts, or cow counts, on a log scale so a server using a little and one using
//! thousands of times more both read, with the bench's limits marked, drawn as one SVG file.
//! Measures of different units never share a panel.

const std = @import("std");
const server_module = @import("server.zig");
const config = @import("config.zig");

const Server = server_module.Kind;

/// A log scale with a line at every power of ten, or of two, or a linear one.
pub const Scale = enum { log, log2, linear };

pub const Measure = struct {
    title: []const u8,
    unit: []const u8,
    path: []const []const u8,
    /// Whether the value counts only where the server reports its own tick times.
    reported: bool = false,
    /// Whether the value is a rate over the measured window, which a join burst has none of: its
    /// window lasts as long as its players take to join.
    rate: bool = false,
    /// What a result is multiplied by to read in `unit`.
    factor: f64 = 1,
    scale: Scale = .log,
    /// A line drawn across the panel at the limit the bench holds servers to.
    limit: ?Threshold = null,
};

pub const measures = [_]Measure{
    .{ .title = "CPU time per tick", .unit = "ms", .path = &.{ "window", "cpu_ms_per_tick" } },
    .{ .title = "Mean tick time (mspt)", .unit = "ms", .path = &.{ "window", "mspt", "mean_ms" }, .reported = true, .limit = .{ .value = config.limits.mspt, .label = "tick budget" } },
    .{ .title = "Received per player", .unit = "KB/s", .path = &.{ "window", "received_kb_per_s_per_player" }, .rate = true },
    // In a join burst, what each join took, in place of the rate.
    .{ .title = "Received per join", .unit = "MB", .path = &.{ "burst", "received", "mb_per_player" }, .scale = .linear },
    // Memory reads against the machine's, up to all of it, doubling at every line.
    .{ .title = "Peak memory", .unit = "GB", .path = &.{"peak_rss_mb"}, .factor = 1.0 / 1024.0, .scale = .log2 },
    .{ .title = "Action acknowledged p99", .unit = "ms", .path = &.{ "window", "action_p99_ms" }, .limit = .{ .value = config.limits.action_p99_ms, .label = "limit" } },
    // In a join burst alone, as no other scenario times one: how long its players took to hold
    // their full view, the typical one and the last.
    .{ .title = "Join to full view, p50", .unit = "s", .path = &.{ "burst", "view", "p50_s" } },
    .{ .title = "Join to full view, p100", .unit = "s", .path = &.{ "burst", "view", "p100_s" } },
};

/// A value marked across a panel with a dashed line and its label, which the panel's range always
/// takes in.
pub const Threshold = struct {
    value: f64,
    label: []const u8,
};

/// One server's values in a panel, one per player count, null where it has no result or a value
/// its scale cannot show.
pub const Series = struct {
    server: Server,
    values: []const ?f64,
};

pub const Panel = struct {
    measure: Measure,
    series: []const Series,
    /// Lines across the panel besides the measure's limit, such as the machine's memory.
    thresholds: []const Threshold = &.{},
    /// The top of the scale, which the panel reaches whatever its values: on a log scale it ends
    /// there rather than at the next decade.
    top: ?f64 = null,
};

/// A fixed color for every server, so a server keeps its color in every chart. Seven hues that
/// keep apart for every kind of color vision as neighbours, on light and dark pages alike. Lines
/// cross, so their names at the line ends and the legend tell them apart, never color alone.
const colors = [_][]const u8{ "#3987e5", "#d95926", "#199e70", "#c98500", "#d55181", "#9085e9", "#e66767" };

comptime {
    if (std.enums.values(Server).len > colors.len) @compileError("every server needs a color of its own");
}

const margin = 16;
const panel_width = 480;
const panel_height = 300;
const gap = 20;
const width = 2 * margin + 2 * panel_width + gap;
const header = 64;
/// Inside a panel: room for the title above, the decade labels left, the player counts below and
/// the server names right, which fit a mark and the longest name, 16 characters of 12 pixel
/// monospace.
const plot_left = 52;
const plot_right = 164;
/// From the plot's right edge: where a name's colored mark starts, and where its text starts.
const mark_offset = 14;
const name_offset = mark_offset + 22;
const plot_top = 34;
const plot_bottom = 40;
const label_spacing = 13;

/// `axis` names what the counts count, players or cows.
pub fn svg(allocator: std.mem.Allocator, title: []const u8, axis: []const u8, counts: []const u64, panels: []const Panel) ![]u8 {
    std.debug.assert(counts.len >= 2);
    var output: std.Io.Writer.Allocating = .init(allocator);
    const writer = &output.writer;
    const rows = (panels.len + 1) / 2;
    const height = header + rows * (panel_height + gap);
    try begin(writer, height, title);
    try legend(writer, panels);
    for (panels, 0..) |panel, index| {
        const x: f64 = @floatFromInt(margin + (index % 2) * (panel_width + gap));
        const y: f64 = @floatFromInt(header + (index / 2) * (panel_height + gap));
        try drawPanel(allocator, writer, x, y, axis, counts, panel);
    }
    try writer.writeAll("</svg>\n");
    return output.toOwnedSlice();
}

/// Every server in any panel, in the fixed order, with its color.
fn legend(writer: *std.Io.Writer, panels: []const Panel) !void {
    var x: f64 = margin;
    for (std.enums.values(Server), 0..) |server, slot| {
        const present = found: {
            for (panels) |panel| for (panel.series) |series| if (series.server == server) break :found true;
            break :found false;
        };
        if (!present) continue;
        try writer.print("<line x1=\"{d:.1}\" y1=\"42\" x2=\"{d:.1}\" y2=\"42\" stroke=\"{s}\" stroke-width=\"2\"/><circle class=\"ring\" cx=\"{d:.1}\" cy=\"42\" r=\"4\" fill=\"{s}\" stroke-width=\"2\"/>", .{ x, x + 18, colors[slot], x + 9, colors[slot] });
        try writer.print("<text class=\"t1\" x=\"{d:.1}\" y=\"46\">{s}</text>\n", .{ x + 24, @tagName(server) });
        x += 24 + 7.2 * @as(f64, @floatFromInt(@tagName(server).len)) + 18;
    }
}

fn drawPanel(allocator: std.mem.Allocator, writer: *std.Io.Writer, x: f64, y: f64, axis: []const u8, counts: []const u64, panel: Panel) !void {
    const linear = panel.measure.scale == .linear;
    try writer.print("<text class=\"t1 panel\" x=\"{d:.1}\" y=\"{d:.1}\">{s} ({s}{s})</text>\n", .{ x, y + 16, panel.measure.title, panel.measure.unit, switch (panel.measure.scale) {
        .linear => "",
        .log => ", log scale",
        .log2 => ", log scale, doubling",
    } });
    const left = x + plot_left;
    const right = x + panel_width - plot_right;
    const top = y + plot_top;
    const bottom = y + panel_height - plot_bottom;

    var minimum = std.math.inf(f64);
    var maximum = -std.math.inf(f64);
    for (panel.series) |series| for (series.values) |value| if (plotted(value)) |v| {
        minimum = @min(minimum, v);
        maximum = @max(maximum, v);
    };
    if (minimum > maximum) {
        try writer.print("<text class=\"t2\" x=\"{d:.1}\" y=\"{d:.1}\">No server reports this measure here.</text>\n", .{ left, (top + bottom) / 2 });
        return;
    }
    // Every threshold shows, however far the results keep from it.
    var thresholds: std.ArrayList(Threshold) = .empty;
    if (panel.measure.limit) |limit| try thresholds.append(allocator, limit);
    try thresholds.appendSlice(allocator, panel.thresholds);
    for (thresholds.items) |threshold| {
        minimum = @min(minimum, threshold.value);
        maximum = @max(maximum, threshold.value);
    }
    if (panel.top) |reach| maximum = @max(maximum, reach);
    const base: f64 = if (panel.measure.scale == .log2) 2 else 10;
    const range: Range = if (linear) .linear(maximum) else if (panel.top != null) .logTo(base, minimum, maximum) else .log(base, minimum, maximum);
    const scale = struct {
        fn at(value: f64, r: Range, t: f64, b: f64) f64 {
            return b - r.fraction(value) * (b - t);
        }
    }.at;

    // A recessive line at every power of the scale's base, or every step of a linear one, labelled.
    var mark_label: [32]u8 = undefined;
    var mark = range.first();
    while (mark <= range.high * (1 + 1e-9)) : (mark = range.next(mark)) {
        const at = scale(mark, range, top, bottom);
        try writer.print("<line class=\"grid\" x1=\"{d:.1}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\" stroke-width=\"1\"/>", .{ left, at, right, at });
        try writer.print("<text class=\"t2\" x=\"{d:.1}\" y=\"{d:.1}\" text-anchor=\"end\">{s}</text>\n", .{ left - 6, at + 4, range.label(&mark_label, mark) });
    }
    // Each threshold as a dashed line with its value, above it and clear of the server names.
    for (thresholds.items) |threshold| {
        const at = scale(threshold.value, range, top, bottom);
        try writer.print("<line class=\"limit\" x1=\"{d:.1}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\" stroke-width=\"1.5\" stroke-dasharray=\"6 4\"/>", .{ left, at, right, at });
        try writer.print("<text class=\"limit-text\" x=\"{d:.1}\" y=\"{d:.1}\">{s} {d} {s}</text>\n", .{ left + 4, at - 4, threshold.label, rounded(threshold.value), panel.measure.unit });
    }
    try writer.print("<line class=\"axis\" x1=\"{d:.1}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\" stroke-width=\"1\"/>\n", .{ left, bottom, right, bottom });
    var shown: [64]bool = undefined;
    for (counts, 0..) |players, index| {
        if (!countsShown(counts, left, right, &shown)[index]) continue;
        try writer.print("<text class=\"t2\" x=\"{d:.1}\" y=\"{d:.1}\" text-anchor=\"middle\">{d}</text>\n", .{ column(index, counts.len, left, right), bottom + 16, players });
    }
    try writer.print("<text class=\"t2\" x=\"{d:.1}\" y=\"{d:.1}\" text-anchor=\"middle\">{s}</text>\n", .{ (left + right) / 2, bottom + 32, axis });

    // Lines join consecutive results, leaving a gap where one is missing.
    for (panel.series) |series| {
        const color = colors[@intFromEnum(series.server)];
        var previous: ?[2]f64 = null;
        for (series.values, 0..) |value, index| {
            const point: ?[2]f64 = if (plotted(value)) |v| .{ column(index, counts.len, left, right), scale(v, range, top, bottom) } else null;
            if (previous != null and point != null) try writer.print("<line x1=\"{d:.1}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\" stroke=\"{s}\" stroke-width=\"2\" stroke-linecap=\"round\"/>", .{ previous.?[0], previous.?[1], point.?[0], point.?[1], color });
            previous = point;
        }
    }
    for (panel.series) |series| {
        const color = colors[@intFromEnum(series.server)];
        for (series.values, 0..) |value, index| if (plotted(value)) |v| {
            try writer.print("<circle class=\"ring\" cx=\"{d:.1}\" cy=\"{d:.1}\" r=\"4\" fill=\"{s}\" stroke-width=\"2\"><title>{s}, {d} {s}: {d:.2} {s}</title></circle>", .{ column(index, counts.len, left, right), scale(v, range, top, bottom), color, @tagName(series.server), counts[index], axis, v, panel.measure.unit });
        };
    }
    try writer.writeByte('\n');

    // The servers' names right of the plot, ranked by their last result, the highest on top, each
    // as near its line's end as the ranking lets it be, with its color's mark before it.
    const Label = struct { server: Server, value: f64, y: f64 };
    var labels: std.ArrayList(Label) = .empty;
    for (panel.series) |series| {
        var index = series.values.len;
        while (index > 0) : (index -= 1) if (plotted(series.values[index - 1])) |v| {
            try labels.append(allocator, .{ .server = series.server, .value = v, .y = scale(v, range, top, bottom) });
            break;
        };
    }
    std.mem.sort(Label, labels.items, {}, struct {
        fn higher(_: void, a: Label, b: Label) bool {
            return if (a.value != b.value) a.value > b.value else @intFromEnum(a.server) < @intFromEnum(b.server);
        }
    }.higher);
    const wanted = try allocator.alloc(f64, labels.items.len);
    for (labels.items, wanted) |label, *height| height.* = label.y;
    const placed = try allocator.alloc(f64, labels.items.len);
    stack(wanted, top, bottom, label_spacing, placed);
    for (labels.items, placed) |label, height| {
        const color = colors[@intFromEnum(label.server)];
        const swatch = right + mark_offset;
        try writer.print("<line x1=\"{d:.1}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\" stroke=\"{s}\" stroke-width=\"2\"/><circle class=\"ring\" cx=\"{d:.1}\" cy=\"{d:.1}\" r=\"3.5\" fill=\"{s}\" stroke-width=\"1.5\"/>", .{ swatch, height, swatch + 16, height, color, swatch + 8, height, color });
        try writer.print("<text class=\"t1\" x=\"{d:.1}\" y=\"{d:.1}\">{s}</text>\n", .{ right + name_offset, height + 4, @tagName(label.server) });
    }
}

/// Heights for names in the order given, each at least `spacing` below the one before and all
/// between `top` and `bottom`, as near the heights wanted as that leaves room for: a run of names
/// that would overlap centers on where they want to be.
fn stack(wanted: []const f64, top: f64, bottom: f64, spacing: f64, placed: []f64) void {
    std.debug.assert(wanted.len == placed.len);
    const count = wanted.len;
    if (count == 0) return;
    // With each name's spacing taken off its height, the heights may only rise. Names pool into
    // runs, each at the mean of what its names want, merged while one sits higher than the next.
    const Run = struct { start: usize, sum: f64, len: f64 };
    var runs: [std.enums.values(Server).len]Run = undefined;
    std.debug.assert(count <= runs.len);
    var depth: usize = 0;
    for (wanted, 0..) |y, index| {
        runs[depth] = .{ .start = index, .sum = y - @as(f64, @floatFromInt(index)) * spacing, .len = 1 };
        depth += 1;
        while (depth > 1 and runs[depth - 2].sum / runs[depth - 2].len > runs[depth - 1].sum / runs[depth - 1].len) {
            runs[depth - 2].sum += runs[depth - 1].sum;
            runs[depth - 2].len += runs[depth - 1].len;
            depth -= 1;
        }
    }
    // Each name at its run's mean, kept within the plot, the last no lower than its bottom.
    const lowest = @max(top, bottom - @as(f64, @floatFromInt(count - 1)) * spacing);
    for (runs[0..depth], 0..) |run, at| {
        const end = if (at + 1 < depth) runs[at + 1].start else count;
        const mean = std.math.clamp(run.sum / run.len, top, lowest);
        for (placed[run.start..end], run.start..) |*y, index| y.* = mean + @as(f64, @floatFromInt(index)) * spacing;
    }
}

test "names stay where they want to be when they have room" {
    var placed: [3]f64 = undefined;
    stack(&.{ 10, 50, 90 }, 0, 100, 13, &placed);
    try std.testing.expectEqualSlices(f64, &.{ 10, 50, 90 }, &placed);
}

test "names that would overlap center on where they want to be, in their order" {
    var placed: [3]f64 = undefined;
    // All three want 50: the middle one keeps it, the others a step either side.
    stack(&.{ 50, 50, 50 }, 0, 100, 13, &placed);
    try std.testing.expectEqualSlices(f64, &.{ 37, 50, 63 }, &placed);
    // One far above keeps its place while the two that crowd part around theirs.
    stack(&.{ 5, 60, 62 }, 0, 100, 13, &placed);
    try std.testing.expectEqualSlices(f64, &.{ 5, 54.5, 67.5 }, &placed);
}

test "names stay within the plot, as many as there are servers" {
    var placed: [std.enums.values(Server).len]f64 = undefined;
    const wanted: [placed.len]f64 = @splat(100);
    stack(&wanted, 0, 100, 13, &placed);
    try std.testing.expectEqual(@as(f64, 100), placed[placed.len - 1]);
    for (placed[1..], placed[0 .. placed.len - 1]) |after, before| try std.testing.expectEqual(@as(f64, 13), after - before);
    stack(&.{ -40, -30 }, 0, 100, 13, placed[0..2]);
    try std.testing.expectEqualSlices(f64, &.{ 0, 13 }, placed[0..2]);
}

/// Where values sit on a panel: from the power of `base` at `low` to the one at `high` on a log
/// scale, or from nothing to `high` in even steps on a linear one.
const Range = struct {
    scale: Scale,
    low: f64,
    high: f64,
    step: f64 = 0,
    base: f64 = 10,

    fn log(base: f64, minimum: f64, maximum: f64) Range {
        const low = @floor(std.math.log(f64, base, minimum));
        var high = @ceil(std.math.log(f64, base, maximum));
        if (high <= low) high = low + 1;
        return .{ .scale = .log, .low = std.math.pow(f64, base, low), .high = std.math.pow(f64, base, high), .base = base };
    }

    /// From the power of `base` below `minimum` to `maximum` itself, as memory reads up to the
    /// machine's.
    fn logTo(base: f64, minimum: f64, maximum: f64) Range {
        var low = std.math.pow(f64, base, @floor(std.math.log(f64, base, minimum)));
        if (low >= maximum) low /= base;
        return .{ .scale = .log, .low = low, .high = maximum, .base = base };
    }

    /// Steps of 1, 2 or 5 times a power of ten, about eight of them to the top.
    fn linear(maximum: f64) Range {
        const step = niceStep(maximum / 8);
        return .{ .scale = .linear, .low = 0, .high = @ceil(maximum / step) * step, .step = step };
    }

    /// How far up the panel a value sits, from 0 at the bottom to 1 at the top.
    fn fraction(range: Range, value: f64) f64 {
        return switch (range.scale) {
            .log, .log2 => (std.math.log10(value) - std.math.log10(range.low)) / (std.math.log10(range.high) - std.math.log10(range.low)),
            .linear => value / range.high,
        };
    }

    fn first(range: Range) f64 {
        return range.low;
    }

    fn next(range: Range, mark: f64) f64 {
        return switch (range.scale) {
            .log, .log2 => mark * range.base,
            .linear => mark + range.step,
        };
    }

    fn label(range: Range, buffer: []u8, mark: f64) []const u8 {
        return switch (range.scale) {
            .log, .log2 => if (range.base == 10) decadeLabel(buffer, @intFromFloat(@round(std.math.log10(mark)))) else std.fmt.bufPrint(buffer, "{d}", .{mark}) catch "?",
            .linear => std.fmt.bufPrint(buffer, "{d}", .{rounded(mark)}) catch "?",
        };
    }
};

fn niceStep(raw: f64) f64 {
    std.debug.assert(raw > 0 and std.math.isFinite(raw));
    const power = std.math.pow(f64, 10, @floor(std.math.log10(raw)));
    for ([_]f64{ 1, 2, 5 }) |multiple| if (multiple * power >= raw) return multiple * power;
    return 10 * power;
}

/// A value as a label shows it, to a tenth.
fn rounded(value: f64) f64 {
    return @round(value * 10) / 10;
}

test "memory on a machine of 15.6 GB reads in steps of 2 GB up to 16" {
    const range: Range = .linear(15.6);
    try std.testing.expectEqual(@as(f64, 2), range.step);
    try std.testing.expectEqual(@as(f64, 16), range.high);
    try std.testing.expectEqual(@as(f64, 0.5), range.fraction(8));
}

test "memory on a machine of 15.6 GB reads on a log scale up to 15.6, not the next decade" {
    const range: Range = .logTo(10, 0.14, 15.6);
    try std.testing.expectEqual(@as(f64, 0.1), range.low);
    try std.testing.expectEqual(@as(f64, 15.6), range.high);
    try std.testing.expectEqual(@as(f64, 1), range.fraction(15.6));
}


test "memory on a machine of 15.6 GB reads doubling from a power of two up to 15.6" {
    const range: Range = .logTo(2, 0.14, 15.6);
    try std.testing.expectEqual(@as(f64, 0.125), range.low);
    try std.testing.expectEqual(@as(f64, 15.6), range.high);
    var buffer: [32]u8 = undefined;
    var labels: [8][]const u8 = undefined;
    var count: usize = 0;
    var mark = range.first();
    while (mark <= range.high) : (mark = range.next(mark)) {
        labels[count] = try std.testing.allocator.dupe(u8, range.label(&buffer, mark));
        count += 1;
    }
    defer for (labels[0..count]) |text| std.testing.allocator.free(text);
    try std.testing.expectEqual(@as(usize, 7), count);
    try std.testing.expectEqualStrings("0.125", labels[0]);
    try std.testing.expectEqualStrings("1", labels[3]);
    try std.testing.expectEqualStrings("8", labels[6]);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), range.fraction(@sqrt(0.125 * 15.6)), 1e-9);
}
test "a limit beyond every result still lies within a log range" {
    const range: Range = .log(10, 0.3, 250);
    try std.testing.expect(range.fraction(250) <= 1 and range.fraction(0.3) >= 0);
    try std.testing.expectEqual(@as(f64, 0.1), range.low);
    try std.testing.expectEqual(@as(f64, 1000), range.high);
}

/// Width of one character of 12 pixel monospace, and the space kept between two count labels.
const digit_width = 7.2;
const label_gap = 6;

/// Which counts below a panel are labelled: each that fits beside the last one labelled, and the
/// last count always, dropping the one before it where they would touch. A ramp of fifteen
/// steps leaves less room than three digits take, and every point still names its count.
fn countsShown(counts: []const u64, left: f64, right: f64, shown: []bool) []const bool {
    std.debug.assert(counts.len <= shown.len);
    const result = shown[0..counts.len];
    @memset(result, false);
    var kept: ?usize = null;
    for (counts, 0..) |count, index| {
        const half = digits(count) * digit_width / 2;
        const at = column(index, counts.len, left, right);
        if (kept) |before| {
            const edge = column(before, counts.len, left, right) + digits(counts[before]) * digit_width / 2 + label_gap;
            if (at - half < edge) {
                if (index != counts.len - 1) continue;
                result[before] = false;
            }
        }
        result[index] = true;
        kept = index;
    }
    return result;
}

fn digits(count: u64) f64 {
    var value = count;
    var length: f64 = 1;
    while (value >= 10) : (value /= 10) length += 1;
    return length;
}

test "count labels never touch, and the first and last are always shown" {
    const ramp = [_]u64{ 1, 2, 4, 8, 16, 24, 32, 48, 64, 96, 128, 192, 256, 384, 512 };
    var shown: [64]bool = undefined;
    const result = countsShown(&ramp, 0, 296, &shown);
    try std.testing.expect(result[0] and result[ramp.len - 1]);
    var previous: ?usize = null;
    for (result, 0..) |label, index| {
        if (!label) continue;
        if (previous) |before| {
            const gap_between = column(index, ramp.len, 0, 296) - column(before, ramp.len, 0, 296);
            try std.testing.expect(gap_between >= (digits(ramp[index]) + digits(ramp[before])) * digit_width / 2 + label_gap);
        }
        previous = index;
    }
    // Two counts far apart both show.
    try std.testing.expect(countsShown(&.{ 16, 4096 }, 0, 296, &shown)[0]);
}

fn column(index: usize, count: usize, left: f64, right: f64) f64 {
    return left + (right - left) * @as(f64, @floatFromInt(index)) / @as(f64, @floatFromInt(count - 1));
}

/// 0.01, 0.1, 1, 10, 100, 1000, 10k, 100k, 1M and so on.
fn decadeLabel(buffer: []u8, decade: i32) []const u8 {
    if (decade < 0) {
        var at: usize = 0;
        buffer[0] = '0';
        buffer[1] = '.';
        at = 2;
        for (0..@intCast(-decade - 1)) |_| {
            buffer[at] = '0';
            at += 1;
        }
        buffer[at] = '1';
        return buffer[0 .. at + 1];
    }
    const suffixes = [_][]const u8{ "", "k", "M", "G" };
    const group: usize = @min(@as(usize, @intCast(decade)) / 3, suffixes.len - 1);
    const zeros = @as(usize, @intCast(decade)) - group * 3;
    buffer[0] = '1';
    for (0..zeros) |at| buffer[1 + at] = '0';
    @memcpy(buffer[1 + zeros ..][0..suffixes[group].len], suffixes[group]);
    return buffer[0 .. 1 + zeros + suffixes[group].len];
}

test "decades label as numbers" {
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("0.01", decadeLabel(&buffer, -2));
    try std.testing.expectEqualStrings("1", decadeLabel(&buffer, 0));
    try std.testing.expectEqualStrings("100", decadeLabel(&buffer, 2));
    try std.testing.expectEqualStrings("10k", decadeLabel(&buffer, 4));
    try std.testing.expectEqualStrings("1M", decadeLabel(&buffer, 6));
}

/// The SVG element with the styles every chart shares, its background and its title.
fn begin(writer: *std.Io.Writer, height: usize, title: []const u8) !void {
    try writer.print(
        \\<svg xmlns="http://www.w3.org/2000/svg" width="{d}" height="{d}" viewBox="0 0 {d} {d}">
        \\<style>
        \\.bg{{fill:#ffffff}} .grid{{stroke:#d1d9e0}} .axis{{stroke:#818b98}} .t1{{fill:#1f2328}} .t2{{fill:#59636e}} .ring{{stroke:#ffffff}} .limit{{stroke:#cf222e}} .limit-text{{fill:#cf222e;font-size:11px}}
        \\@media (prefers-color-scheme: dark){{.bg{{fill:#0d1117}} .grid{{stroke:#2f353d}} .axis{{stroke:#656c76}} .t1{{fill:#f0f6fc}} .t2{{fill:#9198a1}} .ring{{stroke:#0d1117}} .limit{{stroke:#f85149}} .limit-text{{fill:#f85149}}}}
        \\text{{font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,"Liberation Mono",monospace;font-size:12px}}
        \\.title{{font-size:16px;font-weight:600}} .panel{{font-size:13px;font-weight:600}}
        \\</style>
        \\<rect class="bg" width="100%" height="100%"/>
        \\<text class="t1 title" x="{d}" y="24">{s}</text>
        \\
    , .{ width, height, width, height, margin, title });
}

/// One server's value on each terrain, null where it has none.
pub const Row = struct {
    server: Server,
    values: [terrains.len]?f64,
};

pub const DotPanel = struct {
    title: []const u8,
    unit: []const u8,
    rows: []const Row,
};

/// The terrains a dot chart sets side by side, each its own color and shape so neither is told
/// by color alone: flat as a circle, real as a square.
pub const terrains = [_][]const u8{ "flat", "real" };
const terrain_colors = [_][]const u8{ "#3987e5", "#d95926" };

/// Each server's row, with a lane for each terrain so a mark never hides the other.
const row_height = 28;
const lane_offset = 5;
const name_width = 136;

/// A row per server and a dot per terrain on a log scale, for a measure of the server itself
/// rather than of how it grows, like how long it takes to start. Panels sit side by side.
pub fn dots(allocator: std.mem.Allocator, title: []const u8, panels: []const DotPanel) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    const writer = &output.writer;
    var rows: usize = 0;
    for (panels) |panel| rows = @max(rows, panel.rows.len);
    const panel_rows = (panels.len + 1) / 2;
    const block = plot_top + rows * row_height + plot_bottom;
    try begin(writer, header + panel_rows * (block + gap), title);
    var x: f64 = margin;
    for (terrains, terrain_colors, 0..) |name, color, index| {
        try marker(writer, index, x + 6, 42, color);
        try writer.print("<text class=\"t1\" x=\"{d:.1}\" y=\"46\">{s} terrain</text>\n", .{ x + 16, name });
        x += 16 + 7.2 * @as(f64, @floatFromInt(name.len + 8)) + 18;
    }
    for (panels, 0..) |panel, index| {
        const left: f64 = @floatFromInt(margin + (index % 2) * (panel_width + gap));
        const top: f64 = @floatFromInt(header + (index / 2) * (block + gap));
        try dotPanel(writer, left, top, panel);
    }
    try writer.writeAll("</svg>\n");
    return output.toOwnedSlice();
}

fn dotPanel(writer: *std.Io.Writer, x: f64, y: f64, panel: DotPanel) !void {
    try writer.print("<text class=\"t1 panel\" x=\"{d:.1}\" y=\"{d:.1}\">{s} ({s}, log scale)</text>\n", .{ x, y + 16, panel.title, panel.unit });
    const left = x + name_width;
    const right = x + panel_width - 24;
    const top = y + plot_top;
    const bottom = top + @as(f64, @floatFromInt(panel.rows.len * row_height));
    var minimum = std.math.inf(f64);
    var maximum = -std.math.inf(f64);
    for (panel.rows) |row| for (row.values) |value| if (plotted(value)) |v| {
        minimum = @min(minimum, v);
        maximum = @max(maximum, v);
    };
    if (minimum > maximum) return;
    var high = @ceil(std.math.log10(maximum));
    // At most four decades, as a value near nothing, a player already holding its view on
    // arriving, would stretch the axis over many more and crowd its labels. Smaller values
    // sit at its start, their hover saying what they are.
    const low = @max(@floor(std.math.log10(minimum)), high - 4);
    if (high <= low) high = low + 1;
    const scale = struct {
        fn at(value: f64, l: f64, h: f64, a: f64, b: f64) f64 {
            return a + (std.math.log10(value) - l) / (h - l) * (b - a);
        }
    }.at;
    // A recessive line at every decade, labelled below.
    var decade = low;
    while (decade <= high) : (decade += 1) {
        const at = scale(std.math.pow(f64, 10, decade), low, high, left, right);
        var label: [16]u8 = undefined;
        try writer.print("<line class=\"grid\" x1=\"{d:.1}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\" stroke-width=\"1\"/><text class=\"t2\" x=\"{d:.1}\" y=\"{d:.1}\" text-anchor=\"middle\">{s}</text>\n", .{ at, top, at, bottom, at, bottom + 16, decadeLabel(&label, @intFromFloat(decade)) });
    }
    for (panel.rows, 0..) |row, index| {
        const middle = top + (@as(f64, @floatFromInt(index)) + 0.5) * row_height;
        try writer.print("<text class=\"t1\" x=\"{d:.1}\" y=\"{d:.1}\" text-anchor=\"end\">{s}</text>", .{ left - 10, middle + 4, @tagName(row.server) });
        try writer.print("<line class=\"grid\" x1=\"{d:.1}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\" stroke-width=\"1\" stroke-dasharray=\"2 3\"/>", .{ left, middle, right, middle });
        for (row.values, terrain_colors, 0..) |value, color, terrain| if (plotted(value)) |v| {
            try writer.print("<g><title>{s}, {s} terrain: {d:.2} {s}</title>", .{ @tagName(row.server), terrains[terrain], v, panel.unit });
            const lane = middle + (@as(f64, @floatFromInt(terrain)) - 0.5) * 2 * lane_offset;
            try marker(writer, terrain, scale(@max(v, std.math.pow(f64, 10, low)), low, high, left, right), lane, color);
            try writer.writeAll("</g>");
        };
        try writer.writeByte('\n');
    }
}

/// A circle for the first terrain and a square for the second, ringed in the background color.
fn marker(writer: *std.Io.Writer, shape: usize, x: f64, y: f64, color: []const u8) !void {
    if (shape == 0) {
        try writer.print("<circle class=\"ring\" cx=\"{d:.1}\" cy=\"{d:.1}\" r=\"5\" fill=\"{s}\" stroke-width=\"2\"/>", .{ x, y, color });
    } else {
        try writer.print("<rect class=\"ring\" x=\"{d:.1}\" y=\"{d:.1}\" width=\"10\" height=\"10\" fill=\"{s}\" stroke-width=\"2\"/>", .{ x - 5, y - 5, color });
    }
}

/// A value a log scale can show: positive and finite. Others are left out, as missing results
/// are, since a zero would put the bottom of the scale at minus infinity.
fn plotted(value: ?f64) ?f64 {
    const v = value orelse return null;
    return if (v > 0 and std.math.isFinite(v)) v else null;
}

test "values a log scale cannot show are left out" {
    try std.testing.expectEqual(@as(?f64, 2.5), plotted(2.5));
    try std.testing.expectEqual(@as(?f64, null), plotted(0));
    try std.testing.expectEqual(@as(?f64, null), plotted(-1));
    try std.testing.expectEqual(@as(?f64, null), plotted(std.math.inf(f64)));
    try std.testing.expectEqual(@as(?f64, null), plotted(null));
}
