//! Protocol bots: each logs in, answers what the server asks of a client, and moves as its
//! scenario says. A bot decodes only the packets it checks, so the load it adds stays small next
//! to the server it measures. Bots are split across worker threads, each polling its own sockets.

const std = @import("std");
const linux = std.os.linux;
const protocols = @import("protocols");
const java = @import("minecraft_java");
const scenario = @import("scenario.zig");
const farm = @import("farm.zig");
const items = @import("items.zig");
const tnt = @import("tnt.zig");
const cfb8 = @import("cfb8.zig");
const inflate = @import("inflate.zig");
const Blocks = @import("blocks.zig");
const Land = @import("land.zig").Land;

pub const Version = protocols.version(@import("config.zig").minecraft);
const Protocol = Version.Protocol;
pub const protocol_number = Version.protocol_number;

const assert = std.debug.assert;

/// Largest frame and decoded packet a bot accepts, as the vanilla client does.
const frame_maximum = (1 << 21) + 3;
const decoded_maximum = 8 * 1024 * 1024;
/// What each bot holds of its input: whole frames of every packet servers send it in play, chunks
/// included. A larger frame goes into its worker's `overflow`, one bot's at a time.
const input_capacity = 64 * 1024;
/// Room for the largest frame, its length before it.
const overflow_capacity = cfb8.lead + 5 + frame_maximum + cfb8.slack;
/// What a bot queues to send in a pass, a few small packets.
const output_capacity = 8 * 1024;
const tick_ns = 50 * std.time.ns_per_ms;
/// How often a worker reads every one of its sockets, taking whatever piled up in each since: one
/// submission for all of them, rather than waking for every segment that arrives, most of what the
/// bots spent once their decoding was cut. It delays what the bots read by up to this, the same
/// for every server, adding half of it on average to the round trips they time.
pub const read_interval_ns = 5 * std.time.ns_per_ms;
/// The chunks per tick a bot asks for after each batch: far more than any server accepts, so each
/// streams chunks as fast as it allows, which is what the bench measures, rather than as fast as
/// the bots ask. Vanilla clamps the rate to 64, Pumpkin and SteelMC to 500, and Lightning Rod
/// does not pace by it.
pub const chunks_per_tick: f32 = 1_000_000;
pub const entity_player = Version.Registry.entityId("minecraft:player").?;
pub const entity_cow = Version.Registry.entityId("minecraft:cow").?;
pub const entity_item = Version.Registry.entityId("minecraft:item").?;

/// The chunks a bot holds loaded, by position, in a fixed table no larger than a view and the
/// ring around it ever needs: open addressing, probed linearly, deleted by shifting back.
pub const ChunkSet = struct {
    const capacity = 1024;
    keys: [capacity]u64 = undefined,
    occupied: std.StaticBitSet(capacity) = .empty,
    count: usize = 0,

    fn key(x: i32, z: i32) u64 {
        return @as(u64, @as(u32, @bitCast(x))) << 32 | @as(u32, @bitCast(z));
    }

    fn home(value: u64) usize {
        return @intCast(std.hash.int(value) & (capacity - 1));
    }

    pub fn contains(self: *const ChunkSet, x: i32, z: i32) bool {
        const value = key(x, z);
        var at = home(value);
        while (self.occupied.isSet(at)) : (at = (at + 1) & (capacity - 1)) {
            if (self.keys[at] == value) return true;
        }
        return false;
    }

    /// Adds a chunk, unless the table is full, which a server keeping more than a view and its
    /// ring loaded for one player would be.
    pub fn insert(self: *ChunkSet, x: i32, z: i32) void {
        const value = key(x, z);
        var at = home(value);
        while (self.occupied.isSet(at)) : (at = (at + 1) & (capacity - 1)) {
            if (self.keys[at] == value) return;
        }
        if (self.count == capacity * 3 / 4) return;
        self.keys[at] = value;
        self.occupied.set(at);
        self.count += 1;
    }

    pub fn remove(self: *ChunkSet, x: i32, z: i32) void {
        const value = key(x, z);
        var at = home(value);
        while (self.occupied.isSet(at)) : (at = (at + 1) & (capacity - 1)) {
            if (self.keys[at] != value) continue;
            // Each entry after it that would be found earlier moves into the gap.
            var gap = at;
            var next = (gap + 1) & (capacity - 1);
            while (self.occupied.isSet(next)) : (next = (next + 1) & (capacity - 1)) {
                const wanted = home(self.keys[next]);
                const distance_next = (next -% wanted) & (capacity - 1);
                const distance_gap = (gap -% wanted) & (capacity - 1);
                if (distance_gap < distance_next) {
                    self.keys[gap] = self.keys[next];
                    gap = next;
                }
            }
            self.occupied.unset(gap);
            self.count -= 1;
            return;
        }
    }
};

test "a chunk set holds what was added and not what was removed" {
    var set: ChunkSet = .{};
    var x: i32 = -12;
    while (x <= 12) : (x += 1) {
        var z: i32 = -12;
        while (z <= 12) : (z += 1) set.insert(x, z);
    }
    try std.testing.expectEqual(@as(usize, 625), set.count);
    x = -12;
    while (x <= 12) : (x += 1) {
        var z: i32 = -12;
        while (z <= 12) : (z += 1) if (@mod(x + z, 3) == 0) set.remove(x, z);
    }
    x = -12;
    while (x <= 12) : (x += 1) {
        var z: i32 = -12;
        while (z <= 12) : (z += 1) try std.testing.expectEqual(@mod(x + z, 3) != 0, set.contains(x, z));
    }
}

/// The ground bots walk on in `wander` and place their blocks above, one for the swarm, as every
/// bot is in the same world: for each chunk any of them was sent, the height a player stands at
/// on top of each column, from the heightmaps leading the chunk's packet. Servers send chunks
/// before or after the spawn and the player's position, so the chunks are kept by where they
/// are, whichever comes first. A chunk is added under a lock and never changes after, its key
/// published once its heights are, so bots read without the lock. It also holds the cells bots
/// place their blocks in, each claimed for one bot while it waits to see its block.
pub const Ground = struct {
    /// More chunks than the views of bots around spawn hold together, and as many again as
    /// explorers cross. Past it a chunk's ground is not known, and no block is placed over it.
    const capacity = 16384;
    /// The bottom of the overworld, which every terrain is, that heights count up from.
    const bottom = -64;
    /// No chunk's key, as no chunk is that far out.
    const empty = key(std.math.minInt(i32), std.math.minInt(i32));
    const mark_slots = 1 << 16;
    /// No cell's key, as no cell is that high.
    const no_mark: u64 = @bitCast(blockPosition(.{ 0, 2047, 0 }));
    keys: [capacity]std.atomic.Value(u64) = @splat(.init(empty)),
    heights: [capacity][256]i16 = undefined,
    count: usize = 0,
    lock: std.atomic.Mutex = .unlocked,
    /// The cells claimed for bots' blocks, each in its slot, as many slots again as bots and more.
    marks: [mark_slots]std.atomic.Value(u64) = @splat(.init(no_mark)),
    /// The blocks around the origin, which bots standing still stand on and wandering bots
    /// collide with.
    blocks: ?*Blocks = null,
    /// Whether bots collide with the blocks, which then follow every block change.
    collide: bool = false,

    fn key(x: i32, z: i32) u64 {
        return @as(u64, @as(u32, @bitCast(x))) << 32 | @as(u32, @bitCast(z));
    }

    /// The chunk's slot, or the empty one it would take.
    fn slot(self: *const Ground, value: u64) struct { usize, bool } {
        var index: usize = @intCast(std.hash.int(value) & (capacity - 1));
        while (true) : (index = (index + 1) & (capacity - 1)) {
            const held = self.keys[index].load(.acquire);
            if (held == value) return .{ index, true };
            if (held == empty) return .{ index, false };
        }
    }

    pub fn contains(self: *const Ground, chunk_x: i32, chunk_z: i32) bool {
        return self.slot(key(chunk_x, chunk_z))[1];
    }

    /// The height a player stands at on the column, or null where no bot was sent its chunk.
    pub fn at(self: *const Ground, x: i32, z: i32) ?f64 {
        const index, const found = self.slot(key(x >> 4, z >> 4));
        if (!found) return null;
        return @floatFromInt(self.heights[index][@intCast((z & 15) * 16 + (x & 15))]);
    }

    /// Keeps the chunk's ground from its heightmaps, as a chunk packet has them after its
    /// position, unless another bot did: the one of blocks that stop movement, or, for a server
    /// leaving it out, the highest block of any kind. Each is a height for each column, z then
    /// x, above the bottom of the world, packed into longs as many as fit whole.
    pub fn read(self: *Ground, chunk_x: i32, chunk_z: i32, reader: *Reader) !void {
        if (self.contains(chunk_x, chunk_z)) return;
        var chosen: ?[]const u8 = null;
        var chosen_kind: i32 = 0;
        const count = try reader.varint();
        for (0..@intCast(@max(0, count))) |_| {
            const kind = try reader.varint();
            const longs: usize = @intCast(@max(0, try reader.varint()));
            const data = try reader.take(longs * 8);
            // 4 is motion_blocking, 1 world_surface.
            if (longs != 0 and (kind == 4 or (kind == 1 and chosen_kind != 4))) {
                chosen = data;
                chosen_kind = kind;
            }
        }
        const data = chosen orelse return;
        const longs = data.len / 8;
        // Heights wider than 32 bits are no world.
        if (longs > 128) return error.InvalidHeightmap;
        const per_long = (256 + longs - 1) / longs;
        const bits: u6 = @intCast(64 / per_long);
        const mask = (@as(u64, 1) << bits) - 1;
        var heights: [256]i16 = undefined;
        for (&heights, 0..) |*height, column| {
            const long = std.mem.readInt(u64, data[column / per_long * 8 ..][0..8], .big);
            height.* = @intCast(bottom + @as(i32, @intCast(long >> @intCast(column % per_long * bits) & mask)));
        }
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
        defer self.lock.unlock();
        const value = key(chunk_x, chunk_z);
        const index, const found = self.slot(value);
        // Full, which leaves a slot empty to end every search.
        if (found or self.count + 1 == capacity) return;
        self.heights[index] = heights;
        self.keys[index].store(value, .release);
        self.count += 1;
    }

    /// Claims the cell for a bot's block unless another bot's block is in it, over it or under
    /// it: a bot takes a block one over its cell for its own, as where it clicked was taken. Cells
    /// share a claim by its slot, where one cell keeps another from being claimed, which costs a
    /// cell a bot could have used, never a block it takes for its own.
    pub fn claim(self: *Ground, cell: [3]i32) bool {
        for ([_]i32{ -1, 1 }) |dy| if (self.claimed(.{ cell[0], cell[1] + dy, cell[2] })) return false;
        return self.marks[markSlot(cell)].cmpxchgStrong(no_mark, markKey(cell), .acq_rel, .acquire) == null;
    }

    /// Whether the cell is claimed for a bot's block.
    pub fn claimed(self: *const Ground, cell: [3]i32) bool {
        return self.marks[markSlot(cell)].load(.acquire) == markKey(cell);
    }

    /// Frees a cell claimed for a bot's block.
    pub fn release(self: *Ground, cell: [3]i32) void {
        assert(self.marks[markSlot(cell)].load(.monotonic) == markKey(cell));
        self.marks[markSlot(cell)].store(no_mark, .release);
    }

    fn markKey(cell: [3]i32) u64 {
        return @bitCast(blockPosition(cell));
    }

    fn markSlot(cell: [3]i32) usize {
        return @intCast(std.hash.int(markKey(cell)) & (mark_slots - 1));
    }
};

test "a cell is claimed for one bot's block, and none next to it over or under" {
    const ground = try std.testing.allocator.create(Ground);
    defer std.testing.allocator.destroy(ground);
    ground.* = .{};
    try std.testing.expect(ground.claim(.{ 3, 70, -2 }));
    try std.testing.expect(!ground.claim(.{ 3, 70, -2 }));
    try std.testing.expect(!ground.claim(.{ 3, 71, -2 }));
    try std.testing.expect(!ground.claim(.{ 3, 69, -2 }));
    try std.testing.expect(ground.claim(.{ 3, 72, -2 }));
    try std.testing.expect(ground.claim(.{ 4, 70, -2 }));
    ground.release(.{ 3, 70, -2 });
    try std.testing.expect(!ground.claim(.{ 3, 71, -2 }));
    ground.release(.{ 3, 72, -2 });
    try std.testing.expect(ground.claim(.{ 3, 71, -2 }));
}

test "the ground reads a chunk's heightmap" {
    // Heights of 9 bits, 7 to a long, the column's index as its height above the bottom.
    var bytes: [3 + 37 * 8 + 3 + 8]u8 = undefined;
    bytes[0] = 2;
    // A world_surface heightmap of one long, which the motion_blocking one after replaces.
    bytes[1] = 1;
    bytes[2] = 1;
    @memset(bytes[3..11], 0);
    bytes[11] = 4;
    bytes[12] = 37;
    var longs: [37]u64 = @splat(0);
    for (0..256) |column| longs[column / 7] |= @as(u64, column) << @intCast(column % 7 * 9);
    for (longs, 0..) |long, index| std.mem.writeInt(u64, bytes[13 + index * 8 ..][0..8], long, .big);
    const ground = try std.testing.allocator.create(Ground);
    defer std.testing.allocator.destroy(ground);
    ground.* = .{};
    var reader: Reader = .{ .bytes = bytes[0 .. 13 + 37 * 8] };
    try ground.read(-1, 0, &reader);
    // Column 3,2 of chunk -1,0 is block -13,2.
    try std.testing.expectEqual(@as(?f64, -64 + 2 * 16 + 3), ground.at(-13, 2));
    try std.testing.expectEqual(@as(?f64, null), ground.at(20, 2));
    try std.testing.expect(ground.contains(-1, 0));
}

/// Sugar cane's block in the release the bots speak, for the warp scenario's check, set before
/// the bots start.
var cane_block: u16 = 0;

fn isCane(state: u32) bool {
    const blocks = Version.Registry.block_state_to_block;
    return state < blocks.len and blocks[state] == cane_block;
}
pub const item_stone = Version.Registry.itemId("minecraft:stone").?;
const stone_block = Version.Registry.block_state_to_block[@intCast(Version.Registry.blockStateId("minecraft:stone").?)];
const item_tracer = Version.Registry.itemId(items.tracer_kind).?;

/// When an item came to the bot, by the clock and by the game time it last heard.
pub const Added = struct { ns: u64, game_time: u64 };

pub const Counter = enum {
    bytes_in,
    bytes_out,
    packets_in,
    packets_out,
    chunks,
    chunk_bytes,
    unloads,
    /// Server teleports after the first: the server disagreed with where the bot moved.
    corrections,
    players_seen,
    entities_seen,
    cows_seen,
    /// Columns of the warp scenario's farm the bot found three tall, and short.
    cane_full,
    cane_short,
    /// Cows of the warp scenario still where they were summoned, as one that never wandered is.
    cows_unmoved,
    items_seen,
    /// The item loop's tracers the bot dropped and picked up, and of those it picked up the ones
    /// that came round the loop, and the time they took in all.
    tracer_drops,
    tracer_pickups,
    laps,
    lap_ns,
    /// Explosions the server told the bot of, as it tells every player within 64 blocks.
    explosions,
    entities_removed,
    edits,
    acks,
    /// The highest edit sequence the server acknowledged.
    acked_sequence,
    block_changes,
    keepalives,
    /// The world age from the last time update, and when it came.
    game_time,
    game_time_ns,
    joined_ns,
    spawned_ns,
    /// When the bot had its first chunk.
    /// When the bench let the bot join, from which its own join is timed.
    admitted_ns,
    first_chunk_ns,
    /// When the bot first held every chunk of the view around where it stood.
    viewed_ns,
    /// When the server moved the bot to where its scenario starts, and when every chunk of the
    /// view around it there was loaded.
    placed_ns,
    placed_view_ns,
    /// Chunks of the view around where the bot stands that it does not hold, as last counted,
    /// and the offset of one of them, x in the high half and z in the low.
    view_missing,
    view_missing_at,
    /// When the bot reached the place its scenario sends it to.
    arrived_ns,
};

/// How long a placed block waits to be seen before it counts as taking that long and its cell is
/// given up.
const mark_patience_ns = 5 * std.time.ns_per_s;

/// The gap between a bot's actions: at least the first, and up to the second more, at random from
/// the bot's seed, so about one a second.
const action_gap_ns = std.time.ns_per_s / 2;
const action_jitter_ns = std.time.ns_per_s;

/// The most blocks a bot waits to see at once: each waits no longer than the patience, and the bot
/// places one an action gap after the last at the soonest, with one more for the block it places
/// as it gives up the oldest, and one for the clock read after its turn began.
const mark_outstanding = mark_patience_ns / action_gap_ns + 2;

/// A block the bot placed, and when it sent the click.
const Mark = struct { at: [3]i32, sent_ns: u64 };

/// Where a bot last told the server it is, as the bits of its coordinates, NaN until it told any.
/// The swarm keeps every bot's together, which each bot placing a block reads all of: kept with
/// the bots instead, each its own cache miss, they were most of what placing cost.
pub const Told = [3]std.atomic.Value(u64);
const told_nowhere: Told = @splat(.init(@bitCast(std.math.nan(f64))));

/// The cells around a bot it may place its block in, from three to five blocks over its feet and
/// up to three across, in the order bots take them by their index: over its own box, and over the
/// box of a player beside it standing a block higher, which a block may not be placed in.
const mark_cells = cells: {
    var cells: [7 * 7 * 3][3]i32 = undefined;
    for (&cells, 0..) |*cell, index| {
        const at: i32 = @intCast(index);
        cell.* = .{ @mod(at, 7) - 3, 3 + @divFloor(at, 49), @mod(@divFloor(at, 7), 7) - 3 };
    }
    break :cells cells;
};

/// How far from its eyes a player reaches a block's centre, vanilla's block interaction range,
/// short of the block's edge every server allows.
const mark_reach = 4.5;

/// A standing player's eyes over its feet.
const eye_height = 1.62;

/// A standing player's box: its height, and half its width either side of its feet.
const player_height = 1.8;
const player_half_width = 0.3;

/// How far past its box another player may have moved by the time the server places a bot's
/// block: the farthest a scenario moves a bot in a tick, which it may have taken before the click.
const mark_clearance = scenario.travel_speed;

/// The most other players a bot keeps its block clear of, those standing high enough beside it to
/// reach into its cells: more than ever stand about one, as the cells around it hold fewer boxes.
const mark_neighbours = 64;

/// The top of the overworld every terrain is, past which no block is placed.
const world_top = 320;

/// Round trips, of pings or of edits, in buckets a quarter of a power of two wide in microseconds,
/// so any percentile is within about 12% at every scale. Bots record into their own and the swarm adds
/// them up.
pub const Latency = struct {
    pub const buckets = 104;
    counts: [buckets]std.atomic.Value(u32) = @splat(.init(0)),

    pub fn bucket(us: u64) usize {
        if (us < 4) return @intCast(us);
        const octave: usize = 63 - @clz(us);
        const sub: usize = @intCast((us >> @intCast(octave - 2)) & 3);
        return @min(buckets - 1, (octave - 1) * 4 + sub);
    }

    /// The middle of a bucket, in milliseconds.
    pub fn milliseconds(index: usize) f64 {
        if (index < 4) return @as(f64, @floatFromInt(index)) / 1000;
        const octave = index / 4 + 1;
        const low: f64 = @floatFromInt(@as(u64, 4 + index % 4) << @intCast(octave - 2));
        const width: f64 = @floatFromInt(@as(u64, 1) << @intCast(octave - 2));
        return (low + width / 2) / 1000;
    }

    pub fn record(self: *Latency, us: u64) void {
        const count = &self.counts[bucket(us)];
        count.store(count.load(.monotonic) +% 1, .monotonic);
    }
};

test "latency buckets order round trips and keep within an eighth" {
    var previous: usize = 0;
    for ([_]u64{ 0, 3, 4, 7, 8, 15, 1000, 1200, 50_000, 3_000_000 }) |us| {
        const index = Latency.bucket(us);
        try std.testing.expect(index >= previous);
        previous = index;
        if (us >= 8) try std.testing.expect(@abs(Latency.milliseconds(index) * 1000 - @as(f64, @floatFromInt(us))) <= @as(f64, @floatFromInt(us)) / 8);
    }
}

pub const Counters = struct {
    values: [@typeInfo(Counter).@"enum".field_names.len]std.atomic.Value(u64) = @splat(.init(0)),

    pub fn add(self: *Counters, counter: Counter, amount: u64) void {
        // Only the bot's worker adds, so nothing is lost between the two, and neither is locked.
        const value = &self.values[@backingInt(counter)];
        value.store(value.load(.monotonic) +% amount, .monotonic);
    }

    pub fn set(self: *Counters, counter: Counter, value: u64) void {
        self.values[@backingInt(counter)].store(value, .monotonic);
    }

    pub fn get(self: *const Counters, counter: Counter) u64 {
        return self.values[@backingInt(counter)].load(.acquire);
    }

    /// Sets a moment once, so the first time something happened stays. What the bot learned
    /// before it is seen by whoever reads the moment.
    pub fn mark(self: *Counters, counter: Counter, value: u64) void {
        _ = self.values[@backingInt(counter)].cmpxchgStrong(0, @max(1, value), .release, .monotonic);
    }
};

pub const Traffic = struct { count: u64 = 0, wire_bytes: u64 = 0, decoded_bytes: u64 = 0 };

/// The name of a packet the server sends in play.
pub fn playPacketName(id: usize) []const u8 {
    const Names = Protocol.play.toClient.PacketName;
    inline for (@typeInfo(Names).@"enum".field_names) |name| {
        if (Protocol.play.toClient.packetId(@field(Names, name)) == id) return name;
    }
    return "unknown";
}

/// Where a bot is: waiting to join, joining, playing, or gone, as it failed or the bench had it
/// leave.
pub const Phase = enum(u8) { waiting, login, configuration, play, failed, left };

pub const Bot = struct {
    index: u32,
    name: [16]u8 = undefined,
    name_len: u8 = 0,
    fd: linux.fd_t = -1,
    phase: std.atomic.Value(Phase) = .init(.waiting),
    /// Set by the bench for the bot to leave, which its worker does by closing its connection.
    leave: std.atomic.Value(bool) = .init(false),
    compressed: bool = false,
    threshold: usize = 0,
    /// The AES-CFB8 streams once the bot answered the server's encryption request, as every
    /// server in the bench encrypts, as real servers do.
    sending: ?java.Cipher = null,
    receiving: ?cfb8.Decipher = null,
    /// Where the encrypted part of the input starts, once the server encrypts.
    encrypted_from: usize = cfb8.lead,
    /// The encryption answer was queued, so what follows the frame being read is encrypted.
    encryption_pending: bool = false,
    /// What was received, as it came: after the `cfb8.lead` bytes received before it, as far as
    /// `filled`, with `cfb8.slack` bytes past it.
    input: []u8,
    filled: usize = cfb8.lead,
    output: []u8,
    queued: usize = 0,
    /// How far the output is encrypted, which its worker does as it sends it.
    sealed: usize = 0,
    /// In its worker's list of bots to look at.
    listed: bool = false,
    /// Requests the worker's ring holds for the bot: a receive into the input after what it
    /// holds, a send of the first `send_pending` bytes of its output, and its connect.
    receive_pending: bool = false,
    /// The room the pending receive had, and whether it filled it, so more may be waiting.
    receive_room: usize = 0,
    read_again: bool = false,
    send_pending: usize = 0,
    connect_pending: bool = false,
    /// Receiving a frame larger than `input`, of `frame_total` bytes, into the worker's overflow,
    /// or waiting for another bot of the worker to finish with it.
    large: bool = false,
    waiting_overflow: bool = false,
    frame_total: usize = 0,
    /// The last frames read, newest at `recent_count % recent.len`, kept to say what came
    /// before a frame that could not be read.
    recent: [16]Recent = undefined,
    recent_count: usize = 0,
    entity: i32 = 0,
    spawned: bool = false,
    /// The teleport the bot joined with, confirmed on its second tick after rather than at once,
    /// so a whole server tick has passed. A client confirms it once it has built its world, a
    /// moment later, and vanilla 26.3 checks a confirmation handled in the tick the player joined
    /// as a move from the origin. The ticks still to wait.
    unconfirmed: ?i32 = null,
    unconfirmed_ticks: u8 = 0,
    /// Moved by the server to where its scenario starts.
    placed: bool = false,
    /// Stepped from where it was moved, as a player does, before going back.
    stepped: bool = false,
    /// The chunks the bot has loaded, as the server sent and unloaded them, and whether it
    /// waits to hold the whole view around where it was moved.
    loaded: ChunkSet = .{},
    view_pending: bool = false,
    /// What the warp scenario's check counted in each of the farm's chunks.
    farm_tallies: [farm.chunks]farm.Tally = @splat(.{}),
    position: [3]f64 = @splat(0),
    yaw: f32 = 0,
    pitch: f32 = 0,
    on_ground: bool = true,
    /// Walked into something, which the movement it sends tells the server, as a client does.
    collided: bool = false,
    /// The ground the bot walks on in `wander` and places its blocks above, the swarm's.
    ground: ?*Ground = null,
    /// When each item the bot was sent came, by entity, in `item-loop`, to time the tracers' laps.
    item_adds: ?*std.AutoHashMapUnmanaged(i32, Added) = null,
    /// The pickups when the bot last emptied its inventory.
    tracer_cleared: u64 = 0,
    walk: scenario.Walk = .{},
    /// Where the server first put the bot.
    origin: [3]f64 = @splat(0),
    /// The world's spawn, as the server announced it, which every bot shares, unlike where each
    /// was put: vanilla puts joining players anywhere within ten blocks of it.
    spawn: ?[3]f64 = null,
    /// Ticks since the bot spawned.
    ticks: u64 = 0,
    sequence: i32 = 0,
    flying: bool = false,
    stocked: bool = false,
    heading: f64 = 0,
    random: std.Random.DefaultPrng,
    failure: ?anyerror = null,
    /// When the bot last read and last sent anything, and what it was doing when it failed, to
    /// tell a server that dropped a bot from a bot that went quiet.
    last_read_ns: u64 = 0,
    last_sent_ns: u64 = 0,
    state: [255]u8 = undefined,
    state_len: u8 = 0,
    reason: [160]u8 = undefined,
    reason_len: u8 = 0,
    counters: Counters = .{},
    /// Round trips of pings, which vanilla answers from its network thread.
    latency: Latency = .{},
    /// How long the bot's actions took: from placing a block until the server told it the block
    /// is there, as it tells every player in view. The world changes only as the server ticks, so
    /// this is the wait for a tick, the tick and what the server is still sending, the delay
    /// players feel, the same on every server.
    action_latency: Latency = .{},
    /// The blocks the bot placed that it has yet to see, each with its cell claimed until it is
    /// seen or given up on, the first `mark_count`.
    marks: [mark_outstanding]Mark = undefined,
    mark_count: u8 = 0,
    /// Where the server was last told the bot is, which other bots keep their blocks out of, as
    /// a server refuses a block placed where a player stands: the bot's entry in the swarm's
    /// table, none outside a swarm.
    told: ?*Told = null,
    /// When the bot next uses its hand.
    action_due_ns: u64 = 0,
    /// When the bot may start joining, once the swarm admits it.
    due_ns: std.atomic.Value(u64) = .init(std.math.maxInt(u64)),

    /// Where scenarios lay their spots out from: the middle of the origin's column, which every
    /// world was pregenerated around, the same on every server. Not the spawn a server reports,
    /// which servers pick apart on the same world, as Lightning Rod puts it at the origin where
    /// vanilla searched out another. Its height is the spawn's, or where the bot was put if the
    /// server never said.
    pub fn home(self: *const Bot) [3]f64 {
        return .{ 0.5, (self.spawn orelse self.origin)[1], 0.5 };
    }

    pub fn label(self: *const Bot) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn stateText(self: *const Bot) []const u8 {
        return self.state[0..self.state_len];
    }

    pub fn reasonText(self: *const Bot) []const u8 {
        return self.reason[0..self.reason_len];
    }

    /// Writes the frame the bot could not read to `failed-frames/<bot>.bin` in the run's directory: a
    /// line of JSON saying what failed and what came before, then everything the input held,
    /// decrypted, the frame at `frame_start..frame_end` among it. Whether its bytes are a whole stream of the wrong
    /// length, a stream that turns into another packet partway, or nothing like a frame at all
    /// tells a server's bad bytes from a bot that lost its place.
    fn saveFailure(self: *Bot, worker: *Worker, err: anyerror, buffer: []const u8, frame_start: usize, frame_end: usize) void {
        const directory = worker.swarm.config.failed_frames orelse return;
        const encrypted_from = if (self.receiving != null and !self.encryption_pending) self.encrypted_from else self.filled;
        @memcpy(worker.plain[0 .. encrypted_from - cfb8.lead], buffer[cfb8.lead..encrypted_from]);
        self.decrypt(buffer, encrypted_from, self.filled, worker.plain[encrypted_from - cfb8.lead ..]);
        const input = worker.plain[0 .. self.filled - cfb8.lead];
        var name: [64]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&name, "failed-frames/{s}.bin", .{self.label()}, 0) catch return;
        _ = linux.mkdirat(directory, "failed-frames", 0o755);
        const opened = linux.openat(directory, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
        if (linux.errno(opened) != .SUCCESS) return;
        const fd: linux.fd_t = @intCast(opened);
        defer _ = linux.close(fd);
        var header_bytes: [2048]u8 = undefined;
        var header: std.Io.Writer = .fixed(&header_bytes);
        header.print("{{\"bot\":\"{s}\",\"error\":\"{s}\",\"phase\":\"{s}\",\"compressed\":{},\"encrypted\":{},\"overflow\":{},\"frame_start\":{d},\"frame_end\":{d},\"input_bytes\":{d},\"encrypted_from\":{d},\"frames_read\":{d},\"recent\":[", .{
            self.label(), @errorName(err), @tagName(self.phase.load(.monotonic)), self.compressed, self.receiving != null, self.large, frame_start - cfb8.lead, frame_end - cfb8.lead, input.len, encrypted_from - cfb8.lead, self.recent_count,
        }) catch return;
        // Oldest first: packet id, bytes on the wire, bytes decoded.
        const kept = @min(self.recent_count, self.recent.len);
        for (0..kept) |offset| {
            const entry = self.recent[(self.recent_count - kept + offset) % self.recent.len];
            header.print("{s}[{d},{d},{d}]", .{ if (offset == 0) "" else ",", entry.id, entry.wire, entry.decoded }) catch return;
        }
        header.writeAll("]}\n") catch return;
        for ([_][]const u8{ header.buffered(), input }) |bytes| {
            var written: usize = 0;
            while (written < bytes.len) {
                const result = linux.write(fd, bytes[written..].ptr, bytes.len - written);
                if (linux.errno(result) != .SUCCESS or result == 0) return;
                written += result;
            }
        }
    }

    fn fail(self: *Bot, err: anyerror, reason: []const u8) void {
        // A bot that left is done with: what completes after it closed is not a failure.
        if (self.phase.load(.monotonic) == .failed or self.phase.load(.monotonic) == .left) return;
        self.failure = err;
        const moment = now();
        const state = std.fmt.bufPrint(&self.state, "{s}, spawned {}, placed {}, read {d} ms and sent {d} ms before, {d} keep alives, receiving {}, awaiting overflow {}, holding {d} B, queued {d} B", .{
            @tagName(self.phase.load(.monotonic)),              self.spawned,                                       self.placed,
            (moment -| self.last_read_ns) / std.time.ns_per_ms, (moment -| self.last_sent_ns) / std.time.ns_per_ms, self.counters.get(.keepalives),
            self.receive_pending,                               self.waiting_overflow,                              self.filled - cfb8.lead,
            self.queued,
        }) catch "";
        self.state_len = @intCast(state.len);
        var length: usize = 0;
        // Keep the readable part of a disconnect reason, whatever form it came in.
        for (reason) |byte| {
            if (length == self.reason.len) break;
            if (byte >= 32 and byte < 127) {
                self.reason[length] = byte;
                length += 1;
            }
        }
        self.reason_len = @intCast(length);
        self.phase.store(.failed, .release);
        self.close();
    }

    /// Its receive and send in the worker's ring complete once the socket is shut down, rather
    /// than hold it open.
    fn close(self: *Bot) void {
        while (self.mark_count > 0) self.markDone(self.mark_count - 1);
        if (self.fd >= 0) {
            _ = linux.shutdown(self.fd, linux.SHUT.RDWR);
            _ = linux.close(self.fd);
        }
        self.fd = -1;
    }

    /// Queues one packet: the id and body in `packet`, framed as the connection expects.
    pub fn queue(self: *Bot, packet: []const u8) !void {
        assert(packet.len > 0);
        // Bots send small packets, always below the threshold, so they never compress.
        if (self.compressed) assert(packet.len < self.threshold);
        const length = packet.len + @intFromBool(self.compressed);
        var header: [4]u8 = undefined;
        const header_len = putVarint(&header, @intCast(length));
        if (self.queued + header_len + length > self.output.len) return error.OutputFull;
        @memcpy(self.output[self.queued..][0..header_len], header[0..header_len]);
        self.queued += header_len;
        if (self.compressed) {
            self.output[self.queued] = 0;
            self.queued += 1;
        }
        @memcpy(self.output[self.queued..][0..packet.len], packet);
        self.queued += packet.len;
        self.counters.add(.packets_out, 1);
    }

    /// Queues a packet that may reach the compression threshold, compressing it then, as a client
    /// does. Only the encryption answer can, with a server's key of 2048 bits.
    fn queueCompressible(self: *Bot, worker: *Worker, packet: []const u8) !void {
        if (!self.compressed or packet.len < self.threshold) return self.queue(packet);
        var compressed: [2048]u8 = undefined;
        const body = try worker.workspace.compressor.encode(packet, &compressed);
        var size: [5]u8 = undefined;
        const size_len = putVarint(&size, @intCast(packet.len));
        var header: [4]u8 = undefined;
        const header_len = putVarint(&header, @intCast(size_len + body.len));
        const length = header_len + size_len + body.len;
        if (self.queued + length > self.output.len) return error.OutputFull;
        const framed = self.output[self.queued..][0..length];
        @memcpy(framed[0..header_len], header[0..header_len]);
        @memcpy(framed[header_len..][0..size_len], size[0..size_len]);
        @memcpy(framed[header_len + size_len ..], body);
        self.queued += length;
        self.counters.add(.packets_out, 1);
    }

    /// The first `count` bytes of the output went out.
    fn wrote(self: *Bot, count: usize) void {
        assert(count <= self.send_pending and self.send_pending <= self.queued);
        self.counters.add(.bytes_out, count);
        std.mem.copyForwards(u8, self.output[0 .. self.queued - count], self.output[count..self.queued]);
        self.queued -= count;
        self.sealed -= count;
        self.send_pending = 0;
    }

    /// A socket of its own, which the worker's ring connects.
    fn open(self: *Bot) !void {
        const socket = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(socket) != .SUCCESS) return error.SocketFailed;
        self.fd = @intCast(socket);
        self.sending = null;
        self.receiving = null;
        self.sealed = 0;
        self.filled = cfb8.lead;
        self.encrypted_from = cfb8.lead;
        self.encryption_pending = false;
        const one: i32 = 1;
        _ = linux.setsockopt(self.fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, std.mem.asBytes(&one), @sizeOf(i32));
    }

    /// Logs in once connected.
    fn connected(self: *Bot, address: linux.sockaddr.in, view_distance: u8) !void {
        self.phase.store(.login, .release);

        var buffer: [128]u8 = undefined;
        var packet: Packet = .init(&buffer, 0);
        packet.varint(protocol_number);
        packet.string("localhost");
        packet.int(u16, std.mem.bigToNative(u16, address.port));
        packet.varint(2);
        try self.queue(packet.bytes());

        packet = .init(&buffer, Protocol.login.toServer.packetId(.hello));
        packet.string(self.label());
        packet.int(u128, offlineUuid(self.label()));
        try self.queue(packet.bytes());
        _ = view_distance;
    }

    /// Reads what the socket holds and handles every whole frame in it.
    /// Handles the `result` bytes the ring received after what the input held: every whole
    /// frame now in it.
    fn received(self: *Bot, worker: *Worker, result: usize) !void {
        const buffer = self.inputBuffer(worker);
        assert(result > 0 and result <= buffer.len - cfb8.slack - self.filled);
        self.filled += result;

        var start: usize = cfb8.lead;
        // The whole length of the frame left incomplete, once its length arrived.
        var incomplete: usize = 0;
        while (start < self.filled) {
            // The frame's length and the start of its packet, which the bot reads of every frame.
            const head = if (self.receiving) |*decipher| decipher.bytes(buffer, start) else buffer[start..][0..cfb8.step].*;
            const length, const prefix = readVarint(head[0..@min(head.len, self.filled - start)]) catch |err| switch (err) {
                error.Incomplete => break,
                else => {
                    self.saveFailure(worker, err, buffer, start, self.filled);
                    return err;
                },
            };
            if (length <= 0 or length > frame_maximum) {
                self.saveFailure(worker, error.InvalidFrame, buffer, start, self.filled);
                return error.InvalidFrame;
            }
            const end = start + prefix + @as(usize, @intCast(length));
            if (end > self.filled) {
                incomplete = end - start;
                break;
            }
            self.frame(worker, buffer, start + prefix, end, head[prefix..]) catch |err| {
                self.saveFailure(worker, err, buffer, start, end);
                return err;
            };
            if (self.phase.load(.monotonic) == .failed or self.phase.load(.monotonic) == .left) return;
            start = end;
            // What arrived after the encryption request is encrypted, as if the secret came
            // before it.
            if (self.encryption_pending) {
                buffer[end - cfb8.lead ..][0..cfb8.lead].* = self.receiving.?.secret;
                self.encrypted_from = end;
                self.encryption_pending = false;
            }
        }
        if (start > cfb8.lead) {
            std.mem.copyForwards(u8, buffer[0 .. self.filled - start + cfb8.lead], buffer[start - cfb8.lead .. self.filled]);
            self.filled -= start - cfb8.lead;
            self.encrypted_from = cfb8.lead;
        }
        if (self.large) {
            // It received exactly the rest of its large frame, so nothing follows it.
            if (self.filled == cfb8.lead) {
                @memcpy(self.input[0..cfb8.lead], buffer[0..cfb8.lead]);
                self.large = false;
                worker.overflow_owner = null;
            }
        } else if (cfb8.lead + incomplete + cfb8.slack > self.input.len) {
            self.frame_total = incomplete;
            self.waiting_overflow = true;
        }
    }

    /// Where the bot's input is.
    fn inputBuffer(self: *const Bot, worker: *const Worker) []u8 {
        return if (self.large) worker.overflow else self.input;
    }

    /// Where the bot receives next, or null while it waits for its worker's overflow.
    fn receiveSpan(self: *Bot, worker: *Worker) ?[]u8 {
        if (self.waiting_overflow) {
            if (worker.overflow_owner != null) return null;
            worker.overflow_owner = self.index;
            @memcpy(worker.overflow[0..self.filled], self.input[0..self.filled]);
            self.large = true;
            self.waiting_overflow = false;
        }
        // Only the rest of the large frame, so that the overflow holds no more than it.
        if (self.large) return worker.overflow[self.filled .. cfb8.lead + self.frame_total];
        return self.input[self.filled .. self.input.len - cfb8.slack];
    }

    /// The input from `from` to `to`, decrypted, into the start of `out`.
    fn decrypt(self: *const Bot, buffer: []const u8, from: usize, to: usize, out: []u8) void {
        if (self.receiving) |*decipher| decipher.stretch(buffer, from, to, out) else @memcpy(out[0 .. to - from], buffer[from..to]);
    }

    /// Handles the frame at `buffer[from..to]`, whose first bytes are `head`, followed by others
    /// if it is shorter. In play, every bot but the first decodes a packet only as far as it
    /// reads it, as most of what servers send, entities moving above all, is only counted: its
    /// id, and what `wants` says of it, and passes the rest by. The first bot decodes everything
    /// whole, checking every server's frames decrypt and inflate as a client's would.
    fn frame(self: *Bot, worker: *Worker, buffer: []const u8, from: usize, to: usize, head: []const u8) !void {
        if (self.phase.load(.monotonic) != .play or self.index == 0) return self.readWhole(worker, buffer, from, to);
        // Most packets are small, so neither compressed nor with an id past the head.
        const known = head[0..@min(head.len, to - from)];
        const compressed: usize = @intFromBool(self.compressed);
        if (known.len >= compressed + 2 and (!self.compressed or known[0] == 0)) {
            const low = known[compressed];
            const high = known[compressed + 1];
            if (low < 0x80 or high < 0x80) {
                const id: usize = if (low < 0x80) low else @as(usize, low & 0x7f) | @as(usize, high) << 7;
                const want: Want = if (id < wants.len) wants[id] else .nothing;
                if (want == .nothing) {
                    self.account(worker, @intCast(id), to - from, to - from - compressed);
                    return;
                }
                if (want == .whole) return self.readWhole(worker, buffer, from, to);
            }
        }
        return self.readStart(worker, buffer, from, to);
    }

    fn readWhole(self: *Bot, worker: *Worker, buffer: []const u8, from: usize, to: usize) !void {
        self.decrypt(buffer, from, to, worker.plain);
        return self.whole(worker, worker.plain[0 .. to - from]);
    }

    /// Reads the packet of the frame at `buffer[from..to]` only as far as the bot wants of it. Out
    /// of line, as chunks are what it reads mostly, whose room on the stack no other frame needs.
    noinline fn readStart(self: *Bot, worker: *Worker, buffer: []const u8, from: usize, to: usize) !void {
        var head: [start_bytes + cfb8.slack]u8 = undefined;
        const taken = @min(to - from, start_bytes);
        self.decrypt(buffer, from, from + taken, &head);
        var body: []const u8 = head[0..taken];
        var decoded = to - from;
        var peeked: [peek_maximum]u8 = undefined;
        var start = from;
        var inflated = false;
        if (self.compressed) {
            const length, const prefix = try readVarint(body);
            body = body[prefix..];
            decoded -= prefix;
            start += prefix;
            if (length != 0) {
                if (length < 0 or length > decoded_maximum) return error.InvalidPacket;
                decoded = @intCast(length);
                inflated = true;
                body = try self.peek(worker, buffer, start, to, peeked[0..@min(peeked.len, decoded)]);
            }
        }
        var reader: Reader = .{ .bytes = body };
        const id = try reader.varint();
        const want: Want = if (id >= 0 and id < wants.len) wants[@intCast(id)] else .nothing;
        if (want == .whole or (id == Protocol.play.toClient.packetId(.level_chunk_with_light) and worker.swarm.config.kind == .warp)) return self.readWhole(worker, buffer, from, to);
        // Block changes are read whole while the bench waits to see blocks set, and where bots
        // collide with blocks.
        if (isBlockChange(id) and (self.watchesBlocks(worker) or self.collides())) return self.readWhole(worker, buffer, from, to);
        // A chunk of the blocks bots collide with that no bot read before is read whole.
        if (id == Protocol.play.toClient.packetId(.level_chunk_with_light) and self.collidesIn(reader)) return self.readWhole(worker, buffer, from, to);
        // A chunk no bot read before is read on through its heightmaps, which bots walk on and
        // place their blocks above.
        if (id == Protocol.play.toClient.packetId(.level_chunk_with_light) and self.walksOn(reader)) {
            body = if (inflated) try self.peek(worker, buffer, start, to, worker.ground_start[0..@min(worker.ground_start.len, decoded)]) else plain: {
                const end = @min(to, start + ground_peek);
                self.decrypt(buffer, start, end, worker.plain);
                break :plain worker.plain[0 .. end - start];
            };
            reader = .{ .bytes = body };
            _ = try reader.varint();
        }
        self.account(worker, id, to - from, decoded);
        try self.playPacket(worker, id, &reader, to - from);
    }

    fn collides(self: *const Bot) bool {
        const ground = self.ground orelse return false;
        return ground.collide;
    }

    /// Whether the chunk whose packet the reader is at is one of the blocks bots collide with,
    /// which no bot read before.
    fn collidesIn(self: *const Bot, reader: Reader) bool {
        const ground = self.ground orelse return false;
        const blocks = ground.blocks orelse return false;
        var at = reader;
        const x = at.int(i32) catch return false;
        const z = at.int(i32) catch return false;
        return blocks.wants(x, z);
    }

    /// Whether the bot reads the ground of the chunk whose packet the reader is at, which no bot
    /// read before.
    fn walksOn(self: *const Bot, reader: Reader) bool {
        const ground = self.ground orelse return false;
        var at = reader;
        const x = at.int(i32) catch return false;
        const z = at.int(i32) catch return false;
        return !ground.contains(x, z);
    }

    /// The first `output.len` bytes the compressed packet at `buffer[from..to]` decodes to,
    /// decrypting and inflating only as much of it as they take: the start of a stream, rarely
    /// more than its first few hundred bytes.
    fn peek(self: *const Bot, worker: *Worker, buffer: []const u8, from: usize, to: usize, output: []u8) ![]const u8 {
        var taken: usize = 256;
        while (true) : (taken *= 8) {
            const end = @min(to, from + taken);
            self.decrypt(buffer, from, end, worker.plain);
            if (worker.recent.first(worker.plain[0 .. end - from], output)) |_| {
                return output;
            } else |err| if (end == to) return err;
        }
    }

    /// Counts a frame the bot read, under the packet's id in play.
    fn account(self: *Bot, worker: *Worker, id: i32, wire: usize, decoded: usize) void {
        self.counters.add(.packets_in, 1);
        self.recent[self.recent_count % self.recent.len] = .{ .id = id, .wire = @intCast(wire), .decoded = @intCast(decoded) };
        self.recent_count += 1;
        const traffic = if (self.phase.load(.monotonic) == .play and id >= 0 and id < worker.play.len) &worker.play[@intCast(id)] else &worker.setup;
        traffic.count += 1;
        traffic.wire_bytes += wire;
        traffic.decoded_bytes += decoded;
    }

    /// Handles a frame decrypted whole, inflating its packet whole.
    fn whole(self: *Bot, worker: *Worker, raw: []const u8) !void {
        if (self.index == 0 and self.phase.load(.monotonic) == .play) if (worker.swarm.config.dump) |fd| {
            var size: [4]u8 = undefined;
            std.mem.writeInt(u32, &size, @intCast(raw.len), .little);
            _ = linux.write(fd, &size, 4);
            _ = linux.write(fd, raw.ptr, raw.len);
        };
        var body = raw;
        if (self.compressed) {
            const length, const prefix = try readVarint(raw);
            body = raw[prefix..];
            if (length != 0) {
                if (length < 0 or length > decoded_maximum) return error.InvalidPacket;
                body = try worker.workspace.decompressor.decode(body, worker.decoded[0..@intCast(length)]);
            }
        }
        var reader: Reader = .{ .bytes = body };
        const id = try reader.varint();
        self.account(worker, id, raw.len, body.len);
        switch (self.phase.load(.monotonic)) {
            .login => try self.loginPacket(worker, id, &reader),
            .configuration => try self.configurationPacket(id, &reader),
            .play => try self.playPacket(worker, id, &reader, raw.len),
            .waiting, .failed, .left => unreachable,
        }
    }

    fn loginPacket(self: *Bot, worker: *Worker, id: i32, reader: *Reader) !void {
        const In = Protocol.login.toClient;
        const Out = Protocol.login.toServer;
        var buffer: [256]u8 = undefined;
        if (id == In.packetId(.login_compression)) {
            const threshold = try reader.varint();
            self.compressed = threshold >= 0;
            self.threshold = @intCast(@max(threshold, 0));
        } else if (id == In.packetId(.login_finished)) {
            var packet: Packet = .init(&buffer, Out.packetId(.login_acknowledged));
            try self.queue(packet.bytes());
            self.phase.store(.configuration, .release);
            try self.introduce();
        } else if (id == In.packetId(.custom_query)) {
            var packet: Packet = .init(&buffer, Out.packetId(.custom_query_answer));
            packet.varint(try reader.varint());
            packet.boolean(false);
            try self.queue(packet.bytes());
        } else if (id == In.packetId(.cookie_request)) {
            var packet: Packet = .init(&buffer, Out.packetId(.cookie_response));
            packet.string(try reader.string());
            packet.boolean(false);
            try self.queue(packet.bytes());
        } else if (id == In.packetId(.hello)) {
            try self.encrypt(worker, reader);
        } else if (id == In.packetId(.login_disconnect)) {
            self.fail(error.LoginRejected, reader.rest());
        }
    }

    /// Answers the server's encryption request as a client does, without asking Mojang's session
    /// server: the shared secret and the server's token, each encrypted with its public key.
    /// Everything after the answer is encrypted both ways.
    fn encrypt(self: *Bot, worker: *Worker, reader: *Reader) !void {
        _ = try reader.string();
        const public_key = try reader.string();
        const token = try reader.string();
        var secret: [16]u8 = undefined;
        self.random.random().bytes(&secret);
        var encrypted_secret: [rsa_bytes_maximum]u8 = undefined;
        var encrypted_token: [rsa_bytes_maximum]u8 = undefined;
        const secret_bytes = try rsaEncrypt(self.random.random(), public_key, &secret, &encrypted_secret);
        const token_bytes = try rsaEncrypt(self.random.random(), public_key, token, &encrypted_token);
        var buffer: [2 * rsa_bytes_maximum + 16]u8 = undefined;
        var packet: Packet = .init(&buffer, Protocol.login.toServer.packetId(.key));
        packet.string(secret_bytes);
        packet.string(token_bytes);
        try self.queueCompressible(worker, packet.bytes());
        self.sealed = self.queued;
        self.sending = java.Cipher.init(secret);
        self.receiving = .init(secret);
        self.encryption_pending = true;
    }

    /// What a vanilla client sends as configuration starts: its brand and settings.
    fn introduce(self: *Bot) !void {
        const Out = Protocol.configuration.toServer;
        var buffer: [128]u8 = undefined;
        var packet: Packet = .init(&buffer, Out.packetId(.custom_payload));
        packet.string("minecraft:brand");
        packet.string("vanilla");
        try self.queue(packet.bytes());
        packet = .init(&buffer, Out.packetId(.client_information));
        packet.string("en_us");
        packet.int(i8, @intCast(scenario.view_distance));
        packet.varint(0);
        packet.boolean(true);
        packet.int(u8, 0x7f);
        packet.varint(1);
        packet.boolean(false);
        packet.boolean(true);
        packet.varint(0);
        try self.queue(packet.bytes());
    }

    fn configurationPacket(self: *Bot, id: i32, reader: *Reader) !void {
        const In = Protocol.configuration.toClient;
        const Out = Protocol.configuration.toServer;
        var buffer: [512]u8 = undefined;
        if (id == In.packetId(.select_known_packs)) {
            // Claim every pack the server offers, as a vanilla client of the same release does.
            var packet: Packet = .init(&buffer, Out.packetId(.select_known_packs));
            packet.raw(reader.rest());
            try self.queue(packet.bytes());
        } else if (id == In.packetId(.keep_alive)) {
            var packet: Packet = .init(&buffer, Out.packetId(.keep_alive));
            packet.int(i64, try reader.int(i64));
            try self.queue(packet.bytes());
        } else if (id == In.packetId(.ping)) {
            var packet: Packet = .init(&buffer, Out.packetId(.pong));
            packet.int(i32, try reader.int(i32));
            try self.queue(packet.bytes());
        } else if (id == In.packetId(.cookie_request)) {
            var packet: Packet = .init(&buffer, Out.packetId(.cookie_response));
            packet.string(try reader.string());
            packet.boolean(false);
            try self.queue(packet.bytes());
        } else if (id == In.packetId(.code_of_conduct)) {
            var packet: Packet = .init(&buffer, Out.packetId(.accept_code_of_conduct));
            try self.queue(packet.bytes());
        } else if (id == In.packetId(.finish_configuration)) {
            var packet: Packet = .init(&buffer, Out.packetId(.finish_configuration));
            try self.queue(packet.bytes());
            self.phase.store(.play, .release);
            self.counters.mark(.joined_ns, now());
        } else if (id == In.packetId(.disconnect)) {
            self.fail(error.ConfigurationRejected, reader.rest());
        }
    }

    /// How much of a packet the bot reads in play: only its id, its first `peek_maximum` bytes, as
    /// many where it keeps track of items, or all of it. A packet read further than it wants
    /// reads truncated and fails the bot, its frame saved, rather than reading wrong.
    const Want = enum(u8) { nothing, start, whole };

    /// What the bot wants of each packet, by its id: all that `playPacket` handles.
    const wants = wants: {
        const In = Protocol.play.toClient;
        var table: [256]Want = @splat(.nothing);
        for ([_]In.PacketName{
            .forget_level_chunk, .pong_response, .keep_alive,      .ping,             .set_time,          .login,               .set_default_spawn_position,
            .player_position,    .add_entity,    .remove_entities, .take_item_entity, .block_changed_ack, .start_configuration, .disconnect,
        }) |name| table[@intCast(In.packetId(name))] = .whole;
        // A chunk in the warp scenario is read whole all the same, as its check counts its blocks.
        for ([_]In.PacketName{ .level_chunk_with_light, .chunk_batch_finished, .block_update, .section_blocks_update, .explode }) |name| table[@intCast(In.packetId(name))] = .start;
        break :wants table;
    };

    fn playPacket(self: *Bot, worker: *Worker, id: i32, reader: *Reader, frame_bytes: usize) !void {
        const In = Protocol.play.toClient;
        const Out = Protocol.play.toServer;
        var buffer: [256]u8 = undefined;
        if (id == In.packetId(.level_chunk_with_light)) {
            // The chunk's x and z lead the packet, which the farm check below reads whole.
            const at = reader.bytes[reader.at..];
            if (at.len >= 8) {
                const chunk_x = std.mem.readInt(i32, at[0..4], .big);
                const chunk_z = std.mem.readInt(i32, at[4..8], .big);
                self.loaded.insert(chunk_x, chunk_z);
                if (self.ground) |ground| {
                    var heightmaps: Reader = .{ .bytes = at[8..] };
                    try ground.read(chunk_x, chunk_z, &heightmaps);
                    if (ground.blocks) |blocks| if (blocks.wants(chunk_x, chunk_z)) try blocks.store(chunk_x, chunk_z, at[8..]);
                }
            }
            self.counters.add(.chunks, 1);
            self.checkView();
            self.counters.add(.chunk_bytes, frame_bytes);
            if (self.counters.get(.chunks) == 1) self.counters.mark(.first_chunk_ns, now());
            if (worker.swarm.config.kind == .warp) {
                const tally = try farm.checkChunk(reader.rest(), isCane);
                // The latest of a chunk sent again replaces what it counted before.
                if (tally.chunk) |index| {
                    const before = self.farm_tallies[index];
                    self.farm_tallies[index] = tally;
                    self.counters.set(.cane_full, self.counters.get(.cane_full) - before.full + tally.full);
                    self.counters.set(.cane_short, self.counters.get(.cane_short) - before.short + tally.short);
                }
            }
        } else if (id == In.packetId(.explode)) {
            self.counters.add(.explosions, 1);
        } else if (id == In.packetId(.chunk_batch_finished)) {
            var packet: Packet = .init(&buffer, Out.packetId(.chunk_batch_received));
            packet.int(u32, @bitCast(chunks_per_tick));
            try self.queue(packet.bytes());
        } else if (id == In.packetId(.forget_level_chunk)) {
            self.counters.add(.unloads, 1);
            // The chunk as one long, z above x.
            const value = try reader.int(u64);
            self.loaded.remove(@bitCast(@as(u32, @truncate(value))), @bitCast(@as(u32, @truncate(value >> 32))));
        } else if (id == In.packetId(.pong_response)) {
            const sent: u64 = @bitCast(try reader.int(i64));
            const moment = now();
            if (moment > sent) self.latency.record((moment - sent) / std.time.ns_per_us);
        } else if (id == In.packetId(.keep_alive)) {
            var packet: Packet = .init(&buffer, Out.packetId(.keep_alive));
            packet.int(i64, try reader.int(i64));
            try self.queue(packet.bytes());
            self.counters.add(.keepalives, 1);
        } else if (id == In.packetId(.ping)) {
            var packet: Packet = .init(&buffer, Out.packetId(.pong));
            packet.int(i32, try reader.int(i32));
            try self.queue(packet.bytes());
        } else if (id == In.packetId(.set_time)) {
            self.counters.set(.game_time, @bitCast(try reader.int(i64)));
            self.counters.set(.game_time_ns, now());
        } else if (id == In.packetId(.login)) {
            self.entity = try reader.int(i32);
        } else if (id == In.packetId(.set_default_spawn_position)) {
            // The dimension it is in, then the block.
            _ = try reader.take(@intCast(try reader.varint()));
            const at = try reader.int(i64);
            self.spawn = .{
                @as(f64, @floatFromInt(at >> 38)) + 0.5,
                @floatFromInt(@as(i64, at << 52) >> 52),
                @as(f64, @floatFromInt(@as(i64, at << 26) >> 38)) + 0.5,
            };
            self.markJoined();
        } else if (id == In.packetId(.player_position)) {
            try self.teleported(worker, reader);
        } else if (id == In.packetId(.add_entity)) {
            const entity = try reader.varint();
            _ = try reader.take(16);
            const kind = try reader.varint();
            self.counters.add(if (kind == entity_player) .players_seen else .entities_seen, 1);
            if (kind == entity_cow) self.counters.add(.cows_seen, 1);
            if (kind == entity_item) {
                self.counters.add(.items_seen, 1);
                if (self.item_adds) |adds| try adds.put(worker.swarm.allocator, entity, .{ .ns = now(), .game_time = self.counters.get(.game_time) });
            }
            if (kind == entity_cow and worker.swarm.config.kind == .warp) {
                var at: [3]f64 = undefined;
                for (&at) |*axis| axis.* = @bitCast(try reader.int(u64));
                if (farm.atSummonSpot(at)) self.counters.add(.cows_unmoved, 1);
            }
        } else if (id == In.packetId(.take_item_entity)) {
            const collected = try reader.varint();
            if (try reader.varint() == self.entity) self.pickedUp(collected);
        } else if (id == In.packetId(.remove_entities)) {
            self.counters.add(.entities_removed, @intCast(@max(0, try reader.varint())));
        } else if (id == In.packetId(.block_changed_ack)) {
            self.counters.add(.acks, 1);
            const sequence: u64 = @intCast(@max(0, try reader.varint()));
            if (sequence > self.counters.get(.acked_sequence)) self.counters.set(.acked_sequence, sequence);
        } else if (isBlockChange(id)) {
            self.counters.add(.block_changes, 1);
            // One read only in part, as what it waits for began after it came, holds none of it.
            if (self.watchesBlocks(worker) or self.collides()) self.sawBlocks(worker.swarm, id == In.packetId(.block_update), reader) catch |err| if (err != error.Truncated) return err;
        } else if (id == In.packetId(.start_configuration)) {
            var packet: Packet = .init(&buffer, Out.packetId(.configuration_acknowledged));
            try self.queue(packet.bytes());
            self.phase.store(.configuration, .release);
        } else if (id == In.packetId(.disconnect)) {
            self.fail(error.Kicked, reader.rest());
        }
    }

    fn teleported(self: *Bot, worker: *Worker, reader: *Reader) !void {
        const teleport = try reader.varint();
        var target: [3]f64 = undefined;
        for (&target) |*axis| axis.* = @bitCast(try reader.int(u64));
        for (0..3) |_| _ = try reader.int(u64);
        const yaw: f32 = @bitCast(try reader.int(u32));
        const pitch: f32 = @bitCast(try reader.int(u32));
        const relative = try reader.int(u32);
        const before = self.position;
        for (0..3) |axis| self.position[axis] = if (relative & (@as(u32, 1) << @intCast(axis)) != 0) self.position[axis] + target[axis] else target[axis];
        self.yaw = if (relative & 8 != 0) self.yaw + yaw else yaw;
        self.pitch = if (relative & 16 != 0) self.pitch + pitch else pitch;

        // A teleport before the first is confirmed goes after it.
        try self.confirm(true);
        if (self.spawned) {
            try self.accept(teleport);
        } else {
            self.unconfirmed = teleport;
            self.unconfirmed_ticks = 1;
        }
        // The bench has the server move each bot to where its scenario starts, which corrects
        // nothing.
        const swarm = worker.swarm;
        const placed = if (scenario.startSpot(swarm.config, self, swarm.bots.len)) |spot| at: {
            for (spot, self.position) |want, have| if (@abs(want - have) > 0.01) break :at false;
            break :at true;
        } else false;
        if (placed and !self.placed) {
            self.placed = true;
            self.counters.mark(.placed_ns, now());
            self.view_pending = true;
        }
        // A correction moves the bot from where it is, by more than a move rounds to.
        const moved = for (before, self.position) |was, now_at| {
            if (@abs(was - now_at) > 0.01) break true;
        } else false;
        if (self.spawned and !placed and moved) {
            self.counters.add(.corrections, 1);
        } else if (!self.spawned) {
            self.spawned = true;
            self.origin = self.position;
            self.markJoined();
        }
        self.checkView();
        // A 26.3 client sends no move after its confirmation, which carries the position, and the
        // server takes one position a tick at most.
    }

    /// Confirms a teleport with where it left the bot, as 26.3 does.
    fn accept(self: *Bot, teleport: i32) !void {
        var buffer: [64]u8 = undefined;
        var packet: Packet = .init(&buffer, Protocol.play.toServer.packetId(.accept_teleportation));
        packet.varint(teleport);
        for (self.position) |axis| packet.int(u64, @bitCast(axis));
        packet.int(u32, @bitCast(self.yaw));
        packet.int(u32, @bitCast(self.pitch));
        try self.queue(packet.bytes());
        self.tell();
    }

    /// Confirms the teleport the bot joined with, if it is still to, and says its world is loaded,
    /// as a client does once it has built it.
    pub fn confirm(self: *Bot, at_once: bool) !void {
        const teleport = self.unconfirmed orelse return;
        if (!at_once and self.unconfirmed_ticks != 0) {
            self.unconfirmed_ticks -= 1;
            return;
        }
        self.unconfirmed = null;
        try self.accept(teleport);
        var buffer: [8]u8 = undefined;
        var packet: Packet = .init(&buffer, Protocol.play.toServer.packetId(.player_loaded));
        try self.queue(packet.bytes());
    }

    /// Marks the bot joined once it is in the world and knows the world's spawn, which servers
    /// send before or after the player's first position, as everywhere it goes is laid out from
    /// the spawn.
    fn markJoined(self: *Bot) void {
        if (self.spawned and self.spawn != null) self.counters.mark(.spawned_ns, now());
    }

    /// Marks the bot as holding its view once every chunk of the view around where it stands is
    /// loaded, chunk by chunk: first wherever it stood, and again after the server moved it where
    /// its scenario starts. It cannot before it has had as many chunks as a view holds.
    fn checkView(self: *Bot) void {
        if (self.counters.get(.viewed_ns) != 0 and !self.view_pending) return;
        if (!self.spawned or self.counters.get(.chunks) < scenario.viewChunks()) return;
        const chunk_x: i32 = @intFromFloat(@floor(self.position[0] / 16));
        const chunk_z: i32 = @intFromFloat(@floor(self.position[2] / 16));
        var missing: u64 = 0;
        for (scenario.view_offsets) |offset| {
            if (self.loaded.contains(chunk_x + offset[0], chunk_z + offset[1])) continue;
            if (missing == 0) self.counters.set(.view_missing_at, @as(u64, @as(u8, @bitCast(offset[0]))) << 8 | @as(u8, @bitCast(offset[1])));
            missing += 1;
        }
        self.counters.set(.view_missing, missing);
        if (missing != 0) return;
        if (self.counters.get(.viewed_ns) == 0) self.counters.mark(.viewed_ns, now());
        if (!self.view_pending) return;
        self.view_pending = false;
        self.counters.mark(.placed_view_ns, now());
    }

    /// Tells the server where the bot is, with its look when `look` is set.
    pub fn move(self: *Bot, look: bool) !void {
        const Out = Protocol.play.toServer;
        var buffer: [64]u8 = undefined;
        var packet: Packet = .init(&buffer, if (look) Out.packetId(.move_player_pos_rot) else Out.packetId(.move_player_pos));
        for (self.position) |axis| packet.int(u64, @bitCast(axis));
        if (look) {
            packet.int(u32, @bitCast(self.yaw));
            packet.int(u32, @bitCast(self.pitch));
        }
        packet.int(u8, self.flags());
        try self.queue(packet.bytes());
        self.tell();
    }

    /// Keeps where the bot just told the server it is, for other bots to read.
    fn tell(self: *Bot) void {
        const told = self.told orelse return;
        for (told, self.position) |*axis, at| axis.store(@bitCast(at), .release);
    }

    /// Whether the bot is on the ground and walked into something, as its movement says.
    fn flags(self: *const Bot) u8 {
        return @as(u8, @intFromBool(self.on_ground)) | @as(u8, @intFromBool(self.collided)) << 1;
    }

    /// Tells the server where the bot looks, having not moved.
    pub fn face(self: *Bot) !void {
        var buffer: [16]u8 = undefined;
        var packet: Packet = .init(&buffer, Protocol.play.toServer.packetId(.move_player_rot));
        packet.int(u32, @bitCast(self.yaw));
        packet.int(u32, @bitCast(self.pitch));
        packet.int(u8, self.flags());
        try self.queue(packet.bytes());
    }

    /// Tells the server only whether the bot is on the ground, having neither moved nor turned.
    pub fn stand(self: *Bot) !void {
        var buffer: [8]u8 = undefined;
        var packet: Packet = .init(&buffer, Protocol.play.toServer.packetId(.move_player_status_only));
        packet.int(u8, self.flags());
        try self.queue(packet.bytes());
    }

    /// Swings the main hand at nothing, which a 26.3 client tells as a punch with no hand.
    pub fn swing(self: *Bot) !void {
        var buffer: [8]u8 = undefined;
        var packet: Packet = .init(&buffer, Protocol.play.toServer.packetId(.punch));
        try self.queue(packet.bytes());
    }

    /// Says a message in chat unsigned, as a client with no profile key does, acknowledging no
    /// message before it.
    pub fn chat(self: *Bot, message: []const u8) !void {
        var buffer: [128]u8 = undefined;
        var packet: Packet = .init(&buffer, Protocol.play.toServer.packetId(.chat));
        packet.string(message);
        var time: linux.timespec = undefined;
        _ = linux.clock_gettime(.REALTIME, &time);
        packet.int(i64, @as(i64, time.sec) * std.time.ms_per_s + @divTrunc(@as(i64, time.nsec), std.time.ns_per_ms));
        packet.int(u64, self.random.random().int(u64));
        packet.boolean(false);
        packet.varint(0);
        packet.raw(&.{ 0, 0, 0 });
        packet.int(u8, 0);
        try self.queue(packet.bytes());
    }

    /// A ping request, once a second, which vanilla answers as its network thread reads it rather
    /// than in a tick, so it times how quickly the server's network side responds.
    pub fn ping(self: *Bot) !void {
        if ((self.ticks + self.index) % 20 != 0) return;
        var buffer: [16]u8 = undefined;
        var packet: Packet = .init(&buffer, Protocol.play.toServer.packetId(.ping_request));
        packet.int(i64, @bitCast(now()));
        try self.queue(packet.bytes());
    }

    /// Places a stone block a little above its head, which the server tells every player in view of,
    /// and breaks it again once it is told, so every scenario times a change to the world each
    /// player sees. About once a second, at a random moment rather than on the bot's own tick, as
    /// a player's actions come at any moment of the server's tick: on the bot's tick, which keeps
    /// the same rate as the server's, every action would wait the same. The bot keeps its
    /// schedule whether or not it has seen its last blocks, so every server is given the same
    /// actions however fast it shows them. A block not shown within the patience counts as
    /// taking the patience. Where the bot knows of no cell it can place in, or has yet to confirm
    /// where it was put, it does nothing that time, which counts for nothing.
    pub fn act(self: *Bot, moment: u64, told: []const Told) !void {
        self.action_due_ns = moment + action_gap_ns + self.random.random().uintLessThan(u64, action_jitter_ns);
        var index: usize = 0;
        while (index < self.mark_count) {
            if (moment - self.marks[index].sent_ns < mark_patience_ns) {
                index += 1;
                continue;
            }
            self.action_latency.record(mark_patience_ns / std.time.ns_per_us);
            self.markDone(index);
        }
        // Not while a teleport is still to be confirmed, or before it said its world is loaded, as
        // servers ignore a player's clicks until then.
        if (self.unconfirmed != null) return;
        const cell = self.markCell(told) orelse return;
        assert(self.mark_count < self.marks.len);
        self.marks[self.mark_count] = .{ .at = cell, .sent_ns = moment };
        self.mark_count += 1;
        // Held again each time, as the item loop's player drops what it holds.
        try self.hold(item_stone);
        // Placed on the air it clicks, which a block takes the place of, or on top of it where
        // something is already there.
        try self.useOn(cell);
        self.marks[self.mark_count - 1].sent_ns = now();
    }

    /// A cell the bot can place a block in from where it stands, claimed for it, the first from
    /// its own place in the order of `mark_cells`, so bots that stand together, as at spawn, place
    /// apart: within reach of its eyes, inside the world, above the ground as the heightmaps it
    /// was sent have it, so air or a plant a block takes the place of, in a chunk it holds, clear
    /// of every other player's box, and with no other bot's block in it, over it or under it,
    /// which it would take for its own. None where it holds no such cell.
    fn markCell(self: *Bot, told: []const Told) ?[3]i32 {
        const ground = self.ground orelse return null;
        const feet: [3]i32 = .{ @intFromFloat(@floor(self.position[0])), @intFromFloat(@floor(self.position[1])), @intFromFloat(@floor(self.position[2])) };
        const eyes: [3]f64 = .{ self.position[0], self.position[1] + eye_height, self.position[2] };
        // The other players whose boxes reach up into the lowest cells it may place in, as a
        // player beside it standing two blocks higher does: the same height or a block higher,
        // none reach. Too many such players about it and it places nothing.
        var near: [mark_neighbours][3]f64 = undefined;
        var near_count: usize = 0;
        const lowest: f64 = @floatFromInt(feet[1] + mark_cells[0][1]);
        for (told, 0..) |*other, index| {
            if (index == self.index) continue;
            var at: [3]f64 = undefined;
            for (&at, other) |*axis, *value| axis.* = @bitCast(value.load(.acquire));
            if (!(at[1] + player_height + mark_clearance > lowest)) continue;
            if (@abs(at[0] - eyes[0]) > mark_reach + 1 or @abs(at[2] - eyes[2]) > mark_reach + 1 or @abs(at[1] - eyes[1]) > mark_reach + player_height) continue;
            if (near_count == near.len) return null;
            near[near_count] = at;
            near_count += 1;
        }
        const first = self.index % mark_cells.len;
        cells: for (0..mark_cells.len) |step| {
            const offset = mark_cells[(first + step) % mark_cells.len];
            const cell: [3]i32 = .{ feet[0] + offset[0], feet[1] + offset[1], feet[2] + offset[2] };
            if (cell[1] >= world_top) continue;
            var reach: f64 = 0;
            for (cell, eyes) |at, from| {
                const apart = @as(f64, @floatFromInt(at)) + 0.5 - from;
                reach += apart * apart;
            }
            if (reach > mark_reach * mark_reach) continue;
            // A chunk it does not hold yet comes with the block in it, which the bot does not read.
            if (!self.loaded.contains(cell[0] >> 4, cell[2] >> 4)) continue;
            const standing = ground.at(cell[0], cell[2]) orelse continue;
            if (@as(f64, @floatFromInt(cell[1])) < standing) continue;
            // Each player's box as it last told the server, grown by as far as it moves before the
            // server places the block.
            for (near[0..near_count]) |at| {
                const low: [3]f64 = .{ at[0] - player_half_width, at[1], at[2] - player_half_width };
                const high: [3]f64 = .{ at[0] + player_half_width, at[1] + player_height, at[2] + player_half_width };
                var touches = true;
                for (cell, low, high) |side, from, to| {
                    const begin: f64 = @floatFromInt(side);
                    if (begin >= to + mark_clearance or begin + 1 <= from - mark_clearance) touches = false;
                }
                if (touches) continue :cells;
            }
            if (!ground.claim(cell)) continue;
            return cell;
        }
        return null;
    }

    /// One of its blocks seen or given up on: it waits for it no more, and its cell is free for
    /// other bots.
    fn markDone(self: *Bot, index: usize) void {
        assert(index < self.mark_count);
        self.ground.?.release(self.marks[index].at);
        self.mark_count -= 1;
        self.marks[index] = self.marks[self.mark_count];
    }

    /// Whether the bot reads block changes whole: while it waits to see its own blocks, or the
    /// bench waits to see blocks set or fall.
    fn watchesBlocks(self: *const Bot, worker: *const Worker) bool {
        return self.mark_count != 0 or !worker.swarm.watches.done() or !worker.swarm.land.done();
    }

    /// What the bot was told of a block, which may be one it placed, on the air it clicked or on
    /// top of what was there. Seen past the patience it counts as the patience, as it would have
    /// had the bot given up on it first.
    fn sawBlock(self: *Bot, position: [3]i32, state: u32) !void {
        if (state >= Version.Registry.block_state_to_block.len or Version.Registry.block_state_to_block[state] != stone_block) return;
        for (self.marks[0..self.mark_count], 0..) |mark, index| {
            if (position[0] != mark.at[0] or position[2] != mark.at[2] or position[1] - mark.at[1] > 1 or position[1] < mark.at[1]) continue;
            self.action_latency.record(@min(now() - mark.sent_ns, mark_patience_ns) / std.time.ns_per_us);
            self.markDone(index);
            return self.breakBlock(position);
        }
    }

    /// Tells the watches, the land check and the bot itself what a block update or a section's block
    /// updates set.
    fn sawBlocks(self: *Bot, swarm: *Swarm, single: bool, reader: *Reader) !void {
        if (single) {
            const packed_position: i64 = @bitCast(try reader.int(u64));
            const position: [3]i32 = .{ @intCast(packed_position >> 38), @intCast(packed_position << 52 >> 52), @intCast(packed_position << 26 >> 38) };
            const state: u32 = @intCast(try reader.varint());
            swarm.watches.saw(position, state);
            swarm.land.saw(position, state);
            if (self.ground) |ground| if (ground.blocks) |blocks| blocks.set(position, state);
            return self.sawBlock(position, state);
        }
        const section: i64 = @bitCast(try reader.int(u64));
        const base: [3]i32 = .{ @intCast((section >> 42) * 16), @intCast((section << 44 >> 44) * 16), @intCast((section << 22 >> 42) * 16) };
        const count = try reader.varint();
        for (0..@intCast(count)) |_| {
            const entry = try reader.varlong();
            const position: [3]i32 = .{ base[0] + @as(i32, @intCast(entry >> 8 & 15)), base[1] + @as(i32, @intCast(entry & 15)), base[2] + @as(i32, @intCast(entry >> 4 & 15)) };
            const state: u32 = @intCast(entry >> 12);
            swarm.watches.saw(position, state);
            swarm.land.saw(position, state);
            if (self.ground) |ground| if (ground.blocks) |blocks| blocks.set(position, state);
            try self.sawBlock(position, state);
        }
    }

    pub fn endTick(self: *Bot) !void {
        var buffer: [8]u8 = undefined;
        var packet: Packet = .init(&buffer, Protocol.play.toServer.packetId(.client_tick_end));
        try self.queue(packet.bytes());
    }

    /// Starts creative flight, as a vanilla client does on a double jump.
    pub fn fly(self: *Bot) !void {
        if (self.flying) return;
        self.flying = true;
        self.on_ground = false;
        var buffer: [8]u8 = undefined;
        var packet: Packet = .init(&buffer, Protocol.play.toServer.packetId(.player_abilities));
        packet.int(i8, 2);
        try self.queue(packet.bytes());
    }

    /// Counts a tracer the bot picked up, and its lap if it came round the loop.
    fn pickedUp(self: *Bot, collected: i32) void {
        self.counters.add(.tracer_pickups, 1);
        const adds = self.item_adds orelse return;
        const added = (adds.fetchRemove(collected) orelse return).value;
        if (self.counters.get(.game_time) -| added.game_time < items.lap_ticks_least) return;
        self.counters.add(.laps, 1);
        self.counters.add(.lap_ns, now() -| added.ns);
    }

    /// Drops a new tracer while fewer than the loop keeps are in it, once the loop has items, and
    /// empties the inventory of those it picked up now and then, as a creative player may.
    pub fn tendTracers(self: *Bot) !void {
        if (self.counters.get(.items_seen) == 0) return;
        const drops = self.counters.get(.tracer_drops);
        const pickups = self.counters.get(.tracer_pickups);
        var buffer: [32]u8 = undefined;
        if (pickups - self.tracer_cleared >= 16) {
            self.tracer_cleared = pickups;
            for (9..45) |slot| {
                var packet: Packet = .init(&buffer, Protocol.play.toServer.packetId(.set_creative_mode_slot));
                packet.int(i16, @intCast(slot));
                packet.varint(0);
                try self.queue(packet.bytes());
            }
        }
        if (drops -| pickups >= items.tracers) return;
        var held: Packet = .init(&buffer, Protocol.play.toServer.packetId(.set_creative_mode_slot));
        held.int(i16, 36);
        held.varint(1);
        held.varint(item_tracer);
        held.varint(0);
        held.varint(0);
        try self.queue(held.bytes());
        // Drops what the hand holds, as the drop key does with control held: status 4 from 26.3,
        // which put changing the face a block breaks from at 1.
        var drop: Packet = .init(&buffer, Protocol.play.toServer.packetId(.player_action));
        drop.varint(4);
        drop.int(i64, 0);
        drop.int(i8, 0);
        drop.varint(0);
        try self.queue(drop.bytes());
        self.counters.add(.tracer_drops, 1);
    }

    /// Puts a stack of `item` in the first hotbar slot, the one a new player holds.
    pub fn stock(self: *Bot, item: i32) !void {
        if (self.stocked) return;
        self.stocked = true;
        try self.hold(item);
    }

    /// Puts a stack of `item` in the first hotbar slot, held or not before.
    fn hold(self: *Bot, item: i32) !void {
        var buffer: [32]u8 = undefined;
        var packet: Packet = .init(&buffer, Protocol.play.toServer.packetId(.set_creative_mode_slot));
        packet.int(i16, 36);
        packet.varint(64);
        packet.varint(item);
        packet.varint(0);
        packet.varint(0);
        try self.queue(packet.bytes());
    }

    /// Places the held block on the top face of the block at `below`.
    pub fn place(self: *Bot, below: [3]i32) !void {
        try self.useOn(below);
        self.counters.add(.edits, 1);
    }

    /// Uses the held block on the top face of the block at `below`.
    fn useOn(self: *Bot, below: [3]i32) !void {
        self.sequence += 1;
        var buffer: [64]u8 = undefined;
        var packet: Packet = .init(&buffer, Protocol.play.toServer.packetId(.use_item_on));
        packet.varint(0);
        packet.int(i64, blockPosition(below));
        packet.varint(1);
        packet.int(u32, @bitCast(@as(f32, 0.5)));
        packet.int(u32, @bitCast(@as(f32, 1)));
        packet.int(u32, @bitCast(@as(f32, 0.5)));
        packet.boolean(false);
        packet.boolean(false);
        packet.varint(self.sequence);
        try self.queue(packet.bytes());
    }

    /// Breaks the block at `at`, which a creative player does at the first hit.
    pub fn dig(self: *Bot, at: [3]i32) !void {
        try self.breakBlock(at);
        self.counters.add(.edits, 1);
    }

    fn breakBlock(self: *Bot, at: [3]i32) !void {
        self.sequence += 1;
        var buffer: [32]u8 = undefined;
        var packet: Packet = .init(&buffer, Protocol.play.toServer.packetId(.player_action));
        packet.varint(0);
        packet.int(i64, blockPosition(at));
        packet.int(i8, 1);
        packet.varint(self.sequence);
        try self.queue(packet.bytes());
    }
};

pub const Configuration = struct {
    port: u16,
    kind: scenario.Kind,
    /// The world the server runs, where spread lays its spots out differently on a tiled one.
    terrain: @import("server.zig").Terrain = .flat,
    /// Time between two bots starting to join.
    join_interval_ns: u64,
    /// How often each worker reads all its sockets, as `read_interval_ns` says.
    read_interval_ns: u64 = read_interval_ns,
    /// A file the first bot appends every frame it gets in play to, as a little endian length
    /// and the frame as it crossed the wire, for looking at what servers send.
    dump: ?linux.fd_t = null,
    /// The run's directory, in whose `failed-frames` a bot writes the frame it could not read,
    /// with what its input held, for telling a server that sent bad bytes from a bot that lost
    /// its place.
    failed_frames: ?linux.fd_t = null,
    /// What the bots' names start with, before their index: a swarm whose players must not be
    /// taken for an earlier one's, which a server keeps where they left, names them apart.
    name: []const u8 = "bot",
};

/// A frame a bot read: its packet id, its length on the wire and decoded.
const Recent = struct { id: i32, wire: u32, decoded: u32 };

/// The bots of one thread and the scratch they share. A pass does each kind of work for all of
/// them at once: their completions, their tick, their actions, then the receive, send and connect
/// each needs, submitted together with one system call that also waits for the next completion.
const Worker = struct {
    swarm: *Swarm,
    first: usize,
    last: usize,
    decoded: []u8,
    /// Input for the one bot at a time whose frame is larger than its own.
    overflow: []u8,
    overflow_owner: ?u32 = null,
    /// Where bots decrypt what they read of a frame.
    plain: []u8,
    /// Where bots inflate the start of a chunk they read on into, and of any packet.
    ground_start: [ground_peek]u8 = undefined,
    /// The starts of packets the worker's bots inflated lately, which the server sent to many.
    recent: inflate.Recent = .{},
    workspace: java.Wire.Workspace,
    /// Made on the worker's own thread as it starts, with room for `ring_entries`.
    ring: linux.IoUring = undefined,
    ring_entries: u16,
    completions: []linux.io_uring_cqe,
    /// When the earliest timeout armed in the ring fires, or never.
    alarm: u64 = std.math.maxInt(u64),
    alarm_time: linux.kernel_timespec = undefined,
    /// When the worker next reads every socket.
    next_read: u64 = 0,
    /// When each bot next acts, or never: set by the first pass that looks at every bot once it
    /// plays, then by each action. Apart from the bots, so a pass reads little more than it.
    due: []u64,
    /// Bots to look at before the next pass that looks at every one: to send for, or read again.
    list: []usize,
    listed: usize = 0,
    /// Bots to send for together, whose output is encrypted side by side.
    sends: [java.Cipher.stream_lanes]usize = undefined,
    sends_count: usize = 0,
    thread: ?std.Thread = null,
    /// What the server sent its bots before play, and in play by packet id: as it crossed the
    /// wire, compressed, and as decoded. The worker's own rather than each bot's, as only totals
    /// are reported, so they stay in its cache. Read after the swarm stops.
    setup: Traffic = .{},
    play: [256]Traffic = @splat(.{}),

    const Request = enum(u2) { receive, send, connect, alarm };

    fn tag(index: u64, request: Request) u64 {
        return index << 2 | @backingInt(request);
    }

    fn run(self: *Worker) void {
        const swarm = self.swarm;
        // A ring only this thread uses, which then runs the kernel's side of its completions only
        // as the worker waits on it, rather than interrupting the worker as data arrives. Kernels
        // older than 6.1 have neither, and get a plain ring.
        self.ring = linux.IoUring.init(self.ring_entries, linux.IORING_SETUP_SINGLE_ISSUER | linux.IORING_SETUP_DEFER_TASKRUN) catch |deferred| plain: {
            std.log.warn("bots run a plain ring, as the kernel refused one of their own: {s}", .{@errorName(deferred)});
            break :plain linux.IoUring.init(self.ring_entries, 0);
        } catch |err| {
            for (swarm.bots[self.first..self.last]) |*bot| bot.fail(err, "could not set up its worker's ring");
            return;
        };
        defer self.ring.deinit();
        var next_tick = swarm.started_ns;
        var next_join: u64 = std.math.maxInt(u64);
        var seen: u64 = 0;
        var tick: u64 = 0;
        while (!swarm.stopping.load(.acquire)) {
            const moment = now();
            const reading = moment >= self.next_read;
            if (reading) {
                self.next_read += swarm.config.read_interval_ns;
                // A worker that fell behind reads from now on rather than bursting the reads it missed.
                if (self.next_read <= moment) self.next_read = moment + swarm.config.read_interval_ns;
            }
            const revision = swarm.revision.load(.acquire);
            if (revision != seen or moment >= next_join) {
                seen = revision;
                next_join = self.admit(moment);
            }
            const ticking = moment >= next_tick;
            if (ticking) {
                for (swarm.bots[self.first..self.last]) |*bot| {
                    if (bot.phase.load(.monotonic) != .play or !bot.spawned) continue;
                    bot.ping() catch |err| bot.fail(err, "ping failed");
                    scenario.step(swarm.config, bot, swarm.bots.len) catch |err| bot.fail(err, "scenario step failed");
                    bot.ticks += 1;
                }
                tick += 1;
                next_tick += tick_ns;
                // A worker that fell far behind starts over instead of bursting the ticks it missed.
                if (next_tick + std.time.ns_per_s < moment) next_tick = moment + tick_ns;
            }

            // Most passes are for one bot's action, or for what a few received. Only those that
            // read or tick look at every bot.
            const every = reading or ticking;
            // A bot with an action due keeps it until then, when the bot is looked at, so only
            // those with none are: those yet to play, or which stopped.
            if (every) for (swarm.bots[self.first..self.last], self.due) |*bot, *due| {
                if (due.* != std.math.maxInt(u64)) continue;
                if (bot.phase.load(.monotonic) == .play and bot.spawned and swarm.config.kind.acts(bot.index)) due.* = bot.action_due_ns;
            };
            var next_action: u64 = std.math.maxInt(u64);
            for (self.due) |due| next_action = @min(next_action, due);
            if (moment >= next_action) {
                next_action = std.math.maxInt(u64);
                for (self.due, self.first..) |*due, index| {
                    if (moment >= due.*) {
                        const bot = &swarm.bots[index];
                        if (bot.phase.load(.monotonic) == .play) {
                            bot.act(moment, swarm.told) catch |err| bot.fail(err, "action failed");
                            due.* = bot.action_due_ns;
                            self.look(bot);
                        } else due.* = std.math.maxInt(u64);
                    }
                    next_action = @min(next_action, due.*);
                }
            }

            const listed = self.listed;
            for (self.list[0..listed]) |index| swarm.bots[index].listed = false;
            self.listed = 0;
            if (every) {
                for (self.first..self.last) |index| self.serve(index, reading);
            } else {
                // A bot looked at lists itself again no further than where it was.
                for (0..listed) |position| self.serve(self.list[position], false);
            }
            self.send();

            // The ring wakes the worker at the next tick, join, action or read, unless an earlier
            // timeout already will.
            const wake = @min(next_tick, next_join, next_action, self.next_read);
            if (wake < self.alarm) {
                self.alarm_time = .{ .sec = @intCast(wake / std.time.ns_per_s), .nsec = @intCast(wake % std.time.ns_per_s) };
                if (self.ring.timeout(tag(wake, .alarm), &self.alarm_time, 0, linux.IORING_TIMEOUT_ABS)) |_| {
                    self.alarm = wake;
                } else |_| {}
            }
            _ = self.ring.submit_and_wait(1) catch continue;
            const count = self.ring.copy_cqes(self.completions, 0) catch continue;
            for (self.completions[0..count]) |completion| self.complete(completion);
        }
        for (swarm.bots[self.first..self.last]) |*bot| bot.close();
    }

    /// Closes the connections of bots the bench let go, as a client leaving does, and opens those
    /// of bots due to join. Returns when the next one is.
    fn admit(self: *Worker, moment: u64) u64 {
        const swarm = self.swarm;
        var next_join: u64 = std.math.maxInt(u64);
        for (swarm.bots[self.first..self.last], self.first..) |*bot, index| {
            if (bot.leave.load(.acquire)) {
                const phase = bot.phase.load(.monotonic);
                if (phase == .left or phase == .failed) continue;
                bot.close();
                bot.phase.store(.left, .release);
                continue;
            }
            if (bot.phase.load(.monotonic) != .waiting or bot.fd >= 0) continue;
            const due = bot.due_ns.load(.acquire);
            if (due == std.math.maxInt(u64)) continue;
            if (moment < due) {
                next_join = @min(next_join, due);
                continue;
            }
            bot.open() catch |err| {
                bot.fail(err, "could not open a socket");
                continue;
            };
            _ = self.ring.connect(tag(index, .connect), bot.fd, @ptrCast(&swarm.address), @sizeOf(linux.sockaddr.in)) catch |err| {
                bot.fail(err, "could not connect");
                continue;
            };
            bot.connect_pending = true;
        }
        return next_join;
    }

    /// Has the next pass look at the bot, whether or not it looks at every one.
    fn look(self: *Worker, bot: *Bot) void {
        if (bot.listed) return;
        bot.listed = true;
        self.list[self.listed] = bot.index;
        self.listed += 1;
    }

    /// Puts what the bot needs into the ring: a receive if it is to read, and a send if it has
    /// something to, with those of others.
    fn serve(self: *Worker, index: usize, reading: bool) void {
        const bot = &self.swarm.bots[index];
        if (bot.fd < 0) {
            // A bot that failed gives the overflow back.
            if (self.overflow_owner == bot.index) self.overflow_owner = null;
            return;
        }
        if (bot.connect_pending) return;
        // What piled up since the last read, at once, without waiting for more: nothing in the
        // ring waits on a socket, so data arriving wakes no one.
        if (!bot.receive_pending and (reading or bot.read_again)) receive: {
            const span = bot.receiveSpan(self) orelse {
                self.look(bot);
                break :receive;
            };
            _ = self.ring.recv(tag(index, .receive), bot.fd, .{ .buffer = span }, linux.MSG.DONTWAIT) catch |err| return bot.fail(err, "could not receive");
            bot.receive_pending = true;
            bot.receive_room = span.len;
            bot.read_again = false;
        }
        if (bot.send_pending == 0 and bot.queued > 0) {
            self.sends[self.sends_count] = index;
            self.sends_count += 1;
            if (self.sends_count == self.sends.len) self.send();
        }
    }

    /// Sends what the bots gathered queued, encrypted.
    fn send(self: *Worker) void {
        var streams: [java.Cipher.stream_lanes]java.Cipher.Stream = undefined;
        var count: usize = 0;
        for (self.sends[0..self.sends_count]) |index| {
            const bot = &self.swarm.bots[index];
            if (bot.sending) |*cipher| if (bot.sealed < bot.queued) {
                streams[count] = .{ .cipher = cipher, .bytes = bot.output[bot.sealed..bot.queued] };
                count += 1;
            };
            bot.sealed = bot.queued;
        }
        java.Cipher.encryptStreams(streams[0..count]);
        for (self.sends[0..self.sends_count]) |index| {
            const bot = &self.swarm.bots[index];
            if (self.ring.send(tag(index, .send), bot.fd, bot.output[0..bot.queued], 0)) |_| {
                bot.send_pending = bot.queued;
            } else |err| bot.fail(err, "could not send");
        }
        self.sends_count = 0;
    }

    fn complete(self: *Worker, completion: linux.io_uring_cqe) void {
        const request: Request = @fromBackingInt(@intCast(completion.user_data & 3));
        const index = completion.user_data >> 2;
        if (request == .alarm) {
            if (index == self.alarm) self.alarm = std.math.maxInt(u64);
            return;
        }
        const bot = &self.swarm.bots[index];
        switch (request) {
            .connect => bot.connect_pending = false,
            .receive => bot.receive_pending = false,
            .send => {},
            .alarm => unreachable,
        }
        defer if (bot.read_again or (bot.queued > 0 and bot.send_pending == 0)) self.look(bot);
        // A bot that failed shut its socket, which ends what it had in the ring.
        if (bot.fd < 0) {
            if (request == .send) bot.send_pending = 0;
            return;
        }
        const result = completion.res;
        switch (request) {
            .connect => {
                if (result < 0) return bot.fail(error.ConnectFailed, "could not connect");
                bot.connected(self.swarm.address, scenario.view_distance) catch |err| bot.fail(err, "could not log in");
            },
            .receive => {
                // Nothing arrived since the last read.
                if (result == -@as(i32, @backingInt(linux.E.AGAIN))) return;
                if (result < 0) return bot.fail(error.ReadFailed, "receive failed");
                if (result == 0) return bot.fail(error.ConnectionClosed, @errorName(error.ConnectionClosed));
                // A read that filled its room may have left more, which it reads at once.
                bot.read_again = @as(usize, @intCast(result)) == bot.receive_room;
                bot.last_read_ns = now();
                bot.counters.add(.bytes_in, @intCast(result));
                bot.received(self, @intCast(result)) catch |err| bot.fail(err, @errorName(err));
            },
            .send => {
                if (result < 0) return bot.fail(error.WriteFailed, "write failed");
                bot.last_sent_ns = now();
                bot.wrote(@intCast(result));
            },
            .alarm => unreachable,
        }
    }
};

/// Blocks the bench waits to see set, by what the bots are told: a fill counts as done once a bot
/// saw each of its corners become its block, which every server tells the players in view. A
/// corner a later fill covers waits for the later block. A corner that already holds the block,
/// as far as the bench knows, counts as seen, as a block set to itself changes nothing a server
/// sends: air before any fill, or what the batch or the last batch set there.
pub const Watches = struct {
    /// Fills one build waits for, the largest of the farm, the item loop and the TNT box.
    pub const most_fills: usize = @max(farm.most_fills, items.loop_fills.len, tnt.box_fills);
    const Box = struct { from: [3]i32, to: [3]i32, block: u16 };
    const Watch = struct { position: [3]i32, block: u16, corner: bool, seen: std.atomic.Value(bool) = .init(false) };
    const Known = struct { position: [3]i32, block: u16 };

    boxes: [most_fills]Box = undefined,
    box_count: usize = 0,
    /// Two corners a fill, and the places the last batch's bots saw set that a fill changes.
    watches: [4 * most_fills]Watch = undefined,
    /// Watches the bots look at, published after each is written.
    count: std.atomic.Value(usize) = .init(0),
    unseen: std.atomic.Value(usize) = .init(0),
    /// The last batch's corners its bots saw set, and to what: a batch built again over it, as a
    /// TNT box is each step, sets some of them to what they hold, which changes nothing a server
    /// sends.
    known: [2 * most_fills]Known = undefined,
    known_count: usize = 0,

    /// Starts a batch of fills, keeping what the last one's bots saw set at its corners.
    pub fn clear(self: *Watches) void {
        var kept: usize = 0;
        for (self.watches[0..self.count.load(.acquire)]) |*each| {
            if (!each.corner or !each.seen.load(.acquire)) continue;
            self.known[kept] = .{ .position = each.position, .block = each.block };
            kept += 1;
        }
        self.known_count = kept;
        self.count.store(0, .release);
        self.unseen.store(0, .release);
        self.box_count = 0;
    }

    /// Waits for a fill of `from` to `to` with `name`, a block or a state of it, after the
    /// batch's fills before it: for its corners, and for any place inside it the last batch's
    /// bots saw set to another block. A corner that already holds the block, as the batch's
    /// fills before it or the last batch's bots saw, counts as seen, as the server sends nothing
    /// for it, and an air corner where nothing is known is not watched, as air before any fill.
    pub fn fill(self: *Watches, from: [3]i32, to: [3]i32, name: []const u8) !void {
        const block = try blockNamed(name);
        const air = blockNamed("minecraft:air") catch unreachable;
        const box: Box = .{ .from = .{ @min(from[0], to[0]), @min(from[1], to[1]), @min(from[2], to[2]) }, .to = .{ @max(from[0], to[0]), @max(from[1], to[1]), @max(from[2], to[2]) }, .block = block };
        // Watches it covers wait for it now, which it changes, air or not.
        const count = self.count.load(.acquire);
        for (self.watches[0..count]) |*each| if (inside(box, each.position)) {
            each.block = block;
            if (each.seen.swap(false, .acq_rel)) _ = self.unseen.fetchAdd(1, .release);
        };
        for ([_][3]i32{ box.from, box.to }) |corner| {
            if (self.watching(corner)) continue;
            // Air where nothing is known is air already, and no watch is needed.
            const holds = self.expected(corner) orelse if (block == air) continue else air;
            try self.add(corner, block, true, holds == block);
        }
        for (self.known[0..self.known_count]) |known| {
            if (!inside(box, known.position) or self.watching(known.position)) continue;
            if ((self.expected(known.position) orelse air) != block) try self.add(known.position, block, false, false);
        }
        if (self.box_count == self.boxes.len) return error.TooManyWatches;
        self.boxes[self.box_count] = box;
        self.box_count += 1;
    }

    fn add(self: *Watches, position: [3]i32, block: u16, corner: bool, seen: bool) !void {
        const index = self.count.load(.acquire);
        if (index == self.watches.len) return error.TooManyWatches;
        self.watches[index] = .{ .position = position, .block = block, .corner = corner, .seen = .init(seen) };
        if (!seen) _ = self.unseen.fetchAdd(1, .release);
        self.count.store(index + 1, .release);
    }

    /// What a place holds before the fill being added, as far as the bench knows: the last of the
    /// batch's fills that covers it, else what the last batch's bots saw set there.
    fn expected(self: *const Watches, position: [3]i32) ?u16 {
        var at = self.box_count;
        while (at > 0) {
            at -= 1;
            if (inside(self.boxes[at], position)) return self.boxes[at].block;
        }
        for (self.known[0..self.known_count]) |known| if (std.meta.eql(known.position, position)) return known.block;
        return null;
    }

    pub fn done(self: *const Watches) bool {
        return self.unseen.load(.acquire) == 0;
    }

    /// What a bot was told: the block at `position` is now `state`.
    pub fn saw(self: *Watches, position: [3]i32, state: u32) void {
        const blocks = Version.Registry.block_state_to_block;
        // Once every block was seen, as it is all of a run after the bench set them, there is
        // nothing to look for, and every bot is told of every block change.
        if (state >= blocks.len or self.done()) return;
        for (self.watches[0..self.count.load(.acquire)]) |*each| {
            if (!std.meta.eql(each.position, position) or each.block != blocks[state]) continue;
            if (!each.seen.swap(true, .acq_rel)) _ = self.unseen.fetchSub(1, .release);
        }
    }

    fn watching(self: *const Watches, position: [3]i32) bool {
        for (self.watches[0..self.count.load(.acquire)]) |*each| if (std.meta.eql(each.position, position)) return true;
        return false;
    }

    fn inside(box: Box, position: [3]i32) bool {
        for (0..3) |axis| if (position[axis] < box.from[axis] or position[axis] > box.to[axis]) return false;
        return true;
    }

    /// The block a fill names, by a state of it or by the block, as /fill takes either.
    fn blockNamed(name: []const u8) !u16 {
        const registry = Version.Registry;
        const bare = name[0 .. std.mem.indexOfScalar(u8, name, '[') orelse name.len];
        for (registry.block_state_names, 0..) |each, state| {
            const each_bare = each[0 .. std.mem.indexOfScalar(u8, each, '[') orelse each.len];
            if (std.mem.eql(u8, each_bare, bare)) return registry.block_state_to_block[state];
        }
        return error.UnknownBlock;
    }
};

test "a fill is seen by its corners, the later fill's block where it covers one" {
    var watches: Watches = .{};
    try watches.fill(.{ 0, 0, 0 }, .{ 4, 0, 4 }, "minecraft:glass");
    try watches.fill(.{ 4, 0, 4 }, .{ 4, 0, 4 }, "minecraft:air");
    try watches.fill(.{ 10, 0, 10 }, .{ 12, 0, 12 }, "minecraft:air");
    try std.testing.expectEqual(@as(usize, 2), watches.count.load(.acquire));
    const glass: u32 = @intCast(Version.Registry.blockStateId("minecraft:glass").?);
    const air: u32 = @intCast(Version.Registry.blockStateId("minecraft:air").?);
    watches.saw(.{ 0, 0, 0 }, glass);
    watches.saw(.{ 4, 0, 4 }, glass);
    try std.testing.expect(!watches.done());
    watches.saw(.{ 4, 0, 4 }, air);
    try std.testing.expect(watches.done());
}

test "a box built again over itself waits for what its fills change, not for what they leave" {
    var watches: Watches = .{};
    const obsidian: u32 = @intCast(Version.Registry.blockStateId("minecraft:obsidian").?);
    const water: u32 = @intCast(Version.Registry.blockStateId("minecraft:water[level=0]").?);
    for (0..2) |_| {
        watches.clear();
        try watches.fill(.{ 0, 0, 0 }, .{ 10, 10, 10 }, "minecraft:obsidian");
        // The walls hold obsidian already the second time, but the water inside becomes it.
        try std.testing.expect(!watches.done());
        watches.saw(.{ 0, 0, 0 }, obsidian);
        watches.saw(.{ 10, 10, 10 }, obsidian);
        watches.saw(.{ 1, 1, 1 }, obsidian);
        watches.saw(.{ 9, 9, 9 }, obsidian);
        try std.testing.expect(watches.done());
        try watches.fill(.{ 1, 1, 1 }, .{ 9, 9, 9 }, "minecraft:water");
        try std.testing.expect(!watches.done());
        watches.saw(.{ 1, 1, 1 }, water);
        watches.saw(.{ 9, 9, 9 }, water);
        try std.testing.expect(watches.done());
    }
}

pub const Swarm = struct {
    allocator: std.mem.Allocator,
    config: Configuration,
    address: linux.sockaddr.in,
    bots: []Bot,
    /// Each bot's `told`, by index.
    told: []Told,
    workers: []Worker,
    started_ns: u64 = 0,
    stopping: std.atomic.Value(bool) = .init(false),
    /// Counts the times the bench let bots join or leave, for workers to tell when it did.
    revision: std.atomic.Value(u64) = .init(0),
    /// Bots allowed to join, the first ones by index.
    admitted: usize = 0,
    /// The first of the bots still meant to play: those before it were let go.
    from: usize = 0,
    /// The ground bots walk on and place their blocks above, which they share: none for the
    /// warp's, which place none.
    ground: ?*Ground = null,
    /// Blocks the bench waits for the bots to see set.
    watches: Watches = .{},
    /// Sand the bench waits for the bots to see fall, where it checks that land ticks.
    land: Land = .{},

    pub fn init(allocator: std.mem.Allocator, config: Configuration, bots: usize, threads: usize) !*Swarm {
        assert(bots > 0 and threads > 0);
        // Before any worker reads it.
        if (config.kind == .warp) cane_block = Version.Registry.block_state_to_block[@intCast(Version.Registry.blockStateId("minecraft:sugar_cane[age=0]").?)];
        const self = try allocator.create(Swarm);
        const workers = @min(threads, bots);
        self.* = .{
            .allocator = allocator,
            .config = config,
            .address = .{ .port = std.mem.nativeToBig(u16, config.port), .addr = std.mem.nativeToBig(u32, 0x7f000001) },
            .bots = try allocator.alloc(Bot, bots),
            .told = try allocator.alloc(Told, bots),
            .workers = try allocator.alloc(Worker, workers),
            .ground = if (config.kind != .warp) ground: {
                const ground = try allocator.create(Ground);
                ground.* = .{};
                if (scenario.standsOnGround(config.kind)) ground.blocks = try Blocks.create(allocator, ground);
                ground.collide = config.kind == .wander;
                break :ground ground;
            } else null,
        };
        for (self.bots, self.told, 0..) |*bot, *told, index| {
            told.* = told_nowhere;
            bot.* = .{
                .index = @intCast(index),
                .input = try allocator.alloc(u8, cfb8.lead + input_capacity + cfb8.slack),
                .output = try allocator.alloc(u8, output_capacity),
                .random = .init(0x5eed_0000 + index),
                .ground = self.ground,
                .told = told,
            };
            if (config.kind == .@"item-loop") {
                const adds = try allocator.create(std.AutoHashMapUnmanaged(i32, Added));
                adds.* = .empty;
                bot.item_adds = adds;
            }
            bot.name_len = @intCast((try std.fmt.bufPrint(&bot.name, "{s}_{d}", .{ config.name, index })).len);
        }
        for (self.workers, 0..) |*worker, index| {
            const first = bots * index / workers;
            const last = bots * (index + 1) / workers;
            worker.* = .{
                .swarm = self,
                .first = first,
                .last = last,
                .decoded = try allocator.alloc(u8, decoded_maximum),
                .overflow = try allocator.alloc(u8, overflow_capacity),
                .plain = try allocator.alloc(u8, overflow_capacity),
                .workspace = try java.Wire.Workspace.init(allocator),
                // Room for each bot's receive, send and connect, and the timeouts in between.
                .ring_entries = try std.math.ceilPowerOfTwo(u16, @intCast(3 * (last - first) + 16)),
                .due = try allocator.alloc(u64, last - first),
                .list = try allocator.alloc(usize, last - first),
                .completions = try allocator.alloc(linux.io_uring_cqe, 6 * (last - first) + 32),
            };
            @memset(worker.due, std.math.maxInt(u64));
        }
        return self;
    }

    /// Starts the workers with no bot admitted yet.
    pub fn start(self: *Swarm) !void {
        self.started_ns = now();
        for (self.workers) |*worker| worker.thread = try std.Thread.spawn(.{}, Worker.run, .{worker});
    }

    /// Lets the first `count` bots join, the newly admitted ones a join interval apart from now.
    pub fn admit(self: *Swarm, players: usize) void {
        assert(players >= self.admitted and players <= self.bots.len);
        const moment = now();
        for (self.bots[self.admitted..players], 0..) |*each, order| {
            const due = moment + order * self.config.join_interval_ns;
            each.counters.set(.admitted_ns, due);
            each.due_ns.store(due, .release);
        }
        _ = self.revision.fetchAdd(1, .release);
        self.admitted = players;
    }

    /// Has every bot admitted so far leave, so the next admitted play on their own.
    pub fn release(self: *Swarm) void {
        for (self.bots[self.from..self.admitted]) |*each| each.leave.store(true, .release);
        _ = self.revision.fetchAdd(1, .release);
        self.from = self.admitted;
    }

    /// The admitted bots still meant to play.
    pub fn joining(self: *Swarm) []Bot {
        return self.bots[self.from..self.admitted];
    }

    /// Every bot's round trips of one kind added up.
    pub fn latency(self: *const Swarm, comptime kind: enum { ping, action }) [Latency.buckets]u64 {
        var sum: [Latency.buckets]u64 = @splat(0);
        for (self.bots) |*each| {
            const counts = switch (kind) {
                .ping => &each.latency.counts,
                .action => &each.action_latency.counts,
            };
            for (&sum, counts) |*summed, *value| summed.* += value.load(.monotonic);
        }
        return sum;
    }

    pub fn stop(self: *Swarm) void {
        self.stopping.store(true, .release);
        for (self.workers) |*worker| if (worker.thread) |thread| thread.join();
    }

    pub fn total(self: *const Swarm, counter: Counter) u64 {
        var sum: u64 = 0;
        for (self.bots) |*bot| sum += bot.counters.get(counter);
        return sum;
    }

    pub fn count(self: *const Swarm, phase: Phase) usize {
        var sum: usize = 0;
        for (self.bots) |*bot| sum += @intFromBool(bot.phase.load(.monotonic) == phase);
        return sum;
    }

    /// Bots for which a moment has passed.
    pub fn reached(self: *const Swarm, counter: Counter) usize {
        var sum: usize = 0;
        for (self.bots) |*bot| sum += @intFromBool(bot.counters.get(counter) != 0);
        return sum;
    }

    /// The newest world age any bot was told, and when.
    pub fn gameTime(self: *const Swarm) struct { u64, u64 } {
        var best: struct { u64, u64 } = .{ 0, 0 };
        for (self.bots) |*bot| {
            const at = bot.counters.get(.game_time_ns);
            if (at > best[1]) best = .{ bot.counters.get(.game_time), at };
        }
        return best;
    }
};

/// Asks a server for its status, which every server answers only once it is ready for players.
pub fn probe(port: u16) bool {
    const socket = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(socket) != .SUCCESS) return false;
    const fd: linux.fd_t = @intCast(socket);
    defer _ = linux.close(fd);
    const timeout: linux.timeval = .{ .sec = 2, .usec = 0 };
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.RCVTIMEO, std.mem.asBytes(&timeout), @sizeOf(linux.timeval));
    const address: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    if (linux.errno(linux.connect(fd, &address, @sizeOf(linux.sockaddr.in))) != .SUCCESS) return false;
    var buffer: [64]u8 = undefined;
    var frames: [80]u8 = undefined;
    var packet: Packet = .init(&buffer, 0);
    packet.varint(protocol_number);
    packet.string("localhost");
    packet.int(u16, port);
    packet.varint(1);
    var length = putVarint(&frames, @intCast(packet.bytes().len));
    @memcpy(frames[length..][0..packet.bytes().len], packet.bytes());
    length += packet.bytes().len;
    // An empty status request.
    frames[length] = 1;
    frames[length + 1] = 0;
    length += 2;
    if (linux.errno(linux.write(fd, &frames, length)) != .SUCCESS) return false;
    var answer: [16]u8 = undefined;
    const result = linux.read(fd, &answer, answer.len);
    return linux.errno(result) == .SUCCESS and result > 2;
}

/// The id a server in offline mode gives a name: a version 3 UUID of "OfflinePlayer:" and it.
fn blockPosition(at: [3]i32) i64 {
    const x: u64 = @as(u26, @truncate(@as(u32, @bitCast(at[0]))));
    const z: u64 = @as(u26, @truncate(@as(u32, @bitCast(at[2]))));
    const y: u64 = @as(u12, @truncate(@as(u32, @bitCast(at[1]))));
    return @bitCast((x << 38) | (z << 12) | y);
}

pub fn now() u64 {
    var time: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &time);
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}

/// The largest RSA modulus a server may use, in bytes. Vanilla's is 1024 bits.
const rsa_bytes_maximum = 512;

/// Encrypts `message` with the RSA public key a server sent, as SubjectPublicKeyInfo, padded as
/// PKCS #1 v1.5 says, which every server decrypts with.
fn rsaEncrypt(random: std.Random, key: []const u8, message: []const u8, output: *[rsa_bytes_maximum]u8) ![]const u8 {
    const der = std.crypto.Certificate.der;
    const rsa = std.crypto.Certificate.rsa;
    const info = try der.Element.parse(key, 0);
    if (info.identifier.tag != .sequence) return error.InvalidPublicKey;
    const algorithm = try der.Element.parse(key, info.slice.start);
    const bits = try der.Element.parse(key, algorithm.slice.end);
    if (bits.identifier.tag != .bitstring or bits.slice.end - bits.slice.start < 2 or key[bits.slice.start] != 0) return error.InvalidPublicKey;
    const parts = try rsa.PublicKey.parseDer(key[bits.slice.start + 1 .. bits.slice.end]);
    const public = try rsa.PublicKey.fromBytes(parts.exponent, parts.modulus);
    const length = parts.modulus.len;
    if (length > rsa_bytes_maximum or message.len + 11 > length) return error.InvalidPublicKey;
    // 00 02, random nonzero padding, 00, the message.
    var block: [rsa_bytes_maximum]u8 = undefined;
    block[0] = 0;
    block[1] = 2;
    const padding = block[2 .. length - message.len - 1];
    for (padding) |*byte| byte.* = random.intRangeAtMost(u8, 1, 255);
    block[length - message.len - 1] = 0;
    @memcpy(block[length - message.len .. length], message);
    const Fe = @FieldType(rsa.PublicKey, "n").Fe;
    const value = try Fe.fromBytes(public.n, block[0..length], .big);
    const result = try public.n.powPublic(value, public.e);
    try result.toBytes(output[0..length], .big);
    return output[0..length];
}

/// A packet being written: its id, then fields in protocol encoding.
const Packet = struct {
    buffer: []u8,
    length: usize = 0,

    fn init(buffer: []u8, id: i32) Packet {
        var packet: Packet = .{ .buffer = buffer };
        packet.varint(id);
        return packet;
    }

    fn bytes(self: *const Packet) []const u8 {
        return self.buffer[0..self.length];
    }

    fn varint(self: *Packet, value: i32) void {
        self.length += putVarint(self.buffer[self.length..], @bitCast(value));
    }

    fn int(self: *Packet, comptime T: type, value: T) void {
        std.mem.writeInt(T, self.buffer[self.length..][0..@sizeOf(T)], value, .big);
        self.length += @sizeOf(T);
    }

    fn boolean(self: *Packet, value: bool) void {
        self.int(u8, @intFromBool(value));
    }

    fn string(self: *Packet, value: []const u8) void {
        self.varint(@intCast(value.len));
        self.raw(value);
    }

    fn raw(self: *Packet, value: []const u8) void {
        @memcpy(self.buffer[self.length..][0..value.len], value);
        self.length += value.len;
    }
};

const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    fn take(self: *Reader, length: usize) ![]const u8 {
        if (self.bytes.len - self.at < length) return error.Truncated;
        defer self.at += length;
        return self.bytes[self.at..][0..length];
    }

    fn int(self: *Reader, comptime T: type) !T {
        return std.mem.readInt(T, (try self.take(@sizeOf(T)))[0..@sizeOf(T)], .big);
    }

    fn varint(self: *Reader) !i32 {
        const value, const length = readVarint(self.bytes[self.at..]) catch return error.Truncated;
        self.at += length;
        return value;
    }

    fn varlong(self: *Reader) !u64 {
        var value: u64 = 0;
        for (0..10) |index| {
            const byte = (try self.take(1))[0];
            value |= @as(u64, byte & 0x7f) << @intCast(7 * index);
            if (byte & 0x80 == 0) return value;
        }
        return error.InvalidVarlong;
    }

    fn string(self: *Reader) ![]const u8 {
        const length = try self.varint();
        if (length < 0) return error.InvalidString;
        return self.take(@intCast(length));
    }

    fn rest(self: *Reader) []const u8 {
        defer self.at = self.bytes.len;
        return self.bytes[self.at..];
    }
};

fn putVarint(buffer: []u8, value: u32) usize {
    var rest = value;
    var length: usize = 0;
    while (rest >= 0x80) : (length += 1) {
        buffer[length] = @as(u8, @truncate(rest)) | 0x80;
        rest >>= 7;
    }
    buffer[length] = @intCast(rest);
    return length + 1;
}

fn readVarint(bytes: []const u8) !struct { i32, usize } {
    var value: u32 = 0;
    for (0..5) |index| {
        if (index == bytes.len) return error.Incomplete;
        const byte = bytes[index];
        value |= @as(u32, byte & 0x7f) << @intCast(7 * index);
        if (byte & 0x80 == 0) return .{ @bitCast(value), index + 1 };
    }
    return error.InvalidVarint;
}

/// The most of a packet the bots decode when they read only its start: its id and, for a chunk,
/// the position after it.
const peek_maximum = 16;

/// The most of a chunk the bots decode in `wander` to read its heightmaps, after its position:
/// vanilla's three take about 900 bytes, and every kind there is 1,800.
const ground_peek = 2048;

/// How much of a frame a bot decrypts to read a packet's start: the compressed length of its
/// packet, and as much of the packet as `peek_maximum` takes.
const start_bytes = 5 + peek_maximum;

test "frames read the same whole, however they arrive and however little of each is decrypted" {
    const In = Protocol.play.toClient;
    const allocator = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(2);
    const random = prng.random();
    // What a server sends: packets only counted, keep alives answered, and chunks, some larger
    // than the input holds.
    var message: std.ArrayList(u8) = .empty;
    defer message.deinit(allocator);
    var moves: u64 = 0;
    var alives: u64 = 0;
    var chunks: u64 = 0;
    for (0..3000) |index| {
        var body: [9000]u8 = undefined;
        random.bytes(&body);
        const id: i32, const length: usize = switch (random.uintLessThan(u32, 40)) {
            0 => .{ In.packetId(.level_chunk_with_light), random.intRangeAtMost(usize, 8, body.len) },
            1...8 => .{ In.packetId(.keep_alive), 8 },
            else => .{ In.packetId(.move_entity_pos), random.uintAtMost(usize, if (index % 50 == 0) 600 else 12) },
        };
        if (id == In.packetId(.level_chunk_with_light)) chunks += 1 else if (id == In.packetId(.keep_alive)) alives += 1 else moves += 1;
        var header: [16]u8 = undefined;
        // The compressed length, zero as no packet is, then the id.
        header[0] = 0;
        const id_len = putVarint(header[1..], @intCast(id));
        var size: [5]u8 = undefined;
        const size_len = putVarint(&size, @intCast(1 + id_len + length));
        try message.appendSlice(allocator, size[0..size_len]);
        try message.appendSlice(allocator, header[0 .. 1 + id_len]);
        try message.appendSlice(allocator, body[0..length]);
    }
    var secret: [16]u8 = undefined;
    random.bytes(&secret);
    const wire = try allocator.dupe(u8, message.items);
    defer allocator.free(wire);
    var server = java.Cipher.init(secret);
    server.transform(.encrypt, wire, wire);

    const overflow = try allocator.alloc(u8, overflow_capacity);
    defer allocator.free(overflow);
    const plain = try allocator.alloc(u8, overflow_capacity);
    defer allocator.free(plain);
    const input = try allocator.alloc(u8, cfb8.lead + 4096 + cfb8.slack);
    defer allocator.free(input);
    var swarm: Swarm = .{ .allocator = allocator, .config = .{ .port = 0, .kind = .idle, .terrain = .flat, .join_interval_ns = 0 }, .address = undefined, .bots = &.{}, .told = &.{}, .workers = &.{} };
    var worker: Worker = .{ .swarm = &swarm, .first = 0, .last = 0, .decoded = &.{}, .overflow = overflow, .plain = plain, .workspace = undefined, .ring_entries = 0, .completions = &.{}, .due = &.{}, .list = &.{} };
    for ([_]bool{ false, true }) |encrypted| {
        var output: [output_capacity]u8 = undefined;
        worker.play = @splat(.{});
        var bot: Bot = .{ .index = 1, .input = input, .output = &output, .random = .init(0), .compressed = true, .threshold = 256 };
        bot.phase.store(.play, .monotonic);
        if (encrypted) {
            bot.receiving = .init(secret);
            input[0..cfb8.lead].* = secret;
        }
        var at: usize = 0;
        while (at < wire.len) {
            const span = bot.receiveSpan(&worker).?;
            const arrived = @min(wire.len - at, span.len, 1 + random.uintLessThan(usize, if (random.boolean()) 20 else 5000));
            @memcpy(span[0..arrived], (if (encrypted) wire else message.items)[at..][0..arrived]);
            at += arrived;
            try bot.received(&worker, arrived);
            bot.queued = 0;
        }
        try std.testing.expectEqual(cfb8.lead, bot.filled);
        try std.testing.expectEqual(chunks, bot.counters.get(.chunks));
        try std.testing.expectEqual(alives, bot.counters.get(.keepalives));
        try std.testing.expectEqual(moves, worker.play[@intCast(In.packetId(.move_entity_pos))].count);
        try std.testing.expectEqual(chunks + alives + moves, bot.counters.get(.packets_in));
        try std.testing.expectEqual(@as(?u32, null), worker.overflow_owner);
    }
}

test {
    _ = inflate;
    _ = Blocks;
}

test "block positions pack as the protocol expects" {
    try std.testing.expectEqual(@as(i64, (@as(i64, 1) << 38) | (3 << 12) | 2), blockPosition(.{ 1, 2, 3 }));
    const negative: u64 = @bitCast(blockPosition(.{ -1, -1, -1 }));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), negative);
}

test "varints round trip" {
    var buffer: [5]u8 = undefined;
    for ([_]i32{ 0, 1, 127, 128, 25565, -1, std.math.maxInt(i32) }) |value| {
        const length = putVarint(&buffer, @bitCast(value));
        const decoded, const used = try readVarint(buffer[0..length]);
        try std.testing.expectEqual(value, decoded);
        try std.testing.expectEqual(length, used);
    }
}

test "a failed bot says what it was doing, however large its numbers" {
    var input: [16]u8 = undefined;
    var output: [16]u8 = undefined;
    var bot: Bot = .{ .index = 1, .input = &input, .output = &output, .random = .init(0) };
    bot.phase.store(.configuration, .release);
    bot.filled = std.math.maxInt(usize);
    bot.queued = std.math.maxInt(usize);
    bot.counters.set(.keepalives, std.math.maxInt(u64));
    bot.fail(error.WriteFailed, "write failed");
    try std.testing.expect(std.mem.startsWith(u8, bot.stateText(), "configuration, spawned false"));
    try std.testing.expect(std.mem.endsWith(u8, bot.stateText(), " B"));
}

fn isBlockChange(id: i32) bool {
    const In = Protocol.play.toClient;
    return id == In.packetId(.block_update) or id == In.packetId(.section_blocks_update);
}

/// The UUID an offline server gives a player by name, as every server in the bench runs offline.
pub fn offlineUuid(name: []const u8) u128 {
    var md5 = std.crypto.hash.Md5.init(.{});
    md5.update("OfflinePlayer:");
    md5.update(name);
    var digest: [16]u8 = undefined;
    md5.final(&digest);
    digest[6] = (digest[6] & 0x0f) | 0x30;
    digest[8] = (digest[8] & 0x3f) | 0x80;
    return std.mem.readInt(u128, &digest, .big);
}

test "a player's offline UUID is the one every offline server gives it" {
    // Notch's offline UUID.
    try std.testing.expectEqual(@as(u128, 0xb50ad385829d3141a2167e7d7539ba7f), offlineUuid("Notch"));
}
