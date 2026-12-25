//! Starting, driving and stopping each server the same way: a fresh directory, the same world
//! and settings, pinned to the same CPUs, with its output kept and its console's answers read.

const std = @import("std");
const linux = std.os.linux;
const scenario = @import("scenario.zig");
const config = @import("config.zig");
const process = @import("process.zig");
const farm = @import("farm.zig");
const items = @import("items.zig");
const tnt = @import("tnt.zig");
const land = @import("land.zig");
const bot = @import("bot.zig");

pub const Kind = enum {
    vanilla,
    @"lightning-rod",
    pumpkin,
    steel,
    /// Paper as shipped.
    paper,
    /// Folia, Paper's fork that ticks regions of the world apart on threads of their own.
    folia,
    /// Fabric with the mods servers commonly run for performance: FerriteCore for memory, Lithium
    /// for game logic, ScalableLux for light and Krypton for networking.
    @"fabric-optimized",
    /// Soulshale, its release build, with the profile it starts with, Paper's defaults. Last, so
    /// the others keep their colors in charts.
    soulshale,

    pub fn isPaper(kind: Kind) bool {
        return kind == .paper or kind == .folia;
    }

    pub fn stopsFromConsole(kind: Kind) bool {
        return kind != .@"lightning-rod";
    }

    /// The one thread a server runs its ticks on, by name, whose CPU time crosschecks the tick
    /// times it reports. Folia ticks regions on threads of their own, and SteelMC splits its tick
    /// between its world's thread and its main worker, so neither has one.
    pub fn tickThread(kind: Kind) ?[]const u8 {
        return switch (kind) {
            .vanilla, .paper, .@"fabric-optimized" => "Server thread",
            .@"lightning-rod" => "lightning_rod",
            .pumpkin => "Simulation",
            .soulshale => "World minecraft",
            .folia, .steel => null,
        };
    }

    /// Whether the server can run ticks back to back, as vanilla's `tick sprint` does. Folia,
    /// which ticks each region on its own, has no tick command.
    pub fn warps(kind: Kind) bool {
        return kind != .folia;
    }

    /// Everything a server stores for its worlds, relative to the server's directory.
    pub fn worldPaths(kind: Kind) []const []const u8 {
        return switch (kind) {
            .vanilla, .pumpkin, .soulshale, .paper, .folia, .@"fabric-optimized" => &.{"world"},
            // Lightning Rod keeps its chunk cache and write ahead log beside the world.
            .@"lightning-rod" => &.{ "world", "world.cache", "world.wal" },
            .steel => &.{"saves"},
        };
    }
};

/// The release or commit of a server, so a report names what it compared. Releases are the ones
/// setup.sh pins, and servers built from source report the commit setup.sh built, which it
/// records beside the build, as CI runs them where the source is not checked out.
pub fn version(kind: Kind, allocator: std.mem.Allocator, io: std.Io, root: []const u8) ![]const u8 {
    switch (kind) {
        .vanilla => return config.minecraft,
        .paper => return config.minecraft ++ " build 277",
        .folia => return config.minecraft ++ " build 31",
        .@"fabric-optimized" => return config.minecraft ++ ", Fabric Loader 0.20.1, FerriteCore 9.0.0, Lithium 0.26.6, ScalableLux 0.3.0-alpha.0.7, Krypton 0.3.2",
        .soulshale => return "0.1.0-beta.25+mc26.3",
        .@"lightning-rod", .pumpkin, .steel => {},
    }
    const path = try std.fmt.allocPrint(allocator, "{s}/servers/build/versions/{s}", .{ root, @tagName(kind) });
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(256)) catch return "not recorded";
    return std.mem.trim(u8, text, " \n");
}

/// Flat layers every server builds its world from: stone up to y 63 and grass on top, the world
/// Lightning Rod generates.
const flat_layers_json =
    \\{"layers":[{"block":"minecraft:stone","height":128},{"block":"minecraft:grass_block","height":1}],"biome":"minecraft:plains","structure_overrides":[]}
;

/// The worlds runs start from, every one pregenerated once in a square around the origin, so no
/// run generates terrain: vanilla generates each for every server that reads vanilla worlds,
/// Lightning Rod imports it, and SteelMC, which reads none, generates the same chunks itself.
pub const Terrain = enum {
    /// Stone and grass.
    flat,
    /// Vanilla's terrain from the bench's seed.
    real,
    /// Stone and grass far enough out for the views of 1024 players spread apart, which reach about
    /// 5350 blocks out.
    wide,
    /// Vanilla's terrain from the bench's seed, structures and all, a tile of 32 by 32 chunks copied
    /// into a grid of 23 by 23 copies, so 512 players spread apart each stream real terrain of
    /// their own without generating a world that large.
    tiled,

    /// Chunks out from the origin that pregenerating covers. A tiled world is generated as its tile
    /// alone, which is copied out where it runs.
    pub fn radius(terrain: Terrain) i32 {
        return switch (terrain) {
            .flat, .real => 64,
            .wide => 336,
            .tiled => @import("tile.zig").tile_chunks / 2,
        };
    }

    /// The most players spread apart the terrain has room for.
    pub fn spreadRoom(terrain: Terrain) usize {
        return switch (terrain) {
            .tiled => 512,
            .wide => 1024,
            .flat, .real => 1,
        };
    }

    /// Whether the terrain is stone and grass rather than vanilla's.
    pub fn isFlat(terrain: Terrain) bool {
        return terrain == .flat or terrain == .wide;
    }

    /// Where a server's copy of the world is kept, under the bench repository.
    pub fn directory(terrain: Terrain, allocator: std.mem.Allocator, server: []const u8) ![]const u8 {
        return std.fmt.allocPrint(allocator, "servers/build/worlds/{s}/{s}", .{ @tagName(terrain), server });
    }
};

/// A number, since servers hash text seeds differently.
pub const terrain_seed = "8675309";

/// The settings that decide what a server generates on a terrain, which it is given both while
/// generating the world and while running on it: vanilla's world properties, which Paper and Fabric
/// read alike, as Soulshale does, or SteelMC's worlds file. `bench recipe` prints them, and CI keys each cached world
/// on them, so a world is generated again only when they change.
pub fn worldSettings(allocator: std.mem.Allocator, kind: Kind, terrain: Terrain) ![]const u8 {
    const flat = terrain.isFlat();
    switch (kind) {
        .vanilla, .paper, .folia, .@"fabric-optimized", .soulshale => {
            if (!flat) return std.fmt.allocPrint(allocator, "level-seed={s}\n", .{terrain_seed});
            var escaped: std.ArrayList(u8) = .empty;
            for (flat_layers_json) |byte| {
                if (byte == ':') try escaped.append(allocator, '\\');
                try escaped.append(allocator, byte);
            }
            return std.fmt.allocPrint(allocator, "level-type=minecraft\\:flat\ngenerator-settings={s}\ngenerate-structures=false\n", .{escaped.items});
        },
        .steel => {
            const world = if (flat)
                \\generator = "minecraft:flat"
                \\default = true
                \\
                \\[domains.minecraft.worlds.config]
                \\layers = [{ block = "minecraft:stone", height = 128 }, { block = "minecraft:grass_block", height = 1 }]
                \\structure_overrides = []
                \\
            else
                \\generator = "minecraft:overworld"
                \\default = true
                \\
            ;
            return std.fmt.allocPrint(allocator,
                \\save_path = "saves"
                \\seed = "{s}"
                \\default_gamemode = "creative"
                \\difficulty = "easy"
                \\
                \\[storage]
                \\type = "steel:disk"
                \\
                \\[player_storage]
                \\type = "steel:disk"
                \\
                \\[domains.minecraft]
                \\default = true
                \\
                \\[[domains.minecraft.worlds]]
                \\name = "overworld"
                \\{s}
            , .{ terrain_seed, world });
        },
        .@"lightning-rod", .pumpkin => return error.GeneratesNoWorld,
    }
}

pub const Options = struct {
    kind: Kind,
    /// The bench repository, where servers were built.
    root: []const u8,
    /// A fresh directory the server runs in.
    directory: []const u8,
    players: usize,
    /// Cows the scenario summons, which Lightning Rod sets entity memory aside for.
    cows: usize = 0,
    cpus: []const u8,
    terrain: Terrain = .flat,
    /// Generating the world to pregenerate it, rather than starting from it.
    generating: bool = false,
    /// The heap a Java server may grow to, in MB, in place of its share of the machine, for a
    /// machine shared with other work.
    java_heap_mb: ?u64 = null,
};

/// A tick report, as vanilla's `tick query` prints it: over the last 100 ticks, the mean wall time
/// from a tick's start to its end and its percentiles.
pub const TickReport = struct {
    at_ns: u64,
    mean_ms: f64,
    p50_ms: f64,
    p95_ms: f64,
    p99_ms: f64,
    /// Whether the report had percentiles, which Folia's has not.
    percentiles: bool = true,
};

pub const Server = struct {
    io: std.Io,
    options: Options,
    child: std.process.Child,
    pid: linux.pid_t,
    /// When its process was started, its world laid out and on disk.
    launched_ns: u64,
    log: std.Io.File,
    reader: ?std.Thread = null,
    exited: std.atomic.Value(bool) = .init(false),
    mutex: std.atomic.Mutex = .unlocked,
    /// The tick reports the console answered, with when each came.
    reports: [4096]TickReport = undefined,
    report_count: usize = 0,
    /// The mean of a report seen before its percentiles came.
    pending_mean: ?f64 = null,
    /// Folia's health report began, and its busiest region's line is still to come.
    health_pending: bool = false,

    pub fn start(allocator: std.mem.Allocator, io: std.Io, options: Options) !*Server {
        try prepare(allocator, io, options);
        const argv = try command(allocator, options);
        const log = try std.Io.Dir.cwd().createFile(io, try std.fs.path.join(allocator, &.{ options.directory, "server.log" }), .{});
        // A shell joins stderr to stdout, then execs, so the process measured is the server itself.
        // The server dies with the bench, even one that crashed, so none outlives it holding the
        // port the next run needs.
        var full: std.ArrayList([]const u8) = .empty;
        try full.appendSlice(allocator, &.{ "sh", "-c", "exec setpriv --pdeathsig KILL taskset -c \"$0\" \"$@\" 2>&1", options.cpus });
        try full.appendSlice(allocator, argv);
        // The world just copied, and whatever the machine wrote before it, reach the disk first, so
        // no server shares the disk with them as it starts.
        const laid_out_ns = now();
        linux.sync();
        const launched_ns = now();
        std.log.info("{s}: {d:.1} s until the disk had everything", .{ @tagName(options.kind), @as(f64, @floatFromInt(launched_ns - laid_out_ns)) / std.time.ns_per_s });
        const child = try std.process.spawn(io, .{
            .argv = full.items,
            .cwd = .{ .path = options.directory },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
        });
        const self = try allocator.create(Server);
        self.* = .{ .io = io, .options = options, .child = child, .pid = child.id orelse return error.ProcessIdUnavailable, .launched_ns = launched_ns, .log = log };
        self.reader = try std.Thread.spawn(.{}, readOutput, .{self});
        return self;
    }

    pub fn console(self: *Server, line: []const u8) !void {
        const stdin = self.child.stdin orelse return error.NoConsole;
        try stdin.writeStreamingAll(self.io, line);
        try stdin.writeStreamingAll(self.io, "\n");
    }

    /// Settings only a console sets, sent once the server is ready and before anyone joins, the
    /// same lines to every server. A server without a rule takes none of it: Lightning Rod and
    /// SteelMC have no natural spawning and no locator bar, SteelMC no spawn radius, and Pumpkin
    /// no locator bar.
    pub fn configure(self: *Server) !void {
        // No natural spawning, so mobs come only from scenarios.
        try self.console("gamerule spawn_mobs false");
        // Everyone spawns on the same block.
        try self.console("gamerule respawn_radius 0");
        // No locator bar: its waypoints were most of what the servers that have it sent players
        // in sight of each other.
        try self.console("gamerule locator_bar false");
    }

    /// Moves a player to a spot, as /tp does, which every server carries out once the player is in
    /// its world.
    pub fn teleport(self: *Server, name: []const u8, at: [3]f64) !void {
        var buffer: [128]u8 = undefined;
        try self.console(try std.fmt.bufPrint(&buffer, "tp {s} {d:.2} {d:.2} {d:.2}", .{ name, at[0], at[1], at[2] }));
    }

    /// Builds the warp scenario's farm and summons its cows, force loading its chunks first, and
    /// returns once the swarm's one bot, standing in the farm, saw every fill and every cow.
    pub fn buildFarm(self: *Server, allocator: std.mem.Allocator, swarm: *bot.Swarm) !void {
        var buffer: [128]u8 = undefined;
        try self.console(try std.fmt.bufPrint(&buffer, "forceload add {d} {d} {d} {d}", .{ farm.block_min[0], farm.block_min[1], farm.block_max[0], farm.block_max[1] }));
        if (!try self.build(swarm, try farm.fills(allocator), @splat(0), 300)) return error.FarmNotBuilt;
        for (0..farm.cows) |index| {
            const at = farm.cowPosition(index);
            try self.console(try std.fmt.bufPrint(&buffer, "summon minecraft:cow {d:.1} {d:.1} {d:.1}", .{ at[0], at[1], at[2] }));
        }
        const started = now();
        while (swarm.total(.cows_seen) < farm.cows) {
            if (self.exited.load(.acquire)) return error.ServerExited;
            if (now() - started > 300 * std.time.ns_per_s) return error.CowsNotSummoned;
            try self.io.sleep(.fromMilliseconds(5), .awake);
        }
    }

    /// Asks the server to run `ticks` back to back, as /tick sprint does.
    pub fn sprint(self: *Server, ticks: u64) !void {
        var buffer: [64]u8 = undefined;
        try self.console(try std.fmt.bufPrint(&buffer, "tick sprint {d}", .{ticks}));
    }

    /// Sets `fills` in order, offset by `base`, each once the swarm's bots saw the one before it
    /// set, as not every server carries out console lines in order (Folia runs them on its
    /// regions' threads). Reports whether the bots saw every one within `limit_s` each.
    fn build(self: *Server, swarm: *bot.Swarm, fills: []const config.Fill, base: [3]i32, limit_s: u64) !bool {
        var buffer: [192]u8 = undefined;
        swarm.watches.clear();
        for (fills) |fill| {
            const from: [3]i32 = .{ base[0] + fill.from[0], base[1] + fill.from[1], base[2] + fill.from[2] };
            const to: [3]i32 = .{ base[0] + fill.to[0], base[1] + fill.to[1], base[2] + fill.to[2] };
            try swarm.watches.fill(from, to, fill.block);
            try self.console(try fillCommand(&buffer, from, to, fill.block));
            if (!try self.waitFor(swarm, limit_s)) return false;
        }
        return true;
    }

    /// Waits for the swarm's bots to see every block it watches set, reporting whether they did
    /// in time.
    fn waitFor(self: *Server, swarm: *bot.Swarm, limit_s: u64) !bool {
        const started = now();
        while (!swarm.watches.done()) {
            if (self.exited.load(.acquire)) return error.ServerExited;
            if (now() - started > limit_s * std.time.ns_per_s) return false;
            try self.io.sleep(.fromMilliseconds(5), .awake);
        }
        return true;
    }

    /// Sets sand in the air around the players a step checks, `chunks` chunks out from each, and
    /// waits for the bots to see it fall, which it does within two ticks where the land ticks.
    pub fn checkLand(self: *Server, swarm: *bot.Swarm, players: []bot.Bot, chunks: i32) !land.Land.Result {
        var buffer: [96]u8 = undefined;
        // Every cell is looked for before the first is set.
        for (0..land.checked(players.len)) |index| {
            for (land.cells(index, players[land.player(index, players.len)].position, chunks)) |at| swarm.land.add(at);
        }
        for (swarm.land.list[0..swarm.land.count.load(.acquire)]) |*cell| try self.console(try fillCommand(&buffer, cell.at, cell.at, land.block));
        const started = now();
        while (!swarm.land.done() and now() - started < land.patience_s * std.time.ns_per_s) {
            if (self.exited.load(.acquire)) return error.ServerExited;
            try self.io.sleep(.fromMilliseconds(5), .awake);
        }
        return swarm.land.finish();
    }

    /// Summons the cows from `from` up to `to` around a player, through the console as an operator
    /// would.
    pub fn summonCows(self: *Server, from: usize, to: usize, centre: [3]f64) !void {
        var buffer: [128]u8 = undefined;
        for (from..to) |index| {
            const at = config.cowPosition(index, centre);
            try self.console(try std.fmt.bufPrint(&buffer, "summon minecraft:cow {d:.1} {d:.1} {d:.1}", .{ at[0], at[1], at[2] }));
        }
    }

    /// Builds the item-loop scenario's loop beside the player standing at `centre`, returning once
    /// the swarm's bots saw every fill.
    pub fn buildLoop(self: *Server, swarm: *bot.Swarm, centre: [3]f64) !void {
        if (!try self.build(swarm, &items.loop_fills, items.loopBase(centre), 60)) return error.LoopNotBuilt;
    }

    /// Summons items `from` up to `to` of an item scenario: lying on the ground around the player
    /// standing at `centre`, or in the loop beside them.
    pub fn summonItems(self: *Server, loop: bool, from: usize, to: usize, centre: [3]f64) !void {
        const base = items.loopBase(centre);
        var buffer: [256]u8 = undefined;
        for (from..to) |index| try self.console(try if (loop)
            items.summon(&buffer, items.loopPosition(index, base), items.loop_kind, items.loop_age, items.loop_pickup_delay)
        else
            items.summon(&buffer, items.groundPosition(index, centre), items.groundKind(index), items.ground_age, 0));
    }

    /// Builds a TNT scenario's box beside the player standing at `centre`, for `count` TNT,
    /// returning once the swarm's bots saw its fills.
    pub fn buildTnt(self: *Server, swarm: *bot.Swarm, load: tnt.Load, count: usize, centre: [3]f64) !void {
        if (!try self.build(swarm, &tnt.boxFills(load, count, centre), @splat(0), 60)) return error.TntBoxNotBuilt;
    }

    /// A period's TNT, through the console: a second's summoned into the water, or the cube filled
    /// again and lit.
    pub fn feedTnt(self: *Server, load: tnt.Load, count: usize, centre: [3]f64) !void {
        var buffer: [192]u8 = undefined;
        switch (load) {
            .water => for (0..count) |index| try self.console(try tnt.summon(&buffer, tnt.waterPosition(index, centre))),
            .chain => {
                for (tnt.cubeFills(count, centre)) |maybe| if (maybe) |each| try self.console(try fillCommand(&buffer, each.from, each.to, each.block));
                try self.console(try tnt.summon(&buffer, tnt.lightPosition(count, centre)));
            },
        }
    }

    pub const Ending = struct { clean: bool, seconds: f64 };

    /// Stops the server the way an operator would and waits for it to save, killing it if it
    /// does not exit within a limit.
    pub fn stop(self: *Server, limit_s: u64) !Ending {
        const started = now();
        if (self.options.kind.stopsFromConsole()) {
            self.console("stop") catch {};
            // The console ends there, as when its operator walks away. SteelMC waits for its
            // console reader before it exits, which waits for a line or the end of the pipe.
            if (self.child.stdin) |stdin| {
                stdin.close(self.io);
                self.child.stdin = null;
            }
        } else {
            _ = linux.kill(self.pid, .INT);
        }
        var clean = true;
        while (!self.exited.load(.acquire)) {
            if (now() - started > limit_s * std.time.ns_per_s) {
                _ = linux.kill(self.pid, .KILL);
                clean = false;
                break;
            }
            try self.io.sleep(.fromMilliseconds(100), .awake);
        }
        _ = self.child.wait(self.io) catch {};
        if (self.reader) |thread| thread.join();
        self.log.close(self.io);
        return .{ .clean = clean, .seconds = @as(f64, @floatFromInt(now() - started)) / std.time.ns_per_s };
    }

    fn readOutput(self: *Server) void {
        const stdout = self.child.stdout orelse return;
        var buffer: [16384]u8 = undefined;
        var line: [4096]u8 = undefined;
        var line_len: usize = 0;
        while (true) {
            const count = stdout.readStreaming(self.io, &.{&buffer}) catch break;
            if (count == 0) break;
            self.log.writeStreamingAll(self.io, buffer[0..count]) catch {};
            for (buffer[0..count]) |byte| {
                if (byte == '\n') {
                    self.parse(line[0..line_len]);
                    line_len = 0;
                } else if (line_len < line.len) {
                    line[line_len] = byte;
                    line_len += 1;
                }
            }
        }
        self.exited.store(true, .release);
    }

    /// Asks for a tick report, which arrives in the log a moment later: `tick query`, which every
    /// server answers as vanilla does but Folia, which has no tick command and answers `tps` with
    /// how each region ticks. The bench asks every server alike, at the same rate.
    pub fn queryTicks(self: *Server) !void {
        try self.console(if (self.options.kind == .folia) "tps" else "tick query");
    }

    pub fn tickReports(self: *Server, from_ns: u64, to_ns: u64, into: []TickReport) usize {
        lock(&self.mutex);
        defer self.mutex.unlock();
        var count: usize = 0;
        for (self.reports[0..self.report_count]) |report| {
            if (report.at_ns < from_ns or report.at_ns > to_ns or count == into.len) continue;
            into[count] = report;
            count += 1;
        }
        return count;
    }

    /// Reads the console's answers the bench waits for: tick reports.
    fn parse(self: *Server, line: []const u8) void {
        // Folia answers `tps` with a health report that lists its busiest regions first, each with
        // a line over the last 15 seconds: "5.2% util at 2.61 MSPT at 20.00 TPS". The busiest
        // region's tick time is the server's, as the slowest region is what falls behind first,
        // and where players keep together it is the only region.
        if (std.mem.indexOf(u8, line, "Server Health Report") != null) {
            self.health_pending = true;
            return;
        }
        if (self.health_pending and std.mem.indexOf(u8, line, "% util at") != null and std.mem.indexOf(u8, line, " MSPT at") != null) {
            const mspt = number(line, "util at ") orelse return;
            self.health_pending = false;
            self.addReport(.{ .at_ns = now(), .mean_ms = mspt, .p50_ms = 0, .p95_ms = 0, .p99_ms = 0, .percentiles = false });
            return;
        }
        // Vanilla answers `tick query` with "Average time per tick: 1.5ms (Target: 50.0ms)" and then
        // "Percentiles: P50: 1.2ms P95: 2.0ms P99: 3.1ms. Sample: 100".
        if (number(line, "Average time per tick: ")) |mean| {
            self.pending_mean = mean;
            return;
        }
        const p50 = number(line, "P50: ") orelse return;
        const p95 = number(line, "P95: ") orelse return;
        const p99 = number(line, "P99: ") orelse return;
        const mean = self.pending_mean orelse return;
        self.pending_mean = null;
        self.addReport(.{ .at_ns = now(), .mean_ms = mean, .p50_ms = p50, .p95_ms = p95, .p99_ms = p99 });
    }

    fn addReport(self: *Server, report: TickReport) void {
        lock(&self.mutex);
        defer self.mutex.unlock();
        if (self.report_count == self.reports.len) return;
        self.reports[self.report_count] = report;
        self.report_count += 1;
    }
};

fn lock(mutex: *std.atomic.Mutex) void {
    while (!mutex.tryLock()) std.atomic.spinLoopHint();
}

/// The number after a label in a line, skipping color codes servers put in their logs.
fn number(line: []const u8, label: []const u8) ?f64 {
    const at = std.mem.indexOf(u8, line, label) orelse return null;
    var start = at + label.len;
    while (start < line.len and line[start] == 0x1b) {
        start = (std.mem.indexOfScalarPos(u8, line, start, 'm') orelse return null) + 1;
    }
    var end = start;
    while (end < line.len and (std.ascii.isDigit(line[end]) or line[end] == '.')) end += 1;
    return std.fmt.parseFloat(f64, line[start..end]) catch null;
}

/// The heap a Java server may grow to: three quarters of the machine's memory, the rest left to
/// the JVM's own memory, the system and the bots, as a machine given to one server would run it.
/// The native servers have no such limit and may use all of it, so a smaller heap would end the
/// Java servers' ramps where the bench set it rather than where they give out. It starts small and
/// grows, so their memory measures what they use. A heap given in MB takes its place.
fn javaHeap(allocator: std.mem.Allocator, given_mb: ?u64) ![]const u8 {
    if (given_mb) |mb| return std.fmt.allocPrint(allocator, "-Xmx{d}m", .{mb});
    const memory: f64 = @floatFromInt(try process.memoryMb());
    return std.fmt.allocPrint(allocator, "-Xmx{d}m", .{@as(u64, @intFromFloat(memory * config.java_heap_share))});
}

/// Room Folia gets beyond the players of a run. Folia counts players still logging in as on the
/// server, and bots join a fifth of a second apart and take about a second to, so with room for
/// exactly the run's players it turns the last of each step away as full. A Java server sets
/// nothing aside for room it does not use, so the room costs it nothing.
const folia_headroom = 8;

fn command(allocator: std.mem.Allocator, options: Options) ![]const []const u8 {
    const root = options.root;
    const heap = try javaHeap(allocator, options.java_heap_mb);
    return switch (options.kind) {
        .vanilla => try allocator.dupe([]const u8, &.{
            "java", heap, try std.fmt.allocPrint(allocator, "-DbundlerRepoDir={s}/servers/vanilla/bundle", .{root}), "-jar", try std.fs.path.join(allocator, &.{ root, "servers/vanilla/server.jar" }), "--nogui",
        }),
        // Configured in code with the bench's settings, and takes the room for players and the cows
        // to spawn.
        .@"lightning-rod" => try allocator.dupe([]const u8, &.{ try std.fs.path.join(allocator, &.{ root, "servers/build/lightning-rod/bin/lightning_rod" }), try std.fmt.allocPrint(allocator, "{d}", .{config.maxPlayers(options.players)}), try std.fmt.allocPrint(allocator, "{d}", .{options.cows}) }),
        // Vanilla's jar unpacks where the vanilla runs unpack it, and the launcher finds its
        // libraries beside itself.
        .@"fabric-optimized" => try allocator.dupe([]const u8, &.{
            "java", heap, try std.fmt.allocPrint(allocator, "-DbundlerRepoDir={s}/servers/vanilla/bundle", .{root}), "-jar", try std.fs.path.join(allocator, &.{ root, "servers/fabric/fabric-server-launch.jar" }), "--nogui",
        }),
        // Paper converts the vanilla world it is given at every start, quickly, but first waits 30
        // seconds for its owner to stop it and make a backup, which a measured startup would count.
        .paper => try allocator.dupe([]const u8, &.{
            "java", heap, "-Dpaper.disableMigrationDelay=true", "-jar", try std.fs.path.join(allocator, &.{ root, "servers/paper/paper.jar" }), "--nogui",
        }),
        .folia => try allocator.dupe([]const u8, &.{
            "java", heap, "-Dpaper.disableMigrationDelay=true", "-jar", try std.fs.path.join(allocator, &.{ root, "servers/folia/folia.jar" }), "--nogui",
        }),
        .pumpkin => try allocator.dupe([]const u8, &.{try std.fs.path.join(allocator, &.{ root, "servers/pumpkin/target/release/pumpkin" })}),
        .steel => try allocator.dupe([]const u8, &.{try std.fs.path.join(allocator, &.{ root, "servers/steel/target/release/steel" })}),
        .soulshale => try allocator.dupe([]const u8, &.{try std.fs.path.join(allocator, &.{ root, "servers/soulshale/soulshale-0.1.0-beta.25-mc26.3-linux-x86_64/soulshale" })}),
    };
}

/// Writes each server's settings: offline mode with no encryption, as Soulshale's release build
/// asks Mojang who players are at an address no setting changes, so it can run no other way here
/// without Mojang, and every server runs the way all of them can. Then creative, the same view
/// and simulation distance, no spawn protection, no pausing when empty, no whitelist, which
/// vanilla 26.3 turns on when it writes its settings, and room for every bot. The world is a
/// copy of the server's pregenerated one, unless it is generating it.
fn prepare(allocator: std.mem.Allocator, io: std.Io, options: Options) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, options.directory);
    const path = struct {
        fn join(a: std.mem.Allocator, directory: []const u8, name: []const u8) ![]const u8 {
            return std.fs.path.join(a, &.{ directory, name });
        }
    }.join;
    // Where vanilla's pregenerated world is, which every server reading vanilla worlds copies.
    const vanilla_world = try path(allocator, options.root, try path(allocator, try options.terrain.directory(allocator, "vanilla"), "world"));
    switch (options.kind) {
        .vanilla, .paper, .folia, .@"fabric-optimized", .soulshale => {
            if (options.kind.isPaper()) try preparePaper(allocator, io, options);
            if (options.kind == .@"fabric-optimized") try prepareFabric(allocator, io, options);
            if (options.kind == .soulshale) try prepareSoulshale(allocator, io, options);
            try cwd.writeFile(io, .{ .sub_path = try path(allocator, options.directory, "eula.txt"), .data = "eula=true\n" });
            const world = try worldSettings(allocator, options.kind, options.terrain);
            try cwd.writeFile(io, .{
                .sub_path = try path(allocator, options.directory, "server.properties"),
                .data = try std.fmt.allocPrint(allocator,
                    \\online-mode=false
                    \\enforce-secure-profile=false
                    \\server-port={d}
                    \\gamemode=creative
                    \\difficulty=easy
                    \\{s}spawn-protection=0
                    \\pause-when-empty-seconds=0
                    \\view-distance={d}
                    \\simulation-distance={d}
                    \\max-players={d}
                    \\allow-flight=true
                    \\white-list=false
                    \\{s}
                , .{
                    config.port,
                    world,
                    scenario.view_distance,
                    config.simulation_distance,
                    config.maxPlayers(options.players) + @as(usize, if (options.kind == .folia) folia_headroom else 0),
                    // Pregenerating loads a thousand chunks at once, and a tick waiting on them can pass
                    // the minute after which vanilla's watchdog stops the server. It is not measured,
                    // so the watchdog is off then.
                    if (options.generating) "max-tick-time=-1\n" else "",
                }),
            });
            if (!options.generating) try copy(allocator, io, vanilla_world, try path(allocator, options.directory, "world"));
        },
        .@"lightning-rod" => {
            // The import holds the world and the caches it prebuilt, as vanilla's region files
            // hold its light.
            try copy(allocator, io, try path(allocator, options.root, try path(allocator, try options.terrain.directory(allocator, "lightning-rod"), ".")), options.directory);
        },
        .pumpkin => {
            // Pumpkin reads its settings from the directory it runs in and fills in every one left
            // out with its default. Its telemetry heartbeat and update check are turned off, as a
            // benchmark calls no outside service.
            try cwd.writeFile(io, .{ .sub_path = try path(allocator, options.directory, "pumpkin.toml"), .data = try std.fmt.allocPrint(allocator,
                \\default_gamemode = "Creative"
                \\default_difficulty = "Easy"
                \\spawn_protection = 0
                \\seed = "{s}"
                \\
                \\[networking.java]
                \\address = "0.0.0.0:{d}"
                \\encryption = false
                \\online_mode = false
                \\max_players = {d}
                \\view_distance = {d}
                \\simulation_distance = {d}
                \\
                \\[networking.bedrock]
                \\enabled = false
                \\
                \\[telemetry]
                \\enabled = false
                \\
                \\[update_checker]
                \\enabled = false
                \\
            , .{ terrain_seed, config.port, config.maxPlayers(options.players), scenario.view_distance, config.simulation_distance }) });
            // Vanilla's world, whose generation settings also give Pumpkin its flat layers.
            try copy(allocator, io, vanilla_world, try path(allocator, options.directory, "world"));
        },
        .steel => {
            const config_directory = try path(allocator, options.directory, "config");
            try cwd.createDirPath(io, config_directory);
            // SteelMC wants every setting, so its own defaults are the base and only ours change.
            var text = try cwd.readFileAlloc(io, try path(allocator, options.root, "servers/steel/package-content/config.toml"), allocator, .limited(1 << 20));
            text = try setting(allocator, text, "server_port", try std.fmt.allocPrint(allocator, "{d}", .{config.port}));
            text = try setting(allocator, text, "max_players", try std.fmt.allocPrint(allocator, "{d}", .{config.maxPlayers(options.players)}));
            text = try setting(allocator, text, "view_distance", try std.fmt.allocPrint(allocator, "{d}", .{scenario.view_distance}));
            text = try setting(allocator, text, "simulation_distance", try std.fmt.allocPrint(allocator, "{d}", .{config.simulation_distance}));
            text = try setting(allocator, text, "online_mode", "false");
            text = try setting(allocator, text, "encryption", "false");
            text = try setting(allocator, text, "allow_flight", "true");
            text = try setting(allocator, text, "use_favicon", "false");
            text = try setting(allocator, text, "threshold", "256");
            try cwd.writeFile(io, .{ .sub_path = try path(allocator, config_directory, "config.toml"), .data = text });
            // SteelMC reads no vanilla worlds, so it starts from the same square of chunks,
            // generated by itself once before any run.
            try cwd.writeFile(io, .{ .sub_path = try path(allocator, config_directory, "worlds.toml"), .data = try worldSettings(allocator, options.kind, options.terrain) });
            if (!options.generating) try copy(allocator, io, try path(allocator, options.root, try path(allocator, try options.terrain.directory(allocator, "steel"), "saves")), try path(allocator, options.directory, "saves"));
        },
    }
}

/// Links what setup.sh made for a Paper server, which it would otherwise rebuild in every fresh
/// directory: the vanilla jar its launcher patched and the libraries it fetched. Paper fills in
/// every setting left out.
fn preparePaper(allocator: std.mem.Allocator, io: std.Io, options: Options) !void {
    const cwd = std.Io.Dir.cwd();
    const install = try std.fs.path.join(allocator, &.{ options.root, if (options.kind == .folia) "servers/folia" else "servers/paper" });
    for ([_][]const u8{ "cache", "libraries", "versions" }) |name| {
        const target = try std.fs.path.join(allocator, &.{ install, name });
        cwd.access(io, target, .{}) catch return error.MissingPaperSetup;
        try cwd.symLink(io, target, try std.fs.path.join(allocator, &.{ options.directory, name }), .{ .is_directory = true });
    }
    // Paper and Folia simulate what vanilla does, faster, except for a few settings, on by
    // default, that skip or change the simulation itself, which each are set back to vanilla's:
    // - Entities beyond an activation range of a player, 16 blocks for items and 32 for animals,
    //   tick inactive: no movement, collisions or merging, only their age. A range of 0 keeps
    //   every kind active, as vanilla ticks every entity in a ticking chunk.
    // - Animals and monsters are sent to players 96 blocks out, short of vanilla's 160 and 128,
    //   which the view distance caps at 128. Items and players already go as far as vanilla's.
    // - An entity pushes at most 8 others a tick, where vanilla pushes every one it touches.
    // - A chunk no one holds stays loaded 10 seconds longer than vanilla keeps it.
    // - At most 100 TNT tick in a world each tick, where vanilla ticks all of it. -1 lifts that.
    // Everything else Paper changes keeps vanilla's simulation, and the settings left out keep
    // their defaults.
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(allocator, &.{ options.directory, "spigot.yml" }), .data =
        \\world-settings:
        \\  default:
        \\    max-tnt-per-tick: -1
        \\    entity-activation-range:
        \\      animals: 0
        \\      monsters: 0
        \\      raiders: 0
        \\      misc: 0
        \\      water: 0
        \\      villagers: 0
        \\      flying-monsters: 0
        \\    entity-tracking-range:
        \\      animals: 160
        \\      monsters: 128
        \\
    });
    try cwd.createDirPath(io, try std.fs.path.join(allocator, &.{ options.directory, "config" }));
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(allocator, &.{ options.directory, "config", "paper-world-defaults.yml" }), .data =
        \\collisions:
        \\  max-entity-collisions: 2147483647
        \\chunks:
        \\  delay-chunk-unloads-by: 0s
        \\
    });
    // Paper and Folia send each player at most 75 chunks a second and load at most 100, which,
    // like a client asking for few, would measure the limit rather than the server. -1 lifts
    // both, as the other servers stream as fast as the bots ask, which is as fast as they can.
    // They also let 5 players a tick finish joining and hold the rest for later ticks, where the
    // other servers take every one that came, so more than the bench ever brings at once may.
    try cwd.createDirPath(io, try std.fs.path.join(allocator, &.{ options.directory, "config" }));
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(allocator, &.{ options.directory, "config", "paper-global.yml" }), .data =
        \\chunk-loading-basic:
        \\  player-max-chunk-load-rate: -1.0
        \\  player-max-chunk-send-rate: -1.0
        \\misc:
        \\  max-joins-per-tick: 4096
        \\
    });
    // Paper and Folia send bStats their metrics every 30 minutes, which no benchmark should.
    try cwd.createDirPath(io, try std.fs.path.join(allocator, &.{ options.directory, "plugins", "bStats" }));
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(allocator, &.{ options.directory, "plugins", "bStats", "config.yml" }), .data =
        \\enabled: false
        \\
    });
    // Bukkit refuses a connection from an address that connected less than 4 seconds before,
    // which every bot's, the same, would be; vanilla refuses none.
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(allocator, &.{ options.directory, "bukkit.yml" }), .data =
        \\settings:
        \\  connection-throttle: -1
        \\
    });
}

/// Soulshale's own settings. The profile is the one a fresh install of 0.1.0-beta.25 starts with,
/// `paper`, Paper's defaults, as its README and the settings file it writes on a first start name
/// it. As with Paper, only what skips or changes the simulation, or what players are sent, goes
/// back to vanilla's:
/// - Entities beyond an activation range of a player tick inactive. A range of 0 keeps every
///   kind active.
/// - Entities are sent to players 96 blocks out, and players 128, short of vanilla's ranges, and
///   while ticks run long their movement is sent less often.
/// - A mob pushes at most 8 others a tick, where vanilla pushes every one it touches.
/// - A chunk no one holds stays loaded 40 ticks, where vanilla keeps it 100.
/// - Items lying still check their surroundings every 4 ticks, where vanilla checks every tick.
/// - At most 100 primed TNT tick a tick, and the rest wait.
/// - Under a long tick or much memory it sheds load and lowers players' view distance.
/// It also lets 5 players a tick finish joining and 256 at once be logging in, where vanilla takes
/// every one that came, so more than the bench ever brings at once may. The profile is named, as a
/// settings file the server did not write itself and that names none starts with the vanilla
/// profile instead. It asks GitHub for newer releases after it starts, which no other server here
/// does, so it does not, and it finds vanilla's data in its cache folder, which setup.sh made from
/// the vanilla jar, where it would fetch it from Mojang in each new folder. It lets 1000 players a
/// tick finish joining, the most it allows, where Paper and Folia are set past what the bench
/// ever brings at once.
fn prepareSoulshale(allocator: std.mem.Allocator, io: std.Io, options: Options) !void {
    const cache = try std.fs.path.join(allocator, &.{ options.directory, "cache" });
    try std.Io.Dir.cwd().createDirPath(io, cache);
    try std.Io.Dir.cwd().symLink(io, try std.fs.path.join(allocator, &.{ options.root, "servers/soulshale/vanilla" }), try std.fs.path.join(allocator, &.{ cache, "vanilla" }), .{ .is_directory = true });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(allocator, &.{ options.directory, "soulshale.toml" }), .data = try std.fmt.allocPrint(allocator,
        \\profile = "paper"
        \\
        \\[performance.activation-range]
        \\animals = 0
        \\monsters = 0
        \\raiders = 0
        \\misc = 0
        \\water = 0
        \\villagers = 0
        \\flying = 0
        \\
        \\[performance.entity-tracking]
        \\player-range = "vanilla"
        \\animal-range = "vanilla"
        \\monster-range = "vanilla"
        \\misc-range = "vanilla"
        \\overload-tick-millis = "disabled"
        \\
        \\[performance.collisions]
        \\max-entity-collisions = "vanilla"
        \\
        \\[performance.chunks]
        \\unload-delay = 100
        \\
        \\[performance.items]
        \\idle-interval = 1
        \\
        \\[performance.explosions]
        \\max-tnt-per-tick = "disabled"
        \\
        \\[performance.overload]
        \\tick-millis = "disabled"
        \\memory-percent = "disabled"
        \\
        \\[security]
        \\max-joins-per-tick = 1000
        \\max-pending-connections = {d}
        \\
        \\[updates]
        \\check = false
        \\auto-update = false
        \\
    , .{@max(256, config.maxPlayers(options.players))}) });
}

/// Links the mods setup.sh fetched and points the launcher at the vanilla jar the vanilla runs
/// use.
fn prepareFabric(allocator: std.mem.Allocator, io: std.Io, options: Options) !void {
    const cwd = std.Io.Dir.cwd();
    const mods = try std.fs.path.join(allocator, &.{ options.root, "servers/fabric/mods" });
    cwd.access(io, mods, .{}) catch return error.MissingFabricSetup;
    try cwd.symLink(io, mods, try std.fs.path.join(allocator, &.{ options.directory, "mods" }), .{ .is_directory = true });
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(allocator, &.{ options.directory, "fabric-server-launcher.properties" }), .data = try std.fmt.allocPrint(allocator, "serverJar={s}/servers/vanilla/server.jar\n", .{options.root}) });
}

/// Copies a directory tree, sharing extents where the filesystem can.
fn copy(allocator: std.mem.Allocator, io: std.Io, from: []const u8, to: []const u8) !void {
    std.Io.Dir.cwd().access(io, from, .{}) catch return error.MissingPregeneratedWorld;
    const result = try std.process.run(allocator, io, .{ .argv = &.{ "cp", "-r", "--reflink=auto", from, to } });
    if (result.term != .exited or result.term.exited != 0) return error.CopyFailed;
}

pub fn now() u64 {
    var time: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &time);
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}

test "console numbers parse with and without color codes" {
    try std.testing.expectEqual(@as(?f64, 1.5), number("Average time per tick: 1.5ms (Target: 50.0ms)", "Average time per tick: "));
    try std.testing.expectEqual(@as(?f64, 1.5), number("[INFO]: Average time per tick: \x1b[32m1.5ms", "Average time per tick: "));
    try std.testing.expectEqual(@as(?f64, null), number("Done (0.497s)!", "Average time per tick: "));
}

test "tick report lines parse with and without color codes" {
    try std.testing.expectEqual(@as(?f64, 0.2), number("Average time per tick: 0.2ms (Target: 50.0ms)", "Average time per tick: "));
    try std.testing.expectEqual(@as(?f64, 2.1), number("[INFO]: Percentiles: P50: 0.2ms P95: 0.2ms P99: \x1b[32m2.1ms. Sample: 100", "P99: "));
    try std.testing.expectEqual(@as(?f64, null), number("Done (0.497s)!", "P50: "));
    try std.testing.expectEqual(@as(?f64, 2.61), number("    \x1b[38;2;30;204;83m5.2\x1b[38;2;48;145;237m% util at \x1b[38;2;30;204;83m2.61\x1b[38;2;48;145;237m MSPT at 20.00 TPS", "util at "));
}

/// Replaces the value of the first `key = value` line of a TOML text.
fn setting(allocator: std.mem.Allocator, text: []const u8, key: []const u8, value: []const u8) ![]u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var start: usize = 0;
    while (lines.next()) |line| : (start += line.len + 1) {
        const trimmed = std.mem.trimStart(u8, line, " ");
        if (!std.mem.startsWith(u8, trimmed, key)) continue;
        const rest = std.mem.trimStart(u8, trimmed[key.len..], " ");
        if (rest.len == 0 or rest[0] != '=') continue;
        return std.mem.concat(allocator, u8, &.{ text[0..start], key, " = ", value, text[start + line.len ..] });
    }
    return error.MissingSetting;
}

test "settings replace their own line only" {
    const text = "[server]\nserver_port = 25565\nmax_players = 20\n";
    const changed = try setting(std.testing.allocator, text, "max_players", "64");
    defer std.testing.allocator.free(changed);
    try std.testing.expectEqualStrings("[server]\nserver_port = 25565\nmax_players = 64\n", changed);
}

/// The command for a fill: a single block is set, as Pumpkin's fill writes blocks without placing
/// them, which leaves its water still.
fn fillCommand(buffer: []u8, from: [3]i32, to: [3]i32, block: []const u8) ![]const u8 {
    return if (std.meta.eql(from, to))
        std.fmt.bufPrint(buffer, "setblock {d} {d} {d} {s}", .{ from[0], from[1], from[2], block })
    else
        std.fmt.bufPrint(buffer, "fill {d} {d} {d} {d} {d} {d} {s}", .{ from[0], from[1], from[2], to[0], to[1], to[2], block });
}
