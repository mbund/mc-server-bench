//! Whether the land around players ticks, as the players themselves are shown it, the same way on
//! every server: sand set in the air falls two ticks later by the block's own scheduled tick, so
//! where a chunk ticks its players see the sand and then see it gone, and where it does not they
//! see it stay, or are shown nothing at all. A server that lets land far from its players stand
//! still, as Lightning Rod did once it held more chunks than it had room for, holds more of them
//! than one that ticks it all, so a step whose land does not tick is not one a server held.
//!
//! Checked once a step's window is measured, so it costs the window nothing: sand in the four
//! chunks a set distance north, south, east and west of each player checked, set through the
//! console every server is given its commands by, since no player reaches that far.

const std = @import("std");
const config = @import("config.zig");
const scenario = @import("scenario.zig");
const Version = @import("bot.zig").Version;

/// The most players a step checks, the first and the last to join among them.
pub const players_maximum = 16;
/// The chunks checked around each.
const directions = [_][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } };
pub const cells_maximum = players_maximum * directions.len;
/// How long the sand may take to be seen falling: a hundred ticks, for the two it takes.
pub const patience_s = 5;
/// High in the air over any terrain, each player's sand two blocks from the next's, as those who
/// explore pass through the same chunks, and sand on sand does not fall.
const height = 250;

pub const block = "minecraft:sand";
const sand = Version.Registry.block_state_to_block[@intCast(Version.Registry.blockStateId(block).?)];

/// How many chunks from its player the sand is set. A player standing still is checked a chunk
/// short of the simulation distance, the edge of what every server ticks. One flying is checked in
/// chunks that came into range three seconds before or earlier, whichever way it flies.
pub fn distance(kind: scenario.Kind) ?i32 {
    return switch (kind) {
        .spread => config.simulation_distance - 1,
        .explore => config.simulation_distance - 4,
        else => null,
    };
}

/// The players a step of `players` checks, `checked(players)` of them: spread evenly from the
/// first to join to the last.
pub fn checked(players: usize) usize {
    return @min(players, players_maximum);
}

pub fn player(index: usize, players: usize) usize {
    const count = checked(players);
    return if (count == 1) 0 else index * (players - 1) / (count - 1);
}

/// The cells of the `index`th player checked, standing at `at`.
pub fn cells(index: usize, at: [3]f64, chunks: i32) [directions.len][3]i32 {
    var result: [directions.len][3]i32 = undefined;
    const chunk_x = @divFloor(@as(i32, @intFromFloat(@floor(at[0]))), 16);
    const chunk_z = @divFloor(@as(i32, @intFromFloat(@floor(at[2]))), 16);
    for (&result, directions) |*cell, direction| cell.* = .{
        (chunk_x + direction[0] * chunks) * 16 + 8,
        height + 2 * @as(i32, @intCast(index)),
        (chunk_z + direction[1] * chunks) * 16 + 8,
    };
    return result;
}

/// The cells a check waits on, which the bots look at as they are told of block changes.
pub const Land = struct {
    const State = enum(u8) { set, seen, fell };
    const Cell = struct { at: [3]i32, state: std.atomic.Value(State) = .init(.set) };

    list: [cells_maximum]Cell = undefined,
    /// Cells the bots look at, published after each is written, none between checks.
    count: std.atomic.Value(usize) = .init(0),
    waiting: std.atomic.Value(usize) = .init(0),

    pub fn add(self: *Land, at: [3]i32) void {
        const index = self.count.load(.acquire);
        self.list[index] = .{ .at = at };
        _ = self.waiting.fetchAdd(1, .release);
        self.count.store(index + 1, .release);
    }

    pub fn done(self: *const Land) bool {
        return self.waiting.load(.acquire) == 0;
    }

    /// What a bot was told: the block at `at` is now `state`. Any bot in view may be told first.
    pub fn saw(self: *Land, at: [3]i32, state: u32) void {
        const blocks = Version.Registry.block_state_to_block;
        if (self.done() or state >= blocks.len) return;
        for (self.list[0..self.count.load(.acquire)]) |*cell| {
            if (!std.meta.eql(cell.at, at)) continue;
            if (blocks[state] == sand) {
                _ = cell.state.cmpxchgStrong(.set, .seen, .acq_rel, .acquire);
            } else if (cell.state.cmpxchgStrong(.seen, .fell, .acq_rel, .acquire) == null) {
                _ = self.waiting.fetchSub(1, .release);
            }
        }
    }

    pub const Result = struct {
        /// Players checked, and those all of whose sand fell.
        checked: usize = 0,
        ticking: usize = 0,
        /// Cells checked, those whose sand was shown, and those it fell from.
        cells: usize = 0,
        shown: usize = 0,
        fell: usize = 0,
    };

    /// Ends the check, which stops the bots looking.
    pub fn finish(self: *Land) Result {
        const count = self.count.load(.acquire);
        self.waiting.store(0, .release);
        self.count.store(0, .release);
        var result: Result = .{ .checked = count / directions.len, .cells = count };
        for (0..result.checked) |index| {
            var fell: usize = 0;
            for (self.list[index * directions.len ..][0..directions.len]) |*cell| {
                const state = cell.state.load(.acquire);
                result.shown += @intFromBool(state != .set);
                fell += @intFromBool(state == .fell);
            }
            result.fell += fell;
            result.ticking += @intFromBool(fell == directions.len);
        }
        return result;
    }
};

test "a step checks its first and last players, each once" {
    for ([_]usize{ 1, 2, 15, 16, 17, 64, 512 }) |players| {
        try std.testing.expectEqual(@as(usize, 0), player(0, players));
        try std.testing.expectEqual(players - 1, player(checked(players) - 1, players));
        for (1..checked(players)) |index| try std.testing.expect(player(index, players) > player(index - 1, players));
    }
}

test "land ticks for a player once all its sand was seen and seen gone" {
    var land: Land = .{};
    const set: u32 = @intCast(Version.Registry.blockStateId(block).?);
    for (0..2) |index| for (cells(index, .{ -0.5, 65, 20 }, 7)) |at| land.add(at);
    const first = cells(0, .{ -0.5, 65, 20 }, 7);
    const second = cells(1, .{ -0.5, 65, 20 }, 7);
    try std.testing.expectEqual([3]i32{ -16 + 7 * 16 + 8, 250, 24 }, first[0]);
    for (first) |at| land.saw(at, set);
    // Told again, as by another bot in view, it is still there, and gone it is gone once.
    for (first) |at| land.saw(at, set);
    for (first) |at| for (0..2) |_| land.saw(at, 0);
    // One shown and never falling, one never shown though told of air, and one that fell.
    land.saw(second[0], set);
    land.saw(second[1], 0);
    land.saw(second[2], set);
    land.saw(second[2], 0);
    try std.testing.expect(!land.done());
    try std.testing.expectEqual(Land.Result{ .checked = 2, .ticking = 1, .cells = 8, .shown = 6, .fell = 5 }, land.finish());
    try std.testing.expect(land.done());
}
