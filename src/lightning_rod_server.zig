//! Lightning Rod as a server outside its repository uses it: the vanilla plugins, configured in
//! code with the settings every server in the bench gets.

const std = @import("std");
const lightning_rod = @import("lightning_rod");
const profile = @import("profile");
const protocol_set = @import("protocols");
const sessions = @import("sessions");
const vanilla = @import("lightning_rod_vanilla_1_21_6");
const chunks = @import("chunks");
const Chunks = chunks.Chunks;
const Domains = @import("domains").domains.Domains;
const Players = @import("players").players.Players;
const Streaming = @import("terrain").streaming.Streaming;
const connection_plugins = @import("connection").plugins;
const LoginEncryption = @import("connection").session_encryption.LoginEncryption;
const config = @import("config.zig");
const linux = std.os.linux;

pub const std_options: std.Options = .{ .log_level = .info };

pub fn main(init: std.process.Init) !void {
    const startup = profile.Startup.capture(init.io);
    var memory = lightning_rod.Memory.init(std.heap.page_allocator, init.io);
    defer memory.deinit();
    const allocator = memory.allocator("bootstrap");
    // The bench passes the room it gives every server for the run. The most cows or items it
    // summons comes with it, and is not needed: entities share the memory the machine has.
    const arguments = try init.minimal.args.toSlice(init.arena.allocator());
    if (arguments.len != 3) return error.MissingArguments;
    const max_players = try std.fmt.parseInt(usize, arguments[1], 10);
    const entity_configuration = vanilla.Entities.Configuration.forPlayers(max_players);

    const gameplay = lightning_rod.plugin.compose(.{
        lightning_rod.plugin.replace(vanilla.plugins(), .{
            // One column past the view, the ring vanilla sends so every column in view has its
            // neighbours.
            lightning_rod.plugin.configured(Streaming, .{ .prefetch = 1 }),
            lightning_rod.plugin.configured(Players, Players.Configuration{ .maximum = max_players, .render_distance = config.view_distance, .simulation_distance = config.simulation_distance }),
            lightning_rod.plugin.configured(Chunks, Chunks.Configuration.forPlayers(max_players, 1)),
            lightning_rod.plugin.configured(vanilla.Entities, entity_configuration),
        }),
        lightning_rod.plugin.configured(lightning_rod.TickRate, lightning_rod.TickRate.Configuration{}),
        lightning_rod.plugin.configured(Console, Console.Configuration{}),
    });
    var protocols = try protocol_set.Default.init(allocator);
    defer protocols.deinit(allocator);
    // In offline mode, unencrypted, as every server in the bench runs.
    const network = lightning_rod.plugin.compose(.{
        lightning_rod.plugin.configured(protocol_set.Handshake, protocol_set.Handshake.Configuration{}),
        lightning_rod.plugin.replace(connection_plugins(&protocols), .{
            lightning_rod.plugin.configured(LoginEncryption, LoginEncryption.Configuration{ .key = null }),
        }),
    });
    try profile.Server(@TypeOf(gameplay), protocol_set.Endpoint, @TypeOf(network), sessions.SingleSimulation).run(&memory, init, .{
        .plugins = gameplay,
        .network = .{
            .plugins = network,
            .protocols = &protocols,
            .router = .{},
            .max_players = max_players,
            .settings = .{ .input_burst_slots = 2, .decode_slots = 2 },
            .endpoints = &.{.{ .id = 0, .connections = max_players }},
            // Vanilla's default threshold.
            .compression_threshold = 256,
            .address = .{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = config.port } },
        },
        .startup = startup,
        .storage_path = config.world,
        // Measuring only: every metric once a second, beside the server's log.
        .metrics = .{ .capacity = 512, .detailed_timers = true },
        .metrics_export = .{ .directory = "." },
    }, .{});
}

/// The console every other server in the bench reads its commands from: the bench writes the
/// same lines to Lightning Rod's standard input as to theirs, and this carries out the ones the
/// bench sends, as vanilla's commands do, a tick's worth of lines a tick. What a console answers,
/// only the tick report is read, so only that is written back, in vanilla's words.
const Console = struct {
    pub const id = "mc_server_bench:console";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        players: *Players,
        blocks: *vanilla.WorldBlocks,
        dropped: *vanilla.ItemEntities,
        inventories: @FieldType(vanilla.ItemEntities.Dependencies, "inventories"),
        mobs: *vanilla.Mobs,
        cow: *vanilla.Cow,
        tnt: *vanilla.Tnt,
        domains: *Domains,
        worlds: *vanilla.VanillaWorlds,
        spawn: *vanilla.Spawn,
        tick_rate: *lightning_rod.TickRate,
        metrics: *lightning_rod.metrics.Registry,
        streaming: *Streaming,
    };

    fn counted(self: *Console, name: []const u8) u64 {
        return if (self.deps.metrics.find(name)) |found| found.value else 0;
    }

    /// Measuring only, once a second: the slots columns are asked for in, those nobody wants any
    /// more, those not answered yet and the age of the oldest of these, in ticks.
    fn logSlots(self: *Console) void {
        const choosing = &self.deps.streaming.choosing;
        if (choosing.tick % 20 != 0) return;
        var taken: usize = 0;
        var unwanted: usize = 0;
        var asked: usize = 0;
        var oldest: u64 = 0;
        var oldest_slot: ?usize = null;
        for (choosing.slots[0..choosing.slots_used], choosing.needed[0..choosing.slots_used], 0..) |entry, *needed, slot| {
            if (entry.row == std.math.maxInt(u32)) continue;
            taken += 1;
            unwanted += @intFromBool(!needed.load(.acquire));
            if (entry.landed) continue;
            asked += 1;
            const age = choosing.tick -| entry.asked;
            if (oldest_slot != null and age <= oldest) continue;
            oldest = age;
            oldest_slot = slot;
        }
        var sent: usize = 0;
        var empty_handed: usize = 0;
        for (choosing.delivered, choosing.places) |count, place| {
            sent += count;
            empty_handed += @intFromBool(place != null and count == 0);
        }
        std.log.info("event=slots tick={d} taken={d} of={d} unwanted={d} asked={d} oldest_ticks={d} held_by_players={d} players_with_none={d} reads={d} misses={d} frames_kept={d} steps={d}", .{ choosing.tick, taken, choosing.slots.len, unwanted, asked, oldest, sent, empty_handed, self.counted("preparing.reads"), self.counted("preparing.misses"), self.counted("lighting.tile.kept"), if (self.deps.metrics.find("preparing.cpu")) |timed| timed.count else 0 });
        // Read beside the terrain thread, so it may name where the ask just was.
        const slot = oldest_slot orelse return;
        const preparing = &self.deps.streaming.preparing;
        var where: []const u8 = "to_be_read";
        for (preparing.parked[0..preparing.parked_count]) |entry| {
            if (entry.ask.slot != slot) continue;
            where = if (entry.memory) "light_in_memory" else if (entry.generating != null) "tile_generating" else "tile";
        }
        const entry = choosing.slots[slot];
        std.log.info("event=oldest_ask tick={d} age={d} x={d} z={d} wanted={} where={s}", .{ choosing.tick, oldest, entry.column.x, entry.column.z, choosing.needed[slot].load(.acquire), where });
    }

    /// Ticks a `tick query` answers over, as vanilla keeps.
    const tick_samples = 100;

    /// The most blocks one fill sets, as vanilla's /fill allows.
    const fill_most = 32768;
    /// Items summoned in a tick go to the entities together.
    const spawn_batch = 128;

    deps: Dependencies,
    /// What came in and is not yet carried out, a line at a time.
    input: []u8,
    held: usize = 0,
    edits: []vanilla.BlockEdit,
    spawns: []vanilla.ItemEntities.Spawn,
    spawned: []u64,
    pending: usize = 0,
    /// The wall time of each of the latest ticks, from its start to its end, as the host times
    /// every tick, and how many ticks it timed when last read.
    tick_ns: [tick_samples]u64 = @splat(0),
    ticks_timed: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, _: Configuration, deps: Dependencies) !*Console {
        const self = try allocator.create(Console);
        self.* = .{
            .deps = deps,
            .input = try allocator.alloc(u8, 4 << 20),
            .edits = try allocator.alloc(vanilla.BlockEdit, fill_most),
            .spawns = try allocator.alloc(vanilla.ItemEntities.Spawn, spawn_batch),
            .spawned = try allocator.alloc(u64, spawn_batch),
        };
        // Read without waiting, as a tick never waits for its console.
        const flags = linux.fcntl(0, linux.F.GETFL, 0);
        _ = linux.fcntl(0, linux.F.SETFL, flags | @as(u32, @bitCast(linux.O{ .NONBLOCK = true })));
        return self;
    }

    pub fn tick(self: *Console) !void {
        self.logSlots();
        // The host times a tick once it ended, so each tick reads the one before it.
        if (self.deps.metrics.find("server.tick")) |timed| if (timed.count > self.ticks_timed) {
            self.tick_ns[timed.count % tick_samples] = timed.value;
            self.ticks_timed = timed.count;
        };
        const got = linux.read(0, self.input[self.held..].ptr, self.input.len - self.held);
        if (linux.errno(got) == .SUCCESS) self.held += got;
        var start: usize = 0;
        while (std.mem.indexOfScalarPos(u8, self.input[0..self.held], start, '\n')) |end| {
            const line = std.mem.trim(u8, self.input[start..end], " \r");
            // A player not yet in its world is moved once it is, with the lines after it waiting.
            if (!try self.run(line)) break;
            start = end + 1;
        }
        try self.flushSpawns();
        std.mem.copyForwards(u8, self.input, self.input[start..self.held]);
        self.held -= start;
    }

    /// Carries out a line, false where it must wait for a later tick.
    fn run(self: *Console, line: []const u8) !bool {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const verb = words.next() orelse return true;
        const done = self.dispatch(verb, &words) catch |err| {
            std.log.warn("event=console_failed line=\"{s}\" error={s}", .{ line, @errorName(err) });
            return true;
        };
        return done;
    }

    fn dispatch(self: *Console, verb: []const u8, words: *std.mem.TokenIterator(u8, .scalar)) !bool {
        const world = self.deps.worlds.overworld;
        if (std.mem.eql(u8, verb, "tp")) {
            const name = words.next() orelse return error.InvalidCommand;
            const at = try position(words);
            const player = self.find(name) orelse return false;
            if (!player.inWorld()) return false;
            try self.deps.players.teleport(player, player.world, .{ .x = at[0], .y = at[1], .z = at[2] }, player.rotation);
        } else if (std.mem.eql(u8, verb, "summon")) {
            const kind = words.next() orelse return error.InvalidCommand;
            const at = try position(words);
            if (std.mem.eql(u8, kind, "minecraft:tnt")) {
                _ = try self.deps.tnt.summon(.{ .world = world, .position = at });
            } else if (std.mem.eql(u8, kind, "minecraft:cow")) {
                // As /summon does: facing south, with the spawn a mob finalizes.
                _ = try self.deps.mobs.spawn(.{ .species = self.deps.cow.species, .world = world, .position = at, .yaw = 0 });
            } else if (std.mem.eql(u8, kind, "minecraft:item")) {
                const nbt = words.rest();
                const item = between(nbt, "id:\"", "\"") orelse return error.InvalidCommand;
                const age = try std.fmt.parseInt(i16, between(nbt, "Age:", "s") orelse return error.InvalidCommand, 10);
                const delay = try std.fmt.parseInt(u16, between(nbt, "PickupDelay:", "s") orelse return error.InvalidCommand, 10);
                if (self.pending == self.spawns.len) try self.flushSpawns();
                self.spawns[self.pending] = .{
                    .world = world,
                    .position = at,
                    .stack = .{ .item = try vanilla.item_data.define(self.deps.inventories, @intCast(protocol_set.registry.itemId(item) orelse return error.UnknownItem), &.{}), .count = 1 },
                    .metadata = .{ .age = age, .pickup_delay = delay },
                };
                self.pending += 1;
            } else return error.UnknownEntity;
        } else if (std.mem.eql(u8, verb, "fill") or std.mem.eql(u8, verb, "setblock")) {
            const from = try block(words);
            const to = if (std.mem.eql(u8, verb, "fill")) try block(words) else from;
            const state = try stateOf(words.next() orelse return error.InvalidCommand);
            var count: usize = 0;
            var x = @min(from[0], to[0]);
            while (x <= @max(from[0], to[0])) : (x += 1) {
                var y = @min(from[1], to[1]);
                while (y <= @max(from[1], to[1])) : (y += 1) {
                    var z = @min(from[2], to[2]);
                    while (z <= @max(from[2], to[2])) : (z += 1) {
                        if (count == self.edits.len) return error.FillTooLarge;
                        self.edits[count] = .{ .position = .{ .x = x, .y = y, .z = z }, .state = state };
                        count += 1;
                    }
                }
            }
            try self.deps.blocks.set(world, self.edits[0..count], .{});
        } else if (std.mem.eql(u8, verb, "forceload")) {
            if (!std.mem.eql(u8, words.next() orelse return error.InvalidCommand, "add")) return error.InvalidCommand;
            var corners: [4]i32 = undefined;
            for (&corners) |*value| value.* = try std.fmt.parseInt(i32, words.next() orelse return error.InvalidCommand, 10);
            var x = @divFloor(@min(corners[0], corners[2]), 16);
            while (x <= @divFloor(@max(corners[0], corners[2]), 16)) : (x += 1) {
                var z = @divFloor(@min(corners[1], corners[3]), 16);
                while (z <= @divFloor(@max(corners[1], corners[3]), 16)) : (z += 1) try self.deps.domains.force(.{ .world = world, .x = x, .z = z });
            }
        } else if (std.mem.eql(u8, verb, "tick")) {
            const sub = words.next() orelse return error.InvalidCommand;
            if (std.mem.eql(u8, sub, "query")) {
                try self.answerTickQuery();
            } else if (std.mem.eql(u8, sub, "sprint")) {
                self.deps.tick_rate.sprint(try std.fmt.parseInt(u64, words.next() orelse return error.InvalidCommand, 10));
            } else return error.InvalidCommand;
        } else if (std.mem.eql(u8, verb, "gamerule")) {
            // Its game rules are vanilla's defaults but for what the bench sets on the others,
            // most of which it has none of: no mob spawns on its own and no locator bar. Its
            // respawn radius, how far from spawn a player joins, is its spawn's.
            if (std.mem.eql(u8, words.next() orelse return error.InvalidCommand, "respawn_radius")) {
                var definition = try self.deps.spawn.get(world);
                definition.radius = try std.fmt.parseInt(i32, words.next() orelse return error.InvalidCommand, 10);
                try self.deps.spawn.set(world, definition);
            }
        } else return error.UnknownCommand;
        return true;
    }

    /// Answers `tick query` as vanilla does, over the latest 100 ticks: their mean, and their
    /// percentiles as vanilla picks them from the sorted times.
    fn answerTickQuery(self: *Console) !void {
        const count: usize = @intCast(@min(self.ticks_timed, tick_samples));
        var sorted: [tick_samples]u64 = undefined;
        @memcpy(sorted[0..count], self.tick_ns[0..count]);
        std.mem.sort(u64, sorted[0..count], {}, std.sort.asc(u64));
        var total: u64 = 0;
        for (sorted[0..count]) |each| total += each;
        const Ms = struct {
            fn of(ns: u64) f64 {
                return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
            }
        };
        const at = struct {
            fn percentile(values: []const u64, fraction: f64) u64 {
                if (values.len == 0) return 0;
                return values[@min(values.len - 1, @as(usize, @intFromFloat(@as(f64, @floatFromInt(values.len)) * fraction)))];
            }
        }.percentile;
        var buffer: [256]u8 = undefined;
        const answer = try std.fmt.bufPrint(&buffer, "Target tick rate: 20.0 per second.\nAverage time per tick: {d:.1}ms (Target: 50.0ms)\nPercentiles: P50: {d:.1}ms P95: {d:.1}ms P99: {d:.1}ms. Sample: {d}\n", .{
            if (count == 0) 0 else Ms.of(total / count), Ms.of(at(sorted[0..count], 0.5)), Ms.of(at(sorted[0..count], 0.95)), Ms.of(at(sorted[0..count], 0.99)), count,
        });
        _ = linux.write(1, answer.ptr, answer.len);
    }

    fn flushSpawns(self: *Console) !void {
        if (self.pending == 0) return;
        try self.deps.dropped.createMany(self.spawns[0..self.pending], self.spawned[0..self.pending]);
        self.pending = 0;
    }

    fn find(self: *Console, name: []const u8) ?*@TypeOf(self.deps.players.records[0]) {
        for (self.deps.players.activeSlots()) |slot| {
            const player = &self.deps.players.records[slot];
            if (std.mem.eql(u8, player.name[0..player.name_len], name)) return player;
        }
        return null;
    }

    fn position(words: *std.mem.TokenIterator(u8, .scalar)) ![3]f64 {
        var at: [3]f64 = undefined;
        for (&at) |*axis| axis.* = try std.fmt.parseFloat(f64, words.next() orelse return error.InvalidCommand);
        return at;
    }

    fn block(words: *std.mem.TokenIterator(u8, .scalar)) ![3]i32 {
        var at: [3]i32 = undefined;
        for (&at) |*axis| axis.* = try std.fmt.parseInt(i32, words.next() orelse return error.InvalidCommand, 10);
        return at;
    }

    fn between(text: []const u8, open: []const u8, close: []const u8) ?[]const u8 {
        const start = (std.mem.indexOf(u8, text, open) orelse return null) + open.len;
        const end = std.mem.indexOfPos(u8, text, start, close) orelse return null;
        return text[start..end];
    }

    /// A block as a command names it: a full state, or a block, which is its default state.
    fn stateOf(name: []const u8) !u16 {
        const registry = protocol_set.registry;
        if (registry.blockStateId(name)) |state| return @intCast(state);
        for (registry.block_state_names, 0..) |each, state| {
            if (each.len > name.len and std.mem.startsWith(u8, each, name) and each[name.len] == '[')
                return @intCast(registry.blocks[registry.block_state_to_block[state]].default_state);
        }
        return error.UnknownBlockState;
    }
};
