//! The item scenarios' layouts, the same on every server: items lying on the ground around a
//! player, and a loop of water over ice that carries items round and round beside one.

const std = @import("std");
const config = @import("config.zig");

/// What lies on the ground, in a pattern of three by three for each layer, so no item is within a
/// block of another of its kind: vanilla merges a lying item into one of its kind within half a
/// block of its own reach, and checks every item for one to merge into all the same.
pub const ground_kinds = [layers * 9][]const u8{
    "minecraft:cobblestone",       "minecraft:dirt",           "minecraft:oak_log",
    "minecraft:sand",              "minecraft:gravel",         "minecraft:stone",
    "minecraft:oak_planks",        "minecraft:wheat_seeds",    "minecraft:bone",
    "minecraft:cobbled_deepslate", "minecraft:andesite",       "minecraft:diorite",
    "minecraft:granite",           "minecraft:clay_ball",      "minecraft:stick",
    "minecraft:coal",              "minecraft:string",         "minecraft:feather",
    "minecraft:flint",             "minecraft:leather",        "minecraft:sugar",
    "minecraft:paper",             "minecraft:book",           "minecraft:brick",
    "minecraft:netherrack",        "minecraft:glowstone_dust", "minecraft:gunpowder",
    "minecraft:iron_ingot",        "minecraft:gold_ingot",     "minecraft:redstone",
    "minecraft:wheat",             "minecraft:bread",          "minecraft:apple",
    "minecraft:obsidian",          "minecraft:cactus",         "minecraft:pumpkin",
};

/// Items past the first layer lie between its, half a spacing over, in layers of kinds of their
/// own, as far apart from their own kind as the first's.
const layers = 4;
const layer_offsets = [layers][2]f64{ .{ 0, 0 }, .{ 0.5, 0.5 }, .{ 0.5, 0 }, .{ 0, 0.5 } };

/// Blocks between neighbouring items on the ground, three to a block each way.
const ground_spacing = 1.0 / 3.0;

/// The places of the spiral left free around the player: five rings, further than the block
/// a player reaches past itself to pick up an item.
const ground_first = 82;

/// Places a layer past the first leaves free: six rings, as its items lie half a spacing nearer.
const layer_first = 122;

/// The places of a layer: every one within 31 blocks of the player each way, and half a spacing
/// past it in the layers between, inside the 32 blocks Paper and Folia send items out to, short of
/// vanilla's 96.
const ground_places = 187 * 187;
const ground_layer = ground_places - (ground_first - 1);
const between_layer = ground_places - (layer_first - 1);

/// The most items the ground holds.
pub const ground_maximum = ground_layer + (layers - 1) * between_layer;

/// Which layer item `index` lies in, and its place on that layer's spiral.
fn groundPlace(index: usize) struct { layer: usize, place: i64 } {
    if (index < ground_layer) return .{ .layer = 0, .place = @as(i64, @intCast(index)) + ground_first };
    const past = index - ground_layer;
    return .{ .layer = 1 + past / between_layer, .place = @as(i64, @intCast(past % between_layer)) + layer_first };
}

/// Lying items live 32 minutes, longer than any run, rather than vanilla's 5: an age of -32768
/// would never despawn, but vanilla merges only items that would.
pub const ground_age = -32767;

/// Where item `index` on the ground lies: on a square spiral out from the player, a third of a
/// block apart, so every step of a ramp adds the next ones around the last, and once the first
/// layer is full between those.
pub fn groundPosition(index: usize, centre: [3]f64) [3]f64 {
    const at = groundPlace(index);
    const cell = config.spiral(at.place);
    const offset = layer_offsets[at.layer];
    return .{
        @floor(centre[0]) + 0.5 + (@as(f64, @floatFromInt(cell[0])) + offset[0]) * ground_spacing,
        centre[1],
        @floor(centre[2]) + 0.5 + (@as(f64, @floatFromInt(cell[1])) + offset[1]) * ground_spacing,
    };
}

pub fn groundKind(index: usize) []const u8 {
    const at = groundPlace(index);
    const cell = config.spiral(at.place);
    return ground_kinds[at.layer * 9 + @as(usize, @intCast(@mod(cell[0], 3) * 3 + @mod(cell[1], 3)))];
}

/// What flows round the loop. None is ever picked up, which also keeps the items apart however
/// close they crowd: vanilla merges no item that cannot be picked up. Only the tracers are.
pub const loop_kind = "minecraft:cobblestone";
pub const loop_age = -32767;
pub const loop_pickup_delay = 32767;

/// A box of blocks, from one corner to the other, relative to the loop's base.
pub const Fill = config.Fill;

/// The places of the loop's channel, a block wide round a square of 10 by 10, clockwise from
/// above: east along its north side, south, west and north again.
pub const loop_length = 36;

pub fn loopCell(index: usize) [2]i32 {
    const i: i32 = @intCast(index % loop_length);
    if (i < 10) return .{ i, 0 };
    if (i < 19) return .{ 9, i - 9 };
    if (i < 28) return .{ 27 - i, 9 };
    return .{ 0, 36 - i };
}

/// The loop: a channel all at one height over blue ice, in glass, in four stretches of water,
/// each a sign, then a source and the seven blocks it flows along, as far as water flows. The
/// sign, which items pass and water does not, keeps each source from flowing back, so all the
/// water flows one way round. Items the end of one stretch leaves slide over the ice through the
/// next sign into its source, which carries them on. The signs are halfway along the sides, so
/// the items turn every corner in the water.
pub const loop_fills = [_]Fill{
    .{ .from = .{ -1, -1, -1 }, .to = .{ 10, -1, 10 }, .block = "minecraft:glass" },
    .{ .from = .{ 0, -1, 0 }, .to = .{ 9, -1, 9 }, .block = "minecraft:blue_ice" },
    .{ .from = .{ -1, 0, -1 }, .to = .{ 10, 0, -1 }, .block = "minecraft:glass" },
    .{ .from = .{ -1, 0, 10 }, .to = .{ 10, 0, 10 }, .block = "minecraft:glass" },
    .{ .from = .{ -1, 0, 0 }, .to = .{ -1, 0, 9 }, .block = "minecraft:glass" },
    .{ .from = .{ 10, 0, 0 }, .to = .{ 10, 0, 9 }, .block = "minecraft:glass" },
    .{ .from = .{ 1, 0, 1 }, .to = .{ 8, 0, 8 }, .block = "minecraft:glass" },
    .{ .from = .{ -1, 1, -1 }, .to = .{ 10, 1, 10 }, .block = "minecraft:glass" },
} ++ stretch(4) ++ stretch(13) ++ stretch(22) ++ stretch(31) ++ [_]Fill{
    // The opening over the station, where the player stands in the channel.
    .{ .from = .{ loopCell(station)[0], 1, loopCell(station)[1] }, .to = .{ loopCell(station)[0], 1, loopCell(station)[1] }, .block = "minecraft:air" },
};

/// The place along the loop where the player stands in its channel, its head through an opening
/// in the glass above: halfway along the north side's stretch, where the water runs deep enough
/// to carry what falls in.
pub const station = 8;

/// Where the player stands at the station, on the ice under the water.
pub fn stationPosition(base: [3]i32) [3]f64 {
    const cell = loopCell(station);
    return .{ @as(f64, @floatFromInt(base[0] + cell[0])) + 0.5, @floatFromInt(base[1]), @as(f64, @floatFromInt(base[2] + cell[1])) + 0.5 };
}

/// How the flow is measured, alike on every server: by what the protocol must carry for the scene
/// to work at all, as no server need send items' moves while its clients step them themselves.
/// The player at the station drops tracers into the channel, one a tick while fewer than these
/// are in the loop, and picks each up as it comes round again, which the server tells it of as it
/// tells every player who picks up an item. A tracer it picks up it drops again as a new one.
pub const tracers = 8;

/// The tracers' kind: one that does not stack, so no two ever merge, and none merges with the
/// loop's items, which cannot be picked up.
pub const tracer_kind = "minecraft:saddle";

/// The game ticks a tracer must have been in the loop to count as having come round: a dropped
/// item waits 40 ticks before it can be picked up, so one that never left the station is picked
/// up again after 40, and the game time the server sends once a second is up to 20 ticks behind
/// at either end. A lap takes several times as long.
pub const lap_ticks_least = 80;

/// A stretch's sign at `index` along the loop, then its source.
fn stretch(index: usize) [2]Fill {
    const sign = loopCell(index);
    const source = loopCell(index + 1);
    return .{
        .{ .from = .{ sign[0], 0, sign[1] }, .to = .{ sign[0], 0, sign[1] }, .block = "minecraft:oak_sign" },
        .{ .from = .{ source[0], 0, source[1] }, .to = .{ source[0], 0, source[1] }, .block = "minecraft:water" },
    };
}

/// The loop's base, the north-west corner of its channel: a few blocks off the player, in the air,
/// so it stands the same on any ground.
pub fn loopBase(centre: [3]f64) [3]i32 {
    return .{ @as(i32, @intFromFloat(@floor(centre[0]))) + 4, @as(i32, @intFromFloat(@floor(centre[1]))) + 3, @as(i32, @intFromFloat(@floor(centre[2]))) + 4 };
}

/// Where item `index` of the loop starts: spread round its channel, which carries them on.
pub fn loopPosition(index: usize, base: [3]i32) [3]f64 {
    const cell = loopCell(index);
    // Places a quarter of a block apart along a side, so items in one place start together.
    const offset = @as(f64, @floatFromInt(index / loop_length % 4)) * 0.25 - 0.375;
    return .{
        @as(f64, @floatFromInt(base[0] + cell[0])) + 0.5 + offset,
        @as(f64, @floatFromInt(base[1])) + 0.1,
        @as(f64, @floatFromInt(base[2] + cell[1])) + 0.5 + offset,
    };
}

test "the loop is a closed channel round its square, each step to a neighbour" {
    for (0..loop_length) |index| {
        const here = loopCell(index);
        const next = loopCell(index + 1);
        try std.testing.expectEqual(@as(u32, 1), @abs(here[0] - next[0]) + @abs(here[1] - next[1]));
        try std.testing.expect(here[0] == 0 or here[0] == 9 or here[1] == 0 or here[1] == 9);
    }
    // Every stretch is a sign, a source and seven blocks of flow, up to the next sign.
    try std.testing.expectEqual(@as(usize, loop_length), 4 * 9);
}

/// The command that summons an item, whose NBT types every server reads, Pumpkin's strictly:
/// the count an int, the age and pickup delay shorts.
pub fn summon(buffer: []u8, at: [3]f64, kind: []const u8, age: i32, pickup_delay: i32) ![]const u8 {
    return std.fmt.bufPrint(buffer, "summon minecraft:item {d:.4} {d:.4} {d:.4} {{Item:{{id:\"{s}\",count:1}},Age:{d}s,PickupDelay:{d}s}}", .{ at[0], at[1], at[2], kind, age, pickup_delay });
}

test "items on the ground keep apart from their kind and within Paper's reach" {
    const centre: [3]f64 = .{ 8.3, 65, -3.7 };
    var seen: std.AutoHashMapUnmanaged([2]i64, []const u8) = .empty;
    defer seen.deinit(std.testing.allocator);
    for (0..ground_maximum) |index| {
        const at = groundPosition(index, centre);
        const dx = at[0] - (@floor(centre[0]) + 0.5);
        const dz = at[2] - (@floor(centre[2]) + 0.5);
        try std.testing.expect(@abs(dx) <= 31.18 and @abs(dz) <= 31.18);
        // Out of reach of the player's pickup.
        try std.testing.expect(@max(@abs(dx), @abs(dz)) > 1.6);
        const cell: [2]i64 = .{ @intFromFloat(@round(dx * 6)), @intFromFloat(@round(dz * 6)) };
        try std.testing.expect(!seen.contains(cell));
        try seen.put(std.testing.allocator, cell, groundKind(index));
    }
    // Every neighbour within a block of an item is of another kind.
    var iterator = seen.iterator();
    while (iterator.next()) |entry| {
        var x: i64 = -5;
        while (x <= 5) : (x += 1) {
            var z: i64 = -5;
            while (z <= 5) : (z += 1) {
                if (x == 0 and z == 0) continue;
                const other = seen.get(.{ entry.key_ptr[0] + x, entry.key_ptr[1] + z }) orelse continue;
                try std.testing.expect(!std.mem.eql(u8, other, entry.value_ptr.*));
            }
        }
    }
}

test "every kind of item on the ground is one of its own, and one the game has" {
    const Registry = @import("bot.zig").Version.Registry;
    for (ground_kinds, 0..) |kind, index| {
        try std.testing.expect(Registry.itemId(kind) != null);
        for (ground_kinds[0..index]) |other| try std.testing.expect(!std.mem.eql(u8, kind, other));
    }
    try std.testing.expect(Registry.itemId(tracer_kind) != null);
}

test "summon commands carry the item's NBT as every server reads it" {
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "summon minecraft:item 1.2500 66.1000 4.5000 {Item:{id:\"minecraft:cobblestone\",count:1},Age:-32767s,PickupDelay:32767s}",
        try summon(&buffer, .{ 1.25, 66.1, 4.5 }, loop_kind, loop_age, loop_pickup_delay),
    );
}
