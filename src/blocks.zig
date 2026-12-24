//! The blocks wandering bots walk among: the collision shape of every block in the chunks around
//! the origin, from the chunks the server sends and the block changes after, one copy for the
//! swarm. Bots move through them as a vanilla client moves, so no server that checks moves as
//! vanilla does puts them back: into no block, stepping up no more than a player's step, and
//! falling under gravity. Water and lava are stood on as if solid, as no server checks a move
//! against fluids and a bot in them would drown or burn.

const std = @import("std");
const Version = @import("bot.zig").Version;
const farm = @import("farm.zig");
const Ground = @import("bot.zig").Ground;

const Registry = Version.Registry;

/// Chunks from `-radius` to `radius - 1` each way: every spot of 1024 wandering bots is within 40
/// blocks of the origin, and they turn back past 24, and as many spots for bots standing still
/// as there is room for players are on firm ground on vanilla's terrain, a forest by water.
pub const radius = 5;
const side = 2 * radius;
const chunks = side * side;
/// The overworld, which every terrain is.
const bottom = -64;
const sections = 24;
const top = bottom + sections * 16;
const section_blocks = 4096;

/// A player's step, its half width and its height, standing.
pub const step_height = 0.6;
pub const half_width = 0.3;
pub const height = 1.8;

/// The gap vanilla's collisions leave and forgive.
const epsilon = 1.0e-7;

pub const Box = struct {
    min: [3]f64,
    max: [3]f64,

    /// A player's standing box with its feet at `at`.
    pub fn player(at: [3]f64) Box {
        return .{ .min = .{ at[0] - half_width, at[1], at[2] - half_width }, .max = .{ at[0] + half_width, at[1] + height, at[2] + half_width } };
    }

    pub fn moved(self: Box, by: [3]f64) Box {
        var box = self;
        for (&box.min, &box.max, by) |*low, *high, offset| {
            low.* += offset;
            high.* += offset;
        }
        return box;
    }

    /// The box grown along each axis by `by`, toward where it moves.
    fn swept(self: Box, by: [3]f64) Box {
        var box = self;
        for (&box.min, &box.max, by) |*low, *high, offset| {
            if (offset < 0) low.* += offset else high.* += offset;
        }
        return box;
    }
};

shapes: [chunks][sections * section_blocks]u16,
stored: [chunks]std.atomic.Value(bool),
lock: std.atomic.Mutex = .unlocked,
/// Where a player stands on each column as its chunk came, before any bot placed a block.
tops: [chunks][256]f64,
/// The highest block on each column a player does not pass through, as its chunk came.
top_states: [chunks][256]u32,
/// Where bots standing still near the origin stand, laid out as far as the chunks kept reach:
/// the first `spot_count`, of the spiral of spots to `spot_next`, on firm ground while
/// `spot_firm`, then over the rest.
spots: [spot_room]Spot,
spot_count: std.atomic.Value(usize) = .init(0),
spot_next: usize = 0,
spot_firm: bool = true,
/// Each block state's shape, fluids made solid.
state_shapes: []u16,
/// Whether a player stands still on each block state as on firm ground: a whole block, and no
/// fluid, which a player could drown or burn in, leaves, a tree's canopy, or magma.
firm_states: []bool,
empty: u16,
solid: u16,
/// The cells claimed for bots' blocks, which are walked into as if their blocks were there
/// already, as they will be before a bot hears of them.
ground: *const Ground,

const Blocks = @This();

pub fn create(allocator: std.mem.Allocator, ground: *const Ground) !*Blocks {
    const self = try allocator.create(Blocks);
    errdefer allocator.destroy(self);
    const state_shapes = try allocator.dupe(u16, Registry.block_state_collision_shape);
    const solid = Registry.block_state_collision_shape[Registry.block_stone_default_state];
    const fluid_blocks = [_][]const u8{ "water", "lava", "bubble_column", "kelp", "kelp_plant", "seagrass", "tall_seagrass" };
    var fluids: [fluid_blocks.len]u32 = undefined;
    inline for (&fluids, fluid_blocks) |*block, name| block.* = Registry.block_state_to_block[@field(Registry, "block_" ++ name ++ "_default_state")];
    // Leaves, a tree's canopy, and magma, which burns.
    const loose_blocks = [_][]const u8{ "oak_leaves", "spruce_leaves", "birch_leaves", "jungle_leaves", "acacia_leaves", "dark_oak_leaves", "mangrove_leaves", "cherry_leaves", "pale_oak_leaves", "azalea_leaves", "flowering_azalea_leaves", "magma_block" };
    var loose: [loose_blocks.len]u32 = undefined;
    inline for (&loose, loose_blocks) |*block, name| block.* = Registry.block_state_to_block[@field(Registry, "block_" ++ name ++ "_default_state")];
    const firm_states = try allocator.alloc(bool, state_shapes.len);
    errdefer allocator.free(firm_states);
    for (state_shapes, firm_states, 0..) |*shape, *firm, state| {
        const block = Registry.block_state_to_block[state];
        const fluid = std.mem.indexOfScalar(u32, &fluids, block) != null;
        firm.* = !fluid and std.mem.indexOfScalar(u32, &loose, block) == null and shape.* == solid;
        if (fluid) shape.* = solid;
    }
    self.* = .{
        .shapes = undefined,
        .stored = @splat(.init(false)),
        .tops = undefined,
        .top_states = undefined,
        .spots = undefined,
        .state_shapes = state_shapes,
        .firm_states = firm_states,
        .empty = Registry.block_state_collision_shape[Registry.block_air_default_state],
        .solid = solid,
        .ground = ground,
    };
    return self;
}

pub fn destroy(self: *Blocks, allocator: std.mem.Allocator) void {
    allocator.free(self.state_shapes);
    allocator.free(self.firm_states);
    allocator.destroy(self);
}

fn chunkIndex(chunk_x: i32, chunk_z: i32) ?usize {
    if (chunk_x < -radius or chunk_x >= radius or chunk_z < -radius or chunk_z >= radius) return null;
    return @intCast((chunk_z + radius) * side + (chunk_x + radius));
}

/// Whether the chunk is one kept here that no bot stored yet.
pub fn wants(self: *const Blocks, chunk_x: i32, chunk_z: i32) bool {
    const index = chunkIndex(chunk_x, chunk_z) orelse return false;
    return !self.stored[index].load(.acquire);
}

fn shapeOf(self: *const Blocks, state: u32) !u16 {
    if (state >= self.state_shapes.len) return error.InvalidBlockState;
    return self.state_shapes[state];
}

/// Keeps the chunk's blocks from its packet, the whole of it after its position, unless another
/// bot did. Out of line, as no other packet a bot reads needs the room a section takes on the
/// stack, which is probed on every call to whatever holds it.
pub noinline fn store(self: *Blocks, chunk_x: i32, chunk_z: i32, packet: []const u8) !void {
    const index = chunkIndex(chunk_x, chunk_z) orelse return;
    while (!self.lock.tryLock()) std.atomic.spinLoopHint();
    defer self.lock.unlock();
    if (self.stored[index].load(.acquire)) return;
    var body: farm.Bytes = .{ .bytes = packet };
    // Heightmaps: a type and its longs each.
    for (0..try body.varint()) |_| {
        _ = try body.varint();
        _ = try body.take(8 * try body.varint());
    }
    var reader: farm.Bytes = .{ .bytes = try body.take(try body.varint()) };
    var states: [section_blocks]u32 = undefined;
    @memset(&self.top_states[index], Registry.block_air_default_state);
    for (0..sections) |section| {
        // Blocks that are not air, then blocks holding fluid.
        _ = try reader.take(4);
        try farm.readContainer(&reader, &states, section_blocks);
        try farm.readContainer(&reader, null, 64);
        for (self.shapes[index][section * section_blocks ..][0..section_blocks], states, 0..) |*shape, state, at| {
            shape.* = try self.shapeOf(state);
            if (shape.* != self.empty) self.top_states[index][at % 256] = state;
        }
    }
    for (&self.tops[index], 0..) |*column_top, column| column_top.* = self.columnTop(index, column);
    self.stored[index].store(true, .release);
}

/// Where a player stands in the middle of the column: on the highest shape under its feet, or
/// one reaching up from the block below.
fn columnTop(self: *const Blocks, index: usize, column: usize) f64 {
    var y: usize = sections * 16;
    while (y > 0) {
        y -= 1;
        var highest: ?f64 = null;
        for ([_]usize{ y, y -| 1 }) |at| {
            const shape = Registry.collision_shapes[self.shapes[index][at * 256 + column]];
            for (Registry.collision_boxes[shape.offset..][0..shape.count]) |part| {
                // A player in the middle covers 0.2 to 0.8 across.
                if (part.min_x > 51 or part.max_x < 13 or part.min_z > 51 or part.max_z < 13) continue;
                const reach = @as(f64, @floatFromInt(at)) + @as(f64, @floatFromInt(part.max_y)) / 64;
                highest = @max(highest orelse reach, reach);
            }
        }
        if (highest) |height_above| return bottom + height_above;
    }
    return bottom;
}

/// Where a player stands in the middle of the column at x and z as its chunk came, or null where
/// the chunk is not kept.
pub fn spot(self: *const Blocks, x: f64, z: f64) ?f64 {
    const block_x: i32 = @intFromFloat(@floor(x));
    const block_z: i32 = @intFromFloat(@floor(z));
    const index = chunkIndex(block_x >> 4, block_z >> 4) orelse return null;
    if (!self.stored[index].load(.acquire)) return null;
    return self.tops[index][@intCast((block_z & 15) * 16 + (block_x & 15))];
}

/// Where a player stands in the middle of the column at x and z as its chunk came, and whether
/// it stands there still as on firm ground, or null where the chunk is not kept.
pub fn stand(self: *const Blocks, x: f64, z: f64) ?struct { y: f64, firm: bool } {
    const block_x: i32 = @intFromFloat(@floor(x));
    const block_z: i32 = @intFromFloat(@floor(z));
    const index = chunkIndex(block_x >> 4, block_z >> 4) orelse return null;
    if (!self.stored[index].load(.acquire)) return null;
    const column: usize = @intCast((block_z & 15) * 16 + (block_x & 15));
    return .{ .y = self.tops[index][column], .firm = self.firm_states[self.top_states[index][column]] };
}

pub const Spot = struct { at: [3]f64, firm: bool };
/// As many spots as there is room for players standing still.
pub const spot_room = 2048;

/// Where the bot of the index stands still near the origin, or null until the chunks it takes to
/// know are kept: a spot each `spacing` blocks from the next on a square spiral out from the
/// origin, those on firm ground in the order the spiral reaches them, then the rest, which bots
/// hover over. A spot is on the first column on firm ground of the square of `spacing` it
/// starts, so no two bots stand on one. The same on every server, as it is from the terrain as
/// it came, and laid out as far as asked once, as bots moved near the origin bring the chunks
/// further out.
pub fn standSpot(self: *Blocks, index: usize, spacing: comptime_int) ?Spot {
    std.debug.assert(index < spot_room);
    if (index < self.spot_count.load(.acquire)) return self.spots[index];
    while (!self.lock.tryLock()) std.atomic.spinLoopHint();
    defer self.lock.unlock();
    var count = self.spot_count.load(.monotonic);
    defer self.spot_count.store(count, .release);
    while (count <= index) : (self.spot_next +%= 1) {
        const at = @import("config.zig").spotPosition(self.spot_next, .{ 0.5, 0, 0.5 }, spacing);
        if (@max(@abs(at[0]), @abs(at[2])) + spacing > radius * 16) {
            // Past the last spot here, as many as there is room for, the spiral starts again for
            // the spots off firm ground.
            std.debug.assert(self.spot_firm);
            self.spot_firm = false;
            self.spot_next = std.math.maxInt(usize);
            continue;
        }
        const chunk = chunkIndex(@as(i32, @intFromFloat(@floor(at[0]))) >> 4, @as(i32, @intFromFloat(@floor(at[2]))) >> 4).?;
        if (!self.stored[chunk].load(.acquire)) return null;
        const found: ?Spot = square: for (0..spacing) |dz| {
            for (0..spacing) |dx| {
                const x = at[0] + @as(f64, @floatFromInt(dx));
                const z = at[2] + @as(f64, @floatFromInt(dz));
                const ground = self.stand(x, z).?;
                if (ground.firm) break :square .{ .at = .{ x, ground.y, z }, .firm = true };
            }
        } else null;
        if (self.spot_firm) {
            self.spots[count] = found orelse continue;
        } else {
            if (found != null) continue;
            self.spots[count] = .{ .at = .{ at[0], self.stand(at[0], at[2]).?.y, at[2] }, .firm = false };
        }
        count += 1;
    }
    return self.spots[index];
}

/// The block at the position is now `state`, if its chunk is kept.
pub fn set(self: *Blocks, position: [3]i32, state: u32) void {
    const index = chunkIndex(position[0] >> 4, position[2] >> 4) orelse return;
    if (position[1] < bottom or position[1] >= top or !self.stored[index].load(.acquire)) return;
    const shape = self.shapeOf(state) catch return;
    const y: usize = @intCast(position[1] - bottom);
    const at = y * 256 + @as(usize, @intCast(position[2] & 15)) * 16 + @as(usize, @intCast(position[0] & 15));
    // Every bot in sight of the block is told of it, and the first sets it: the others leave the
    // line they read shared, rather than take it from each other's cores.
    if (@atomicLoad(u16, &self.shapes[index][at], .monotonic) != shape) @atomicStore(u16, &self.shapes[index][at], shape, .monotonic);
}

/// The shape of the block, or null where its chunk is not kept: nothing above the world, and
/// solid below it.
fn shapeAt(self: *const Blocks, x: i32, y: i32, z: i32) ?u16 {
    const index = chunkIndex(x >> 4, z >> 4) orelse return null;
    if (!self.stored[index].load(.acquire)) return null;
    if (y >= top) return self.empty;
    const at = @as(usize, @intCast(@max(y, bottom) - bottom)) * 256 + @as(usize, @intCast(z & 15)) * 16 + @as(usize, @intCast(x & 15));
    const shape = @atomicLoad(u16, &self.shapes[index][at], .monotonic);
    // A bot's block goes in the cell it claimed, or in the one over it where that was taken.
    if (shape == self.empty and (self.ground.claimed(.{ x, y, z }) or self.ground.claimed(.{ x, y - 1, z }))) return self.solid;
    return shape;
}

fn blockRange(low: f64, high: f64) [2]i32 {
    return .{ @intFromFloat(@floor(low - epsilon)), @intFromFloat(@floor(high + epsilon)) };
}

/// How far the box moves along `axis`, of `distance`, before it meets a block, as vanilla's
/// Shapes.collide has it, or null where a block it may meet is not known.
fn clip(self: *const Blocks, box: Box, axis: usize, distance: f64) ?f64 {
    if (@abs(distance) < epsilon) return 0;
    var by: [3]f64 = @splat(0);
    by[axis] = distance;
    const region = box.swept(by);
    const xs = blockRange(region.min[0], region.max[0]);
    // A shape reaches up to half a block over its own, as a fence's does.
    const ys = blockRange(region.min[1] - 1, region.max[1]);
    const zs = blockRange(region.min[2], region.max[2]);
    var allowed = distance;
    var y = ys[0];
    while (y <= ys[1]) : (y += 1) {
        var z = zs[0];
        while (z <= zs[1]) : (z += 1) {
            var x = xs[0];
            while (x <= xs[1]) : (x += 1) {
                const shape = Registry.collision_shapes[self.shapeAt(x, y, z) orelse return null];
                for (Registry.collision_boxes[shape.offset..][0..shape.count]) |part| {
                    const corner: [3]f64 = .{ @floatFromInt(x), @floatFromInt(y), @floatFromInt(z) };
                    const low: [3]f64 = .{ corner[0] + @as(f64, @floatFromInt(part.min_x)) / 64, corner[1] + @as(f64, @floatFromInt(part.min_y)) / 64, corner[2] + @as(f64, @floatFromInt(part.min_z)) / 64 };
                    const high: [3]f64 = .{ corner[0] + @as(f64, @floatFromInt(part.max_x)) / 64, corner[1] + @as(f64, @floatFromInt(part.max_y)) / 64, corner[2] + @as(f64, @floatFromInt(part.max_z)) / 64 };
                    var beside = true;
                    for (0..3) |other| {
                        if (other == axis) continue;
                        if (low[other] >= box.max[other] - epsilon or high[other] <= box.min[other] + epsilon) beside = false;
                    }
                    if (!beside) continue;
                    if (distance > 0 and low[axis] >= box.max[axis] - epsilon) {
                        allowed = @min(allowed, @max(0, low[axis] - box.max[axis]));
                    } else if (distance < 0 and high[axis] <= box.min[axis] + epsilon) {
                        allowed = @max(allowed, @min(0, high[axis] - box.min[axis]));
                    }
                }
            }
        }
    }
    return allowed;
}

/// The movement through the blocks, one axis at a time as vanilla's collideWithShapes does:
/// up or down first, then the longer way across, then the shorter.
fn collideAxes(self: *const Blocks, start: Box, movement: [3]f64) ?[3]f64 {
    var box = start;
    var moved: [3]f64 = @splat(0);
    const order: [3]usize = if (@abs(movement[0]) < @abs(movement[2])) .{ 1, 2, 0 } else .{ 1, 0, 2 };
    for (order) |axis| {
        moved[axis] = self.clip(box, axis, movement[axis]) orelse return null;
        var by: [3]f64 = @splat(0);
        by[axis] = moved[axis];
        box = box.moved(by);
    }
    return moved;
}

fn horizontalSquared(movement: [3]f64) f64 {
    return movement[0] * movement[0] + movement[2] * movement[2];
}

/// How far a player's box moves of `movement`, as vanilla's Entity.collide moves it: through no
/// block, stepping up onto what is no higher than a step where it walks into it on the ground or
/// lands against it. Null where a block it may meet is not known.
pub fn collide(self: *const Blocks, box: Box, movement: [3]f64, on_ground: bool) ?[3]f64 {
    const moved = self.collideAxes(box, movement) orelse return null;
    const across = moved[0] != movement[0] or moved[2] != movement[2];
    const landed = moved[1] != movement[1] and movement[1] < 0;
    if (!across or !(on_ground or landed)) return moved;
    const base = if (landed) box.moved(.{ 0, moved[1], 0 }) else box;
    // Every height a step could take it to, the tops of the shapes it would step onto, lowest
    // first, as collectCandidateStepUpHeights finds them.
    var candidates: [16]f64 = undefined;
    var count: usize = 0;
    const reach = base.swept(.{ movement[0], step_height, movement[2] });
    const xs = blockRange(reach.min[0], reach.max[0]);
    const ys = blockRange(reach.min[1] - 1, reach.max[1]);
    const zs = blockRange(reach.min[2], reach.max[2]);
    var y = ys[0];
    while (y <= ys[1]) : (y += 1) {
        var z = zs[0];
        while (z <= zs[1]) : (z += 1) {
            var x = xs[0];
            while (x <= xs[1]) : (x += 1) {
                const shape = Registry.collision_shapes[self.shapeAt(x, y, z) orelse return null];
                for (Registry.collision_boxes[shape.offset..][0..shape.count]) |part| {
                    const rise = @as(f64, @floatFromInt(y)) + @as(f64, @floatFromInt(part.max_y)) / 64 - base.min[1];
                    if (rise <= epsilon or rise > step_height + epsilon) continue;
                    if (std.mem.indexOfScalar(f64, candidates[0..count], rise) != null or count == candidates.len) continue;
                    candidates[count] = rise;
                    count += 1;
                }
            }
        }
    }
    std.mem.sort(f64, candidates[0..count], {}, std.sort.asc(f64));
    for (candidates[0..count]) |rise| {
        const stepped = self.collideAxes(base, .{ movement[0], rise, movement[2] }) orelse return null;
        if (horizontalSquared(stepped) > horizontalSquared(moved)) return .{ stepped[0], stepped[1] + (base.min[1] - box.min[1]), stepped[2] };
    }
    return moved;
}

/// How far the box falls before it lands, at most `limit`, or null where a block below it is
/// not known.
pub fn drop(self: *const Blocks, box: Box, limit: f64) ?f64 {
    return -(self.clip(box, 1, -limit) orelse return null);
}

test "a player stands still on whole blocks, not on fluids, leaves or part of a block" {
    const ground = try std.testing.allocator.create(Ground);
    defer std.testing.allocator.destroy(ground);
    ground.* = .{};
    const blocks = try create(std.testing.allocator, ground);
    defer blocks.destroy(std.testing.allocator);
    for ([_]u32{ Registry.block_stone_default_state, Registry.block_grass_block_default_state, Registry.block_sand_default_state }) |state| {
        try std.testing.expect(blocks.firm_states[state]);
    }
    for ([_]u32{ Registry.block_water_default_state, Registry.block_lava_default_state, Registry.block_oak_leaves_default_state, Registry.block_oak_slab_default_state, Registry.block_kelp_default_state }) |state| {
        try std.testing.expect(!blocks.firm_states[state]);
    }
    const index = chunkIndex(0, 0).?;
    @memset(&blocks.tops[index], 64);
    @memset(&blocks.top_states[index], Registry.block_grass_block_default_state);
    blocks.top_states[index][3 * 16 + 5] = Registry.block_water_default_state;
    blocks.stored[index].store(true, .release);
    try std.testing.expect(blocks.stand(0.5, 0.5).?.firm);
    try std.testing.expect(!blocks.stand(5.5, 3.5).?.firm);
    try std.testing.expectEqual(@as(f64, 64), blocks.stand(5.5, 3.5).?.y);
    try std.testing.expectEqual(null, blocks.stand(90.5, 0.5));
    try std.testing.expect(blocks.standSpot(0, 2).?.firm);
    try std.testing.expectEqual(null, blocks.standSpot(100, 2));
}

test "bots standing still take the spots on firm ground first, then hover over the rest" {
    const ground = try std.testing.allocator.create(Ground);
    defer std.testing.allocator.destroy(ground);
    ground.* = .{};
    const blocks = try create(std.testing.allocator, ground);
    defer blocks.destroy(std.testing.allocator);
    for (0..chunks) |index| {
        @memset(&blocks.tops[index], 64);
        @memset(&blocks.top_states[index], Registry.block_grass_block_default_state);
        blocks.stored[index].store(true, .release);
    }
    // Water over the first spot's square, and leaves over all but its last column of the second.
    const origin = chunkIndex(0, 0).?;
    for ([_]usize{ 0, 1, 16, 17 }) |column| blocks.top_states[origin][column] = Registry.block_water_default_state;
    const second = @import("config.zig").spotPosition(1, .{ 0.5, 0, 0.5 }, 2);
    try std.testing.expectEqual(@as(f64, 2.5), second[0]);
    try std.testing.expectEqual(@as(f64, 0.5), second[2]);
    for ([_]usize{ 2, 3, 18 }) |column| blocks.top_states[origin][column] = Registry.block_oak_leaves_default_state;
    blocks.tops[origin][19] = 65;
    try std.testing.expectEqual(Spot{ .at = .{ 3.5, 65, 1.5 }, .firm = true }, blocks.standSpot(0, 2).?);
    const third = @import("config.zig").spotPosition(2, .{ 0.5, 0, 0.5 }, 2);
    try std.testing.expectEqual(Spot{ .at = .{ third[0], 64, third[2] }, .firm = true }, blocks.standSpot(1, 2).?);
    for (0..spot_room) |index| {
        const stand_spot = blocks.standSpot(index, 2).?;
        try std.testing.expect(stand_spot.firm and !(stand_spot.at[0] == 0.5 and stand_spot.at[2] == 0.5));
    }
    // With water everywhere, every bot hovers, at its spot on the spiral.
    blocks.spot_count.store(0, .release);
    blocks.spot_next = 0;
    blocks.spot_firm = true;
    for (0..chunks) |index| @memset(&blocks.top_states[index], Registry.block_water_default_state);
    try std.testing.expectEqual(Spot{ .at = .{ 0.5, 64, 0.5 }, .firm = false }, blocks.standSpot(0, 2).?);
    try std.testing.expectEqual(Spot{ .at = .{ third[0], 64, third[2] }, .firm = false }, blocks.standSpot(2, 2).?);
}

test "a player walks into no block, steps up a slab but onto no block or fence, and lands" {
    const ground = try std.testing.allocator.create(Ground);
    defer std.testing.allocator.destroy(ground);
    ground.* = .{};
    const blocks = try create(std.testing.allocator, ground);
    defer blocks.destroy(std.testing.allocator);
    // A chunk of stone up to 64 and air above.
    const index = chunkIndex(0, 0).?;
    for (&blocks.shapes[index], 0..) |*shape, at| shape.* = if (@as(i32, @intCast(at / 256)) + bottom < 64) blocks.solid else blocks.empty;
    blocks.stored[index].store(true, .release);
    blocks.set(.{ 4, 64, 2 }, Registry.block_stone_default_state);
    blocks.set(.{ 2, 64, 4 }, Registry.block_oak_slab_default_state);
    blocks.set(.{ 6, 64, 6 }, Registry.block_oak_fence_default_state);
    blocks.set(.{ 8, 64, 8 }, Registry.block_water_default_state);
    for (&blocks.tops[index], 0..) |*column_top, column| column_top.* = blocks.columnTop(index, column);

    try std.testing.expectEqual(@as(?f64, 64), blocks.spot(2.5, 2.5));
    try std.testing.expectEqual(@as(?f64, 65), blocks.spot(8.5, 8.5));
    try std.testing.expectEqual(@as(?f64, 65.5), blocks.spot(6.5, 6.5));
    // A cell claimed for a bot's block is walked into as if the block were there.
    try std.testing.expect(ground.claim(.{ 3, 64, 6 }));
    const claimed = blocks.collide(.player(.{ 2.5, 64, 6.5 }), .{ 0.3, -0.0784, 0 }, true).?;
    try std.testing.expectApproxEqAbs(0.2, claimed[0], 1e-9);
    // Into a block on the ground: stopped at its face, not stepped onto.
    const walked = blocks.collide(.player(.{ 3.5, 64, 2.5 }), .{ 0.3, -0.0784, 0 }, true).?;
    try std.testing.expectApproxEqAbs(0.2, walked[0], 1e-9);
    try std.testing.expectEqual(0, walked[1]);
    // Onto a slab on the ground: stepped up.
    const stepped = blocks.collide(.player(.{ 2.5, 64, 3.6 }), .{ 0, -0.0784, 0.2 }, true).?;
    try std.testing.expectEqual([3]f64{ 0, 0.5, 0.2 }, stepped);
    // Rising in the air: no step, stopped at the slab's side until above it.
    const rising = blocks.collide(.player(.{ 2.5, 64.2, 3.6 }), .{ 0, 0.1, 0.2 }, false).?;
    try std.testing.expectApproxEqAbs(0.1, rising[2], 1e-9);
    // A fence post stands half a block over its own, above the top of a jump from the ground.
    const jumped = blocks.collide(.player(.{ 5.9, 65.25, 6.5 }), .{ 0.3, 0, 0 }, false).?;
    try std.testing.expectApproxEqAbs(0.175, jumped[0], 1e-9);
    // Falling lands on the ground.
    const fell = blocks.collide(.player(.{ 2.5, 66, 2.5 }), .{ 0, -3, 0 }, false).?;
    try std.testing.expectEqual([3]f64{ 0, -2, 0 }, fell);
    try std.testing.expectEqual(@as(?f64, 2), blocks.drop(.player(.{ 2.5, 66, 2.5 }), 3));
    // Blocks not sent hold it.
    try std.testing.expectEqual(null, blocks.collide(.player(.{ 100, 64, 100 }), .{ 0.1, 0, 0 }, true));
}
