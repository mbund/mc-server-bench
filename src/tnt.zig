//! The TNT scenarios' layouts, the same on every server: a box of obsidian beside the player that
//! holds every explosion, so none breaks the terrain, pushes the player or reaches it, and every
//! step explodes the same TNT in the same place however many steps came before.
//!
//! In `tnt-water` the box is full of water and TNT is summoned in it each second: an explosion in
//! water breaks nothing, as cannons fire, and pushes every TNT near it. In `tnt-chain` the box
//! holds a cube of TNT blocks, refilled and lit every ten seconds, each explosion breaking the
//! blocks around it and lighting those, as a player sets off a pile.
//!
//! TNT is summoned plainly, with the 80 ticks a summoned TNT waits: Pumpkin ignores a fuse given.

const std = @import("std");

pub const Load = enum { water, chain };

pub const Fill = @import("config.zig").Fill;

/// Blocks from the player to the box's near wall: further than the 8 blocks an explosion reaches
/// entities, though the walls already hide the player from every one.
const gap = 8;

/// The water box's inside, which every count fills alike.
const water_inside: [3]i32 = .{ 16, 4, 16 };

/// Air around the cube on every side, which TNT thrown by the blasts flies through.
const chain_margin = 2;

/// The longest side of a cube a box holds, its walls within /fill's 32768 blocks.
const chain_side_maximum = 26;

/// How often TNT comes: each second into the water, a lit cube every ten seconds.
pub fn periodNs(load: Load) u64 {
    return switch (load) {
        .water => std.time.ns_per_s,
        .chain => 10 * std.time.ns_per_s,
    };
}

/// The most TNT a step may count: summoned each second into the water, or in a cube.
pub fn room(load: Load) usize {
    return switch (load) {
        .water => 8192,
        .chain => chain_side_maximum * chain_side_maximum * chain_side_maximum,
    };
}

/// The most primed TNT there may be at once, which Lightning Rod sizes its entities for: four
/// seconds of TNT in the water, as each waits 80 ticks, with a second to spare, or one cube with
/// the last one's still flying.
pub fn mostPrimed(load: Load, count: usize) usize {
    return switch (load) {
        .water => count * 5,
        .chain => count * 2,
    };
}

/// The cube's side, and how many layers of it the count fills.
fn cube(count: usize) struct { side: i32, layers: i32 } {
    std.debug.assert(count > 0 and count <= room(.chain));
    var side: usize = 1;
    while (side * side * side < count) side += 1;
    return .{ .side = @intCast(side), .layers = @intCast(std.math.divCeil(usize, count, side * side) catch unreachable) };
}

fn inside(load: Load, count: usize) [3]i32 {
    return switch (load) {
        .water => water_inside,
        .chain => chain: {
            const shape = cube(count);
            break :chain .{ shape.side + 2 * chain_margin, shape.layers + 2 * chain_margin, shape.side + 2 * chain_margin };
        },
    };
}

/// The lowest corner of the box's inside: past the gap from the player along x, centred on them
/// along z, its floor where they stand.
fn origin(load: Load, count: usize, centre: [3]f64) [3]i32 {
    const x: i32 = @intFromFloat(@floor(centre[0]));
    const y: i32 = @intFromFloat(@floor(centre[1]));
    const z: i32 = @intFromFloat(@floor(centre[2]));
    return .{ x + gap + 1, y + 1, z - @divFloor(inside(load, count)[2], 2) };
}

/// The box: its walls, then its inside, water or air, as the fills place them. A box built again
/// for a later step clears whatever an earlier one left inside it.
/// How many fills the box is built from.
pub const box_fills = 2;

pub fn boxFills(load: Load, count: usize, centre: [3]f64) [box_fills]Fill {
    const low = origin(load, count, centre);
    const size = inside(load, count);
    const high: [3]i32 = .{ low[0] + size[0] - 1, low[1] + size[1] - 1, low[2] + size[2] - 1 };
    return .{
        .{ .from = .{ low[0] - 1, low[1] - 1, low[2] - 1 }, .to = .{ high[0] + 1, high[1] + 1, high[2] + 1 }, .block = "minecraft:obsidian" },
        .{ .from = low, .to = high, .block = switch (load) {
            .water => "minecraft:water",
            .chain => "minecraft:air",
        } },
    };
}

/// The cube of `count` TNT blocks: whole layers, then the rows and the blocks of the last.
pub fn cubeFills(count: usize, centre: [3]f64) [3]?Fill {
    const shape = cube(count);
    const area: usize = @intCast(shape.side * shape.side);
    const low = cubeLow(count, centre);
    const whole: i32 = @intCast(count / area);
    const rest = count % area;
    const rows: i32 = @intCast(rest / @as(usize, @intCast(shape.side)));
    const blocks: i32 = @intCast(rest % @as(usize, @intCast(shape.side)));
    var fills: [3]?Fill = @splat(null);
    if (whole > 0) fills[0] = .{ .from = low, .to = .{ low[0] + shape.side - 1, low[1] + whole - 1, low[2] + shape.side - 1 }, .block = "minecraft:tnt" };
    if (rows > 0) fills[1] = .{ .from = .{ low[0], low[1] + whole, low[2] }, .to = .{ low[0] + shape.side - 1, low[1] + whole, low[2] + rows - 1 }, .block = "minecraft:tnt" };
    if (blocks > 0) fills[2] = .{ .from = .{ low[0], low[1] + whole, low[2] + rows }, .to = .{ low[0] + blocks - 1, low[1] + whole, low[2] + rows }, .block = "minecraft:tnt" };
    return fills;
}

fn cubeLow(count: usize, centre: [3]f64) [3]i32 {
    const low = origin(.chain, count, centre);
    return .{ low[0] + chain_margin, low[1] + chain_margin, low[2] + chain_margin };
}

/// Where the TNT that lights the cube is summoned: in its middle, among its blocks.
pub fn lightPosition(count: usize, centre: [3]f64) [3]f64 {
    const shape = cube(count);
    const low = cubeLow(count, centre);
    const full = @divFloor(@as(i32, @intCast(count)), shape.side * shape.side);
    return .{
        @as(f64, @floatFromInt(low[0] + @divFloor(shape.side, 2))) + 0.5,
        @floatFromInt(low[1] + @divFloor(@max(full, 1) - 1, 2)),
        @as(f64, @floatFromInt(low[2] + @divFloor(shape.side, 2))) + 0.5,
    };
}

/// Where the second's TNT `index` is summoned in the water: in the middle of a cell of its floor,
/// the next 256 a block higher, and so on. Its box, 0.98 wide, lies inside its cell and so inside
/// the walls: a box already in a wall is not held back by it, and blasts would push it out.
pub fn waterPosition(index: usize, centre: [3]f64) [3]f64 {
    const low = origin(.water, 1, centre);
    const cells: usize = @intCast(water_inside[0] * water_inside[2]);
    const cell = index % cells;
    const layer = index / cells;
    return .{
        @as(f64, @floatFromInt(low[0] + @as(i32, @intCast(cell % 16)))) + 0.5,
        @as(f64, @floatFromInt(low[1])) + 1 + @as(f64, @floatFromInt(layer % 3)),
        @as(f64, @floatFromInt(low[2] + @as(i32, @intCast(cell / 16)))) + 0.5,
    };
}

pub fn summon(buffer: []u8, at: [3]f64) ![]const u8 {
    return std.fmt.bufPrint(buffer, "summon minecraft:tnt {d:.4} {d:.4} {d:.4}", .{ at[0], at[1], at[2] });
}

fn volume(each: Fill) usize {
    var blocks: usize = 1;
    for (each.from, each.to) |low, high| blocks *= @intCast(high - low + 1);
    return blocks;
}

test "every cube holds its count, inside its box, within /fill's limit" {
    const centre: [3]f64 = .{ 8.3, -60, -3.7 };
    for (1..room(.chain) + 1) |count| {
        var placed: usize = 0;
        for (cubeFills(count, centre)) |maybe| if (maybe) |each| {
            placed += volume(each);
        };
        try std.testing.expectEqual(count, placed);
        const box = boxFills(.chain, count, centre);
        try std.testing.expect(volume(box[0]) <= 32768);
        const light = lightPosition(count, centre);
        for (0..3) |axis| {
            try std.testing.expect(light[axis] >= @as(f64, @floatFromInt(box[1].from[axis])));
            try std.testing.expect(light[axis] < @as(f64, @floatFromInt(box[1].to[axis] + 1)));
        }
    }
    const water = boxFills(.water, 1, centre);
    for (0..room(.water)) |index| {
        const at = waterPosition(index, centre);
        for (0..3) |axis| {
            // A TNT's box reaches 0.49 either way across, 0.98 up.
            const below: f64 = if (axis == 1) 0 else 0.49;
            const above: f64 = if (axis == 1) 0.98 else 0.49;
            try std.testing.expect(at[axis] - below >= @as(f64, @floatFromInt(water[1].from[axis])));
            try std.testing.expect(at[axis] + above <= @as(f64, @floatFromInt(water[1].to[axis] + 1)));
        }
    }
}
