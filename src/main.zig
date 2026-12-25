//! Cross server benchmarks. `run` measures one server in one scenario on one terrain with some
//! number of bots, which the scripts in scenarios/ repeat for every server and count they compare,
//! and `report` writes the results of the runs as one Markdown file.

const std = @import("std");
const linux = std.os.linux;
const bot = @import("bot.zig");
const scenario = @import("scenario.zig");
const farm = @import("farm.zig");
const tnt = @import("tnt.zig");
const land = @import("land.zig");
const items_module = @import("items.zig");
const server_module = @import("server.zig");
const process = @import("process.zig");
const report = @import("report.zig");
const config = @import("config.zig");
const pregen_module = @import("pregen.zig");

const Server = server_module.Server;
const now = bot.now;

pub const Settings = struct {
    server: ?server_module.Kind = null,
    scenario: ?scenario.Kind = null,
    terrain: server_module.Terrain = .flat,
    /// The players of each step of the run, which goes on to the next while the server keeps up.
    players: []const usize = &.{1},
    /// Whether the counts go on past the last one until the server breaks a limit, or until there
    /// is no more room in the scenario.
    open: bool = false,
    /// Cows the cows scenario summons around its player.
    /// The cows of each step of a cows run, around its one player.
    cows: []const usize = &.{},
    /// The items of each step of an item run, around or beside its one player.
    items: []const usize = &.{},
    /// The TNT of each step of a TNT run: summoned each second, or in each cube.
    tnt: []const usize = &.{},
    warmup_s: u64 = 20,
    measure_s: u64 = 60,
    /// Half the machine's CPUs each when not given.
    server_cpus: ?[]const u8 = null,
    bot_cpus: ?[]const u8 = null,
    /// One worker for each of the bots' CPUs when not given, as more would only take turns on them.
    bot_threads: ?usize = null,
    join_interval_ms: u64 = 200,
    /// How often the bots read their sockets.
    read_interval_us: u64 = bot.read_interval_ns / std.time.ns_per_us,
    /// The longest a step waits for its players to hold their views before it counts as a limit.
    view_limit_s: u64 = 60,
    /// The longest a warp may run before it counts as unfinished.
    warp_limit_s: u64 = 1800,
    out: []const u8 = "runs/latest",
    keep_worlds: bool = false,
    /// Which repetition of its scenario on this machine the run is, which its results carry, as
    /// running it again on the same machine shows how far one run can be trusted.
    repeat: u32 = 1,
    /// The heap a Java server may grow to, in MB, in place of its share of the machine.
    java_heap_mb: ?u64 = null,
    dump_frames: ?[]const u8 = null,
    /// The port of a server `bots` joins, already running on this machine.
    port: u16 = config.port,
    /// Chunks out from the centre that `pregen` generates.
    /// The terrain's own unless given.
    radius: ?i32 = null,
    /// Another dimension for `pregen` to generate into the existing world, like minecraft:the_nether.
    dimension: ?[]const u8 = null,
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len < 2) return usage();
    const verb = args[1];
    if (std.mem.eql(u8, verb, "report")) {
        if (args.len != 3 and args.len != 4) return usage();
        const charts_url = if (args.len == 4) (if (std.mem.startsWith(u8, args[3], "--charts-url=")) args[3]["--charts-url=".len..] else return usage()) else null;
        return report.write(allocator, init.io, args[2], charts_url);
    }
    var settings: Settings = .{};
    for (args[2..]) |argument| try parseOption(&settings, argument);
    // The bots get a quarter of the CPUs and the server the rest, unless told otherwise.
    const cpus = try std.Thread.getCpuCount();
    if (cpus < 2) return error.TooFewCpus;
    const split = try process.splitCores(allocator, init.io, cpus);
    if (settings.server_cpus == null) settings.server_cpus = split.server;
    if (settings.bot_cpus == null) settings.bot_cpus = split.bots;
    if (settings.bot_threads == null) settings.bot_threads = cpuCount(settings.bot_cpus.?);
    if (std.mem.eql(u8, verb, "run")) std.log.info("server cpus {s}, bot cpus {s}", .{ settings.server_cpus.?, settings.bot_cpus.? });
    if (std.mem.eql(u8, verb, "recipe")) {
        const kind = settings.server orelse return usage();
        var buffer: [4096]u8 = undefined;
        var stdout = std.Io.File.stdout().writer(init.io, &buffer);
        try stdout.interface.writeAll(try pregen_module.recipe(allocator, kind, settings.terrain));
        return stdout.interface.flush();
    }
    if (std.mem.eql(u8, verb, "bots")) return bots(allocator, init.io, settings);
    if (std.mem.eql(u8, verb, "tile")) return tileWorld(allocator, init.io, settings);
    if (std.mem.eql(u8, verb, "pregen")) {
        return pregen(allocator, init.io, try std.process.currentPathAlloc(init.io, allocator), settings);
    }
    if (!std.mem.eql(u8, verb, "run")) return usage();
    const server = settings.server orelse return usage();
    const kind = settings.scenario orelse return usage();
    // A cows run steps through cows around one player, an item run through items around or beside
    // one, a warp has no steps, and every other run steps through players. Cows come only with the
    // cows scenario and items only with the item scenarios, which always have some, and steps grow.
    const counts_items = kind == .items or kind == .@"item-loop";
    if ((kind == .cows) != (settings.cows.len != 0)) return usage();
    if (counts_items != (settings.items.len != 0)) return usage();
    if ((kind.tntLoad() != null) != (settings.tnt.len != 0)) return usage();
    const steps = if (kind == .cows) settings.cows else if (counts_items) settings.items else if (kind.tntLoad() != null) settings.tnt else settings.players;
    if (kind != .warp) {
        if (steps.len == 0 or steps[0] == 0) return usage();
        for (steps[1..], steps[0 .. steps.len - 1]) |after, before| if (after <= before) return usage();
        if (settings.open and steps[steps.len - 1] > kind.room(settings.terrain)) return usage();
    }
    if (std.mem.eql(u8, verb, "run")) raiseFiles();
    // Before pinning, while every CPU still counts.
    var host = try hostInfo(allocator, init.io);
    host.cores = split.cores;
    host.server_cpus = settings.server_cpus.?;
    host.bot_cpus = settings.bot_cpus.?;
    // Bots keep to their own CPUs, apart from the server's.
    try process.pin(settings.bot_cpus.?);
    const root = try std.process.currentPathAlloc(init.io, allocator);
    try std.Io.Dir.cwd().createDirPath(init.io, settings.out);
    const results_path = try std.fs.path.join(allocator, &.{ settings.out, "results.jsonl" });

    if (kind == .warp) return measureWarp(allocator, init.io, root, settings, server, results_path, host);
    try measure(allocator, init.io, root, settings, server, kind, steps, results_path, host);
}

/// Lets the bots hold a socket each, and the server it starts as many, as a ramp goes past the
/// 1024 files a shell may allow by default.
fn raiseFiles() void {
    var limit = std.posix.getrlimit(.NOFILE) catch return;
    limit.cur = limit.max;
    std.posix.setrlimit(.NOFILE, limit) catch {};
}

fn usage() error{InvalidArguments} {
    std.log.err(
        \\usage:
        \\  bench run --server=<name> --scenario=<name> [--terrain=flat|real|wide] [--players=<count>,...] [--cows=<count>,...] [--items=<count>,...] [--tnt=<count>,...] [options]
        \\                                    measure one server in one scenario, a step for each count of players, or of cows or items
        \\                                    around one player, while it keeps up, adding a result for each to <out>/results.jsonl.
        \\                                    Counts ending in + go on past the last until the server breaks a limit
        \\  bench bots --scenario=<name> --players=<count> [--port=<port>]
        \\                                    join bots to a server already running on this machine and keep them
        \\                                    playing, to watch them from a client, until stopped
        \\  bench report <directory> [--charts-url=<where the charts are published>]
        \\  bench recipe --server=vanilla|steel [--terrain=flat|real|wide]
        \\                                    print what decides the world pregen makes, which CI keys it on
        \\  bench pregen [--server=vanilla|steel] [--terrain=flat|real|wide] [--radius=<chunks>] [--dimension=<name>]
        \\                                    generate a world runs start from, or add a dimension to it
        \\  bench tile [--server=vanilla|steel]
        \\                                    copy the tile of a pregenerated tiled world out into its grid, unless it is already
        \\servers: vanilla lightning-rod pumpkin steel soulshale paper folia fabric-optimized
        \\scenarios: idle wander spread explore build cows warp items item-loop join-burst tnt-water tnt-chain
        \\options: --warmup=<s> --seconds=<s> --server-cpus=<list> --bot-cpus=<list>
        \\         --bot-threads=<n> --join-interval=<ms> --read-interval=<us> --out=<directory> --keep-worlds
        \\         --dump-frames=<path prefix> --warp-limit=<s> --repeat=<n>
        \\         --java-heap-mb=<n>, a Java server's heap in place of its share of the machine
    , .{});
    return error.InvalidArguments;
}

fn parseOption(settings: *Settings, argument: []const u8) !void {
    const equals = std.mem.indexOfScalar(u8, argument, '=');
    const name = argument[0 .. equals orelse argument.len];
    const value = if (equals) |at| argument[at + 1 ..] else "";
    if (std.mem.eql(u8, name, "--server")) {
        settings.server = try parseName(server_module.Kind, value);
    } else if (std.mem.eql(u8, name, "--scenario")) {
        settings.scenario = try parseName(scenario.Kind, value);
    } else if (std.mem.eql(u8, name, "--players")) {
        settings.players = try parseCounts(settings, value);
    } else if (std.mem.eql(u8, name, "--cows")) {
        settings.cows = try parseCounts(settings, value);
    } else if (std.mem.eql(u8, name, "--items")) {
        settings.items = try parseCounts(settings, value);
    } else if (std.mem.eql(u8, name, "--tnt")) {
        settings.tnt = try parseCounts(settings, value);
    } else if (std.mem.eql(u8, name, "--warmup")) {
        settings.warmup_s = try std.fmt.parseInt(u64, value, 10);
    } else if (std.mem.eql(u8, name, "--seconds")) {
        settings.measure_s = try std.fmt.parseInt(u64, value, 10);
    } else if (std.mem.eql(u8, name, "--server-cpus")) {
        settings.server_cpus = value;
    } else if (std.mem.eql(u8, name, "--bot-cpus")) {
        settings.bot_cpus = value;
    } else if (std.mem.eql(u8, name, "--bot-threads")) {
        settings.bot_threads = try std.fmt.parseInt(usize, value, 10);
    } else if (std.mem.eql(u8, name, "--read-interval")) {
        settings.read_interval_us = try std.fmt.parseInt(u64, value, 10);
        if (settings.read_interval_us == 0) return error.InvalidArguments;
    } else if (std.mem.eql(u8, name, "--join-interval")) {
        settings.join_interval_ms = try std.fmt.parseInt(u64, value, 10);
    } else if (std.mem.eql(u8, name, "--java-heap-mb")) {
        settings.java_heap_mb = try std.fmt.parseInt(u64, value, 10);
    } else if (std.mem.eql(u8, name, "--warp-limit")) {
        settings.warp_limit_s = try std.fmt.parseInt(u64, value, 10);
    } else if (std.mem.eql(u8, name, "--out")) {
        settings.out = value;
    } else if (std.mem.eql(u8, name, "--terrain")) {
        settings.terrain = try parseName(server_module.Terrain, value);
    } else if (std.mem.eql(u8, name, "--radius")) {
        settings.radius = try std.fmt.parseInt(i32, value, 10);
    } else if (std.mem.eql(u8, name, "--dimension")) {
        settings.dimension = value;
    } else if (std.mem.eql(u8, name, "--dump-frames")) {
        settings.dump_frames = value;
    } else if (std.mem.eql(u8, name, "--port")) {
        settings.port = try std.fmt.parseInt(u16, value, 10);
    } else if (std.mem.eql(u8, name, "--repeat")) {
        settings.repeat = try std.fmt.parseInt(u32, value, 10);
        if (settings.repeat == 0) return error.InvalidArguments;
    } else if (std.mem.eql(u8, name, "--keep-worlds")) {
        settings.keep_worlds = true;
    } else {
        std.log.err("unknown option {s}", .{argument});
        return error.InvalidArguments;
    }
}

/// Counts between commas, rising. Those after a closing + go on from the last until the server
/// breaks a limit.
fn parseCounts(settings: *Settings, value: []const u8) ![]const usize {
    const open = std.mem.endsWith(u8, value, "+");
    var list: std.ArrayList(usize) = .empty;
    var items = std.mem.tokenizeScalar(u8, if (open) value[0 .. value.len - 1] else value, ',');
    while (items.next()) |item| try list.append(std.heap.page_allocator, try std.fmt.parseInt(usize, item, 10));
    settings.open = settings.open or open;
    return list.items;
}

/// The counts past `last` a ramp goes on to: half again, then the next power of two, two of them
/// at a time, as each is a stretch on a server of its own with room for just the most of them.
/// Nothing past `room`, which the last of them is if the next would go over it.
fn stretch(last: usize, room: usize, buffer: *[2]usize) []const usize {
    var count: usize = 0;
    var from = last;
    while (count < buffer.len and from < room) {
        const power = std.math.floorPowerOfTwo(usize, from);
        const next = @min(room, if (from < power + power / 2) power + power / 2 else 2 * power);
        buffer[count] = next;
        count += 1;
        from = next;
        // A stretch ends at a power of two.
        if (std.math.isPowerOfTwo(next)) break;
    }
    return buffer[0..count];
}

test "a ramp goes on half again, then to the next power of two, up to the room there is" {
    var buffer: [2]usize = undefined;
    try std.testing.expectEqualSlices(usize, &.{ 768, 1024 }, stretch(512, 2048, &buffer));
    try std.testing.expectEqualSlices(usize, &.{ 1536, 2048 }, stretch(1024, 2048, &buffer));
    try std.testing.expectEqualSlices(usize, &.{}, stretch(2048, 2048, &buffer));
    try std.testing.expectEqualSlices(usize, &.{ 12288, 16384 }, stretch(8192, 22800, &buffer));
    try std.testing.expectEqualSlices(usize, &.{22800}, stretch(16384, 22800, &buffer));
    try std.testing.expectEqualSlices(usize, &.{ 49152, 65536 }, stretch(32768, 139432, &buffer));
    try std.testing.expectEqualSlices(usize, &.{256}, stretch(192, 384, &buffer));
}

test "a closing + leaves counts open" {
    var settings: Settings = .{};
    try std.testing.expectEqualSlices(usize, &.{ 1, 16 }, try parseCounts(&settings, "1,16"));
    try std.testing.expect(!settings.open);
    try std.testing.expectEqualSlices(usize, &.{ 1, 16 }, try parseCounts(&settings, "1,16+"));
    try std.testing.expect(settings.open);
}

fn parseName(comptime T: type, value: []const u8) !T {
    return std.meta.stringToEnum(T, value) orelse {
        std.log.err("unknown name {s}", .{value});
        return error.InvalidArguments;
    };
}

pub const Sample = struct {
    t_s: f64,
    phase: []const u8,
    cpu_s: f64,
    rss_mb: f64,
    threads: u64,
    disk_read_mb: f64,
    disk_write_mb: f64,
    /// What the whole machine has yet to write to disk, and what it is writing now.
    machine_dirty_mb: f64,
    machine_writeback_mb: f64,
    received_mb: f64,
    sent_mb: f64,
    game_time: u64,
    playing: usize,
    chunks: u64,
    /// Measuring only, all since the start: each thread's time on a CPU and ready but kept off
    /// one, and what the bots were sent by kind.
    ran: []const ThreadRan = &.{},
    packets: []const SentKind = &.{},
};

pub const ThreadRan = struct { id: u32, name: []const u8, cpu_ms: f64, wait_ms: f64 };
pub const SentKind = struct { name: []const u8, count: u64, wire: u64, decoded: u64 };

fn threadsRan(allocator: std.mem.Allocator, io: std.Io, pid: linux.pid_t) ![]const ThreadRan {
    const threads = try threadTimes(allocator, io, pid);
    var list: std.ArrayList(ThreadRan) = .empty;
    for (threads) |thread| {
        var buffer: [128]u8 = undefined;
        const text = process.readProc(try std.fmt.allocPrintSentinel(allocator, "/proc/{d}/task/{d}/schedstat", .{ pid, thread.id }, 0), &buffer) catch continue;
        var fields = std.mem.tokenizeAny(u8, text, " \n");
        const ran = std.fmt.parseInt(u64, fields.next() orelse continue, 10) catch continue;
        const waited = std.fmt.parseInt(u64, fields.next() orelse continue, 10) catch continue;
        try list.append(allocator, .{ .id = thread.id, .name = thread.name, .cpu_ms = @as(f64, @floatFromInt(ran)) / std.time.ns_per_ms, .wait_ms = @as(f64, @floatFromInt(waited)) / std.time.ns_per_ms });
    }
    return list.items;
}

/// Read beside the bots that count them, so a kind may be a packet behind.
fn sentKinds(allocator: std.mem.Allocator, swarm: *bot.Swarm) ![]const SentKind {
    var list: std.ArrayList(SentKind) = .empty;
    for (0..256) |id| {
        var sent: SentKind = .{ .name = "", .count = 0, .wire = 0, .decoded = 0 };
        for (swarm.workers) |*each| {
            if (id >= each.play.len) continue;
            const kind = &each.play[id];
            sent.count += @atomicLoad(@TypeOf(kind.count), &kind.count, .monotonic);
            sent.wire += @atomicLoad(@TypeOf(kind.wire_bytes), &kind.wire_bytes, .monotonic);
            sent.decoded += @atomicLoad(@TypeOf(kind.decoded_bytes), &kind.decoded_bytes, .monotonic);
        }
        if (sent.count == 0) continue;
        sent.name = bot.playPacketName(id);
        try list.append(allocator, sent);
    }
    return list.items;
}

/// The server's own tick times over the window, from the tick reports its console answered:
/// wall time from a tick's start to its end. The mean is the reports' mean, as each covers the
/// last 100 ticks and one comes every five seconds, and the p99 the highest report's, the worst
/// stretch of the window. Folia reports its busiest region's mean alone, with no p99.
pub const Mspt = struct {
    /// Where the numbers come from: `tick query`, Folia's region report, or nothing when the
    /// server answered no report.
    source: []const u8 = "none",
    reports: usize = 0,
    mean_ms: f64 = 0,
    p99_ms: f64 = 0,
};

pub const ThreadCpu = struct { name: []const u8, ms_per_tick: f64 };

/// What happened in the measured window, after joining, travelling and warming up.
pub const Window = struct {
    seconds: f64 = 0,
    tps: f64 = 0,
    /// CPU time of every server thread per tick, and in cores kept busy.
    cpu_ms_per_tick: f64 = 0,
    cpu_cores: f64 = 0,
    mspt: Mspt = .{},
    /// CPU time per tick of the one thread the server ticks on, as /proc counts it, where it has
    /// one: a crosscheck of its tick times measured the same way on every server.
    tick_thread_cpu_ms_per_tick: ?f64 = null,
    threads: []const ThreadCpu = &.{},
    rss_mb_mean: f64 = 0,
    rss_mb_max: f64 = 0,
    /// Bytes from the server to all bots and from all bots to the server, as they crossed the
    /// socket, compression included.
    received_kb_per_s: f64 = 0,
    received_kb_per_s_per_player: f64 = 0,
    sent_kb_per_s: f64 = 0,
    chunks_per_s: f64 = 0,
    /// How far the items of the loop moved, in blocks a second each, from the positions the
    /// server sent of them.
    item_blocks_per_s: f64 = 0,
    /// Explosions the player was told of a second, in the TNT scenarios.
    explosions_per_s: f64 = 0,
    disk_read_mb: f64 = 0,
    disk_write_mb: f64 = 0,
    /// Round trips of the pings players sent in the window, and how many came back. Each server
    /// answers at a point of its own, vanilla as its network thread reads one, Pumpkin in the
    /// player's tick, Lightning Rod once the connection has nothing else to send, so they are kept
    /// with the results but neither compared nor a limit.
    ping_p50_ms: f64 = 0,
    ping_p99_ms: f64 = 0,
    pings: u64 = 0,
    /// How long the blocks players placed in the window took to be shown to them, and how many
    /// were: the delay players feel, the same on every server.
    action_p50_ms: f64 = 0,
    action_p99_ms: f64 = 0,
    actions: u64 = 0,
    /// The share of the bots' own CPUs they kept busy.
    bot_cpu: f64 = 0,
};

/// The machine a run measured on, as runs in CI land on different ones.
pub const Host = struct {
    cpu: []const u8 = "",
    cpus: usize = 0,
    /// Physical cores, which the CPUs share as hyperthreads when there are fewer.
    cores: usize = 0,
    /// The CPUs the server and the bots ran on.
    server_cpus: []const u8 = "",
    bot_cpus: []const u8 = "",
    kernel: []const u8 = "",
    memory_mb: f64 = 0,
};

/// Proc files report no size, so they are read to their end.
fn readProc(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    return reader.interface.allocRemaining(allocator, .limited(1 << 22));
}

fn hostInfo(allocator: std.mem.Allocator, io: std.Io) !Host {
    var host: Host = .{ .cpus = try std.Thread.getCpuCount() };
    const cpuinfo = try readProc(allocator, io, "/proc/cpuinfo");
    var lines = std.mem.splitScalar(u8, cpuinfo, '\n');
    while (lines.next()) |line| if (std.mem.startsWith(u8, line, "model name")) {
        host.cpu = std.mem.trim(u8, line[(std.mem.indexOfScalar(u8, line, ':') orelse continue) + 1 ..], " \t");
        break;
    };
    host.memory_mb = @floatFromInt(try process.memoryMb());
    const name = std.posix.uname();
    host.kernel = try allocator.dupe(u8, std.mem.sliceTo(&name.release, 0));
    return host;
}

pub const Result = struct {
    server: []const u8,
    /// The release or commit measured.
    version: []const u8 = "",
    host: Host = .{},
    terrain: []const u8,
    scenario: []const u8,
    players: usize,
    /// Cows summoned around the players, in the cows scenario.
    cows: usize = 0,
    /// Items summoned around or beside the player, in the item scenarios.
    items: usize = 0,
    /// TNT summoned each second, or in each cube, in the TNT scenarios.
    tnt: usize = 0,
    started_unix_s: i64,
    /// Which repetition of its scenario the run was.
    repeat: u32 = 1,
    /// From launching the server to its first answer to a status request.
    startup_s: f64,
    /// From launching the server to the first bot, logged in, holding its first chunk, and its
    /// full render distance. The first bot joins as soon as the server answers.
    first_chunk_s: f64 = 0,
    full_view_s: f64 = 0,
    /// From the first bot connecting to the last one in play.
    join_s: f64 = 0,
    /// In a join burst, how long its players took from connecting all at once.
    burst: Burst = .{},
    /// The median time from a bot entering play to it holding a full view.
    view_s: f64 = 0,
    /// From each new player's arrival where its scenario starts to it holding the view there,
    /// the median and the slowest, and how long the step waited for all of them.
    arrival_view_s: f64 = 0,
    arrival_view_max_s: f64 = 0,
    settle_s: f64 = 0,
    /// Whether the land around players ticks, checked once the window ended, in the scenarios that
    /// spread players out: none checked in the others.
    land: land.Land.Result = .{},
    travel_s: f64 = 0,
    window: Window = .{},
    peak_rss_mb: f64 = 0,
    total_disk_write_mb: f64 = 0,
    total_received_mb: f64 = 0,
    world_mb: f64 = 0,
    stop_s: f64 = 0,
    clean_stop: bool = false,
    bots: BotSummary = .{},
    /// Everything the bots received over the whole run, per player.
    traffic: TrafficSummary = .{},
    problems: []const []const u8 = &.{},
    /// The limit this step broke, which ended the run, or empty when the server kept up.
    limit: []const u8 = "",
    /// Whether the limit was the bots' own CPUs rather than the server, which leaves the most the
    /// server holds unknown beyond the steps before it.
    bot_bound: bool = false,
    /// Whether the step is the most the scenario has room for, so a ramp that kept up with it
    /// ended there.
    filled: bool = false,
    samples: []const Sample = &.{},
    /// The warp scenario's measurement, which has no steps of players.
    warp: Warp = .{},
};

pub const Warp = struct {
    /// Ticks the server was asked to run back to back, and how many it ran.
    ticks: u64 = 0,
    ran: u64 = 0,
    /// From asking for the ticks until the game time reached them.
    seconds: f64 = 0,
    ms_per_tick: f64 = 0,
    /// The server's CPU time over the warp, per tick it ran.
    cpu_ms_per_tick: f64 = 0,
    rss_mb_max: f64 = 0,
    /// Building the farm and summoning its cows, before the warp.
    build_s: f64 = 0,
    /// What the player that joined after found: the farm's cane three tall and short, and cows.
    cane_full: u64 = 0,
    cane_short: u64 = 0,
    canes: u64 = 0,
    cows_seen: u64 = 0,
    cows: u64 = 0,
    /// Cows the player found still where they were summoned, which never wandered.
    cows_unmoved: u64 = 0,
};

pub const PacketTraffic = struct { name: []const u8, count_per_player: f64, kb_per_player: f64, decoded_kb_per_player: f64 };

pub const TrafficSummary = struct {
    /// Login and configuration, registries included.
    setup_kb_per_player: f64 = 0,
    setup_decoded_kb_per_player: f64 = 0,
    play_kb_per_player: f64 = 0,
    play_decoded_kb_per_player: f64 = 0,
    /// Play packets by kind, the heaviest first.
    packets: []const PacketTraffic = &.{},
};

/// A join burst's timings, from the moment its players all connected: how long its players took
/// to get a first chunk and to hold their full view, at p50, p95 and p100, and the p100 of being
/// spawned. Each the median of the step's bursts, as one burst alone is a sample of one.
pub const Burst = struct {
    first_chunk: Spread = .{},
    view: Spread = .{},
    spawn_p100_s: f64 = 0,
    /// The share of their own CPUs the bots kept busy in the busiest burst, from its start until
    /// its players held their views.
    bot_cpu: f64 = 0,
    /// The bursts timed, short of every one where a burst failed.
    bursts: usize = 0,
    /// What each of the bursts' players received, from connecting until its burst ended, of those
    /// that held their full view. A rate would say how long the bursts took instead.
    received: Received = .{},
};

/// What players received, each on average.
pub const Received = struct {
    players: usize = 0,
    mb_per_player: f64 = 0,
    chunks_per_player: f64 = 0,
    kb_per_chunk: f64 = 0,
};

/// The bytes and chunks some bots received, summed until they are averaged.
const Traffic = struct {
    players: usize = 0,
    bytes: u64 = 0,
    chunks: u64 = 0,
    chunk_bytes: u64 = 0,

    /// Adds the bots of a group that hold their full view.
    fn add(self: *Traffic, group: []bot.Bot) void {
        for (group) |*each| {
            if (each.phase.load(.acquire) == .failed or each.counters.get(.viewed_ns) == 0) continue;
            self.players += 1;
            self.bytes += each.counters.get(.bytes_in);
            self.chunks += each.counters.get(.chunks);
            self.chunk_bytes += each.counters.get(.chunk_bytes);
        }
    }

    fn received(self: Traffic) Received {
        if (self.players == 0) return .{};
        const players: f64 = @floatFromInt(self.players);
        return .{
            .players = self.players,
            .mb_per_player = megabytes(self.bytes) / players,
            .chunks_per_player = @as(f64, @floatFromInt(self.chunks)) / players,
            .kb_per_chunk = if (self.chunks == 0) 0 else kilobytes(self.chunk_bytes) / @as(f64, @floatFromInt(self.chunks)),
        };
    }
};

/// Percentiles of how long a burst's players took, in seconds.
pub const Spread = struct {
    p50_s: f64 = 0,
    p95_s: f64 = 0,
    p100_s: f64 = 0,
};

pub const BotSummary = struct {
    joined: usize = 0,
    failed: usize = 0,
    corrections: u64 = 0,
    chunks: u64 = 0,
    chunk_bytes: u64 = 0,
    unloads: u64 = 0,
    players_seen: u64 = 0,
    entities_seen: u64 = 0,
    edits: u64 = 0,
    acks: u64 = 0,
    block_changes: u64 = 0,
    packets_received: u64 = 0,
    packets_sent: u64 = 0,
};

const Run = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    server: *Server,
    swarm: *bot.Swarm,
    started_ns: u64,
    samples: std.ArrayList(Sample) = .empty,
    phase: []const u8 = "start",
    last_sample_ns: u64 = 0,
    /// When the bench last asked the server for a tick report.
    last_query_ns: u64 = 0,
    cows: usize = 0,
    items: usize = 0,
    /// A TNT scenario's load, its count and where its player stood, and when its TNT next comes,
    /// which the bench brings through the console of every server but Lightning Rod.
    tnt_load: ?tnt.Load = null,
    tnt: usize = 0,
    tnt_centre: [3]f64 = .{ 0, 0, 0 },
    tnt_next_ns: u64 = 0,
    /// The step's new players, from `move_from`, and which the server was asked to move.
    moved: []bool = &.{},
    move_from: usize = 0,
    move_error: ?anyerror = null,
    /// The most memory the server may hold, past which the machine itself would run out, and the
    /// most it held once it went past.
    memory_limit_mb: f64 = std.math.inf(f64),
    memory_over_mb: f64 = 0,

    /// Moves each new player to where its scenario starts as soon as it joined and the server
    /// handled its first action, so players arrive a join apart, as joining ones do, the same
    /// for every server. Pumpkin kicks a player confirming its join position after a later
    /// move, and the first action is sent after that confirmation. True once each is moved or
    /// failed.
    fn joinedAndMoved(self: *Run) bool {
        const swarm = self.swarm;
        var done = true;
        for (swarm.bots[self.move_from..swarm.admitted], self.moved) |*each, *moved| {
            if (moved.* or each.phase.load(.acquire) == .failed) continue;
            if (each.counters.get(.spawned_ns) == 0 or !scenario.readyToStart(swarm.config, each)) {
                done = false;
                continue;
            }
            const spot = scenario.startSpot(swarm.config, each, swarm.bots.len) orelse {
                moved.* = true;
                continue;
            };
            if (each.counters.get(.acked_sequence) == 0) {
                done = false;
                continue;
            }
            self.server.teleport(each.label(), spot) catch |err| {
                self.move_error = err;
                return true;
            };
            moved.* = true;
        }
        return done;
    }

    /// Whether every player is where its scenario starts, holding the whole view around it.
    fn placedViewed(self: *Run) bool {
        for (self.swarm.joining()) |*each| {
            if (each.phase.load(.acquire) == .failed or each.counters.get(.placed_view_ns) == 0) return false;
        }
        return true;
    }

    /// Whether every player moved holds the whole view around where it was moved to.
    fn placedViews(self: *Run) bool {
        for (self.swarm.joining()) |*each| {
            if (each.phase.load(.acquire) == .failed or each.counters.get(.placed_ns) == 0) continue;
            if (each.counters.get(.placed_view_ns) == 0) return false;
        }
        return true;
    }

    /// Samples once a second until a condition holds or a limit passes, bringing a TNT scenario's
    /// TNT as its periods come.
    fn wait(self: *Run, limit_s: u64, comptime done: ?fn (*Run) bool) !bool {
        const until = now() + limit_s * std.time.ns_per_s;
        while (now() < until) {
            if (self.server.exited.load(.acquire)) return error.ServerExited;
            try self.feedTnt();
            if (done) |condition| if (condition(self)) return true;
            if (now() - self.last_sample_ns >= std.time.ns_per_s) {
                try self.sample();
                // Ends the step before the machine runs out, which would stop the bench with it.
                if (self.memory_over_mb > 0) return error.MemoryLimit;
            }
            if (std.mem.eql(u8, self.phase, "measure") and now() - self.last_query_ns >= tick_query_interval_ns) {
                self.last_query_ns = now();
                self.server.queryTicks() catch {};
            }
            try self.io.sleep(.fromMilliseconds(50), .awake);
        }
        return done == null;
    }

    /// Brings the TNT of every period that came, as long as a TNT scenario runs. A bench a period
    /// behind carries on from now rather than sending what it missed at once.
    fn feedTnt(self: *Run) !void {
        const load = self.tnt_load orelse return;
        if (now() < self.tnt_next_ns) return;
        const period = tnt.periodNs(load);
        self.tnt_next_ns = if (now() - self.tnt_next_ns > period) now() + period else self.tnt_next_ns + period;
        try self.server.feedTnt(load, self.tnt, self.tnt_centre);
    }

    /// Whether a TNT period is about to start, the cube about to be lit.
    fn periodStarting(self: *Run) bool {
        return now() + 100 * std.time.ns_per_ms >= self.tnt_next_ns;
    }

    fn sample(self: *Run) !void {
        self.last_sample_ns = now();
        const taken = try process.sample(self.server.pid);
        const unwritten = try process.unwritten();
        const game_time, _ = self.swarm.gameTime();
        try self.samples.append(self.allocator, .{
            .t_s = seconds(self.last_sample_ns - self.started_ns),
            .phase = self.phase,
            .cpu_s = seconds(taken.cpu_ns),
            .rss_mb = megabytes(taken.rss_bytes),
            .threads = taken.threads,
            .disk_read_mb = megabytes(taken.disk_read_bytes),
            .disk_write_mb = megabytes(taken.disk_write_bytes),
            .machine_dirty_mb = megabytes(unwritten.dirty_bytes),
            .machine_writeback_mb = megabytes(unwritten.writeback_bytes),
            .received_mb = megabytes(self.swarm.total(.bytes_in)),
            .sent_mb = megabytes(self.swarm.total(.bytes_out)),
            .game_time = game_time,
            .playing = self.swarm.count(.play),
            .chunks = self.swarm.total(.chunks),
            .ran = try threadsRan(self.allocator, self.io, self.server.pid),
            .packets = try sentKinds(self.allocator, self.swarm),
        });
        const held = megabytes(taken.rss_bytes);
        if (held > self.memory_limit_mb) self.memory_over_mb = held;
    }

    fn joined(self: *Run) bool {
        return self.swarm.reached(.spawned_ns) + self.swarm.count(.failed) == self.swarm.admitted;
    }

    fn viewed(self: *Run) bool {
        return self.swarm.reached(.viewed_ns) + self.swarm.count(.failed) == self.swarm.admitted;
    }

    fn sawFarmCows(self: *Run) bool {
        return self.swarm.total(.cows_seen) >= farm.cows;
    }

    fn sawCows(self: *Run) bool {
        return self.swarm.total(.cows_seen) >= self.cows;
    }

    fn timeHeard(self: *Run) bool {
        return self.swarm.gameTime()[1] != 0;
    }

    fn observerViewed(self: *Run) bool {
        const observer = &self.swarm.bots[0];
        return observer.phase.load(.acquire) == .failed or observer.counters.get(.viewed_ns) != 0;
    }

    fn burstChunks(self: *Run) bool {
        for (self.swarm.joining()) |*each| if (each.phase.load(.acquire) != .failed and each.counters.get(.first_chunk_ns) == 0) return false;
        return true;
    }

    fn burstViews(self: *Run) bool {
        for (self.swarm.joining()) |*each| if (each.phase.load(.acquire) != .failed and each.counters.get(.viewed_ns) == 0) return false;
        return true;
    }

    fn sawItems(self: *Run) bool {
        return loopItems(self.swarm) >= self.items;
    }

    fn arrived(self: *Run) bool {
        return self.swarm.reached(.arrived_ns) + self.swarm.count(.failed) == self.swarm.admitted;
    }
};

const limits = config.limits;

/// What a ramp's first stretch found of the server's start, for its later ones to report alike.
const Startup = struct { startup_s: f64, first_chunk_s: f64, full_view_s: f64 };

/// What a stretch of steps came to: whether every one kept up, and its server's start.
const Stretch = struct { held: bool, startup: Startup };

/// Measures one server in one scenario: the steps given and, with open counts, on from the last
/// while it keeps up, in stretches. Each stretch is a server and bots of its own with room for
/// just the stretch's most, as Lightning Rod's memory goes by its room, which a ramp sized for its
/// highest count would charge to every step.
fn measure(allocator: std.mem.Allocator, io: std.Io, root: []const u8, settings: Settings, kind: server_module.Kind, scenario_kind: scenario.Kind, steps: []const usize, results_path: []const u8, host: Host) !void {
    const room = scenario_kind.room(settings.terrain);
    if (!settings.open) {
        _ = try measureStretch(allocator, io, root, settings, kind, scenario_kind, steps, results_path, host, null, room);
        return;
    }
    var buffer: [2]usize = undefined;
    var next: []const usize = steps;
    var startup: ?Startup = null;
    while (next.len != 0) {
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        // A stretch past the first that cannot even start its server ends the ramp there, with the
        // steps before it kept.
        const last = std.mem.max(usize, next);
        const came = measureStretch(arena.allocator(), io, root, settings, kind, scenario_kind, next, results_path, host, startup, room) catch |err| {
            if (startup == null) return err;
            var ended = try blank(arena.allocator(), io, root, settings, kind, scenario_kind, host);
            place(&ended, scenario_kind, next[0]);
            ended.limit = try std.fmt.allocPrint(arena.allocator(), "the server did not start with room for {d} {s}: {s}", .{ last, scenario_kind.counted(), @errorName(err) });
            ended.problems = try arena.allocator().dupe([]const u8, &.{ended.limit});
            return append(arena.allocator(), io, results_path, ended);
        };
        if (!came.held) return;
        startup = came.startup;
        next = stretch(last, room, &buffer);
    }
}

/// A result before anything is measured, with what is the same in every one.
fn blank(allocator: std.mem.Allocator, io: std.Io, root: []const u8, settings: Settings, kind: server_module.Kind, scenario_kind: scenario.Kind, host: Host) !Result {
    return .{
        .server = @tagName(kind),
        .version = try server_module.version(kind, allocator, io, root),
        .host = host,
        .terrain = @tagName(settings.terrain),
        .scenario = @tagName(scenario_kind),
        .players = 0,
        .started_unix_s = std.Io.Clock.now(.real, io).toSeconds(),
        .repeat = settings.repeat,
        .startup_s = 0,
    };
}

/// The step's count where its scenario counts it.
fn place(result: *Result, scenario_kind: scenario.Kind, count: usize) void {
    result.players = if (scenario_kind.summons()) 1 else count;
    result.cows = if (scenario_kind == .cows) count else 0;
    result.items = if (scenario_kind.summons() and scenario_kind != .cows and scenario_kind.tntLoad() == null) count else 0;
    result.tnt = if (scenario_kind.tntLoad() != null) count else 0;
}

/// One server's steps. The server starts once, then each count in `steps` comes in turn, players
/// joining or, in the cows scenario, cows around its one player, settles and is measured, adding a
/// result for each to `results_path`, until a step breaks a limit. One step is a plain run. A step
/// that reaches `room` is the last there is.
fn measureStretch(allocator: std.mem.Allocator, io: std.Io, root: []const u8, settings: Settings, kind: server_module.Kind, scenario_kind: scenario.Kind, steps: []const usize, results_path: []const u8, host: Host, startup: ?Startup, room: usize) !Stretch {
    const summoning = scenario_kind.summons();
    const most = std.mem.max(usize, steps);
    const label = if (startup != null) try std.fmt.allocPrint(allocator, "ramp-{d}", .{steps[0]}) else if (steps.len == 1 and !settings.open) try std.fmt.allocPrint(allocator, "{d}", .{steps[0]}) else "ramp";
    const directory = try std.fmt.allocPrint(allocator, "{s}/{s}/{s}/{s}/{s}", .{ settings.out, @tagName(settings.terrain), @tagName(scenario_kind), @tagName(kind), label });
    std.Io.Dir.cwd().deleteTree(io, directory) catch {};
    var base = try blank(allocator, io, root, settings, kind, scenario_kind, host);

    if (bot.probe(config.port)) return error.PortInUse;
    const server = try Server.start(allocator, io, .{
        .kind = kind,
        .root = root,
        .directory = directory,
        .players = if (summoning) 1 else if (scenario_kind == .@"join-burst") most + 1 else most,
        // Room for the most cows, items or primed TNT, which Lightning Rod sizes its entities for.
        .cows = if (scenario_kind.tntLoad()) |load| tnt.mostPrimed(load, most) else if (summoning) most else 0,
        .cpus = settings.server_cpus.?,
        .java_heap_mb = settings.java_heap_mb,
        .terrain = settings.terrain,
    });
    const launched = server.launched_ns;
    var stopped = false;
    defer if (!stopped) {
        _ = server.stop(10) catch {};
    };
    while (!bot.probe(config.port)) {
        if (server.exited.load(.acquire)) return error.ServerExited;
        if (now() - launched > 300 * std.time.ns_per_s) return error.ServerNeverReady;
        try io.sleep(.fromMilliseconds(100), .awake);
    }
    base.startup_s = if (startup) |first| first.startup_s else seconds(now() - launched);
    try server.configure();

    var dump: ?linux.fd_t = null;
    if (settings.dump_frames) |prefix| {
        const path = try std.fmt.allocPrintSentinel(allocator, "{s}-{s}-{s}-{s}.bin", .{ prefix, @tagName(kind), @tagName(scenario_kind), label }, 0);
        dump = @intCast(linux.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644));
    }
    defer if (dump) |fd| {
        _ = linux.close(fd);
    };
    const failed_frames = openDirectory(allocator, directory);
    defer if (failed_frames) |fd| {
        _ = linux.close(fd);
    };
    // A join burst's players all join at once, a new set of them each burst, beside one player
    // that stays.
    const bursting = scenario_kind == .@"join-burst";
    var every: usize = 1;
    for (steps) |count| every += count * burst_repeats;
    const swarm = try bot.Swarm.init(allocator, .{ .port = config.port, .kind = scenario_kind, .terrain = settings.terrain, .join_interval_ns = if (bursting) 0 else settings.join_interval_ms * std.time.ns_per_ms, .read_interval_ns = settings.read_interval_us * std.time.ns_per_us, .dump = dump, .failed_frames = failed_frames }, if (summoning) 1 else if (bursting) every else most, settings.bot_threads.?);
    var run: Run = .{ .allocator = allocator, .io = io, .server = server, .swarm = swarm, .started_ns = launched, .memory_limit_mb = host.memory_mb * limits.memory_share };
    try swarm.start();
    var swarm_stopped = false;
    defer if (!swarm_stopped) swarm.stop();
    if (bursting) {
        // One player stays through every burst, which the window hears the server through, its
        // game time and its pings, as every burst's players come and go. The bursts are the rest.
        swarm.admit(1);
        if (!try run.wait(120, Run.observerViewed)) return error.ObserverNeverJoined;
        swarm.from = 1;
    }

    var last: Result = base;
    for (steps, 0..) |count, index| {
        const players = if (summoning) 1 else count;
        const cows = if (scenario_kind == .cows) count else 0;
        const item_count = if (summoning and scenario_kind != .cows and scenario_kind.tntLoad() == null) count else 0;
        const tnt_count = if (scenario_kind.tntLoad() != null) count else 0;
        std.log.info("{s} {s} on {s} terrain with {d} players{s}", .{ @tagName(kind), @tagName(scenario_kind), @tagName(settings.terrain), players, if (cows > 0) try std.fmt.allocPrint(allocator, " among {d} cows", .{cows}) else if (item_count > 0) try std.fmt.allocPrint(allocator, " and {d} items", .{item_count}) else if (tnt_count > 0) try std.fmt.allocPrint(allocator, " and {d} TNT", .{tnt_count}) else "" });
        var result = step(allocator, io, settings, &run, scenario_kind, players, cows, item_count, tnt_count, launched, base) catch |err| failed: {
            var broken = base;
            broken.players = players;
            broken.cows = cows;
            broken.items = item_count;
            broken.tnt = tnt_count;
            broken.limit = switch (err) {
                // A server gone between samples is as gone as one whose exit was seen.
                error.ServerExited, error.ProcessGone => "the server exited",
                error.MemoryLimit => try std.fmt.allocPrint(allocator, "the server held {d:.1} GB of the machine's {d:.1}", .{ run.memory_over_mb / 1024, host.memory_mb / 1024 }),
                else => @errorName(err),
            };
            broken.peak_rss_mb = run.memory_over_mb;
            broken.problems = try allocator.dupe([]const u8, &.{broken.limit});
            break :failed broken;
        };
        // Startup is the first step's of the ramp's first stretch, the same for every later one.
        if (startup) |first| {
            result.first_chunk_s = first.first_chunk_s;
            result.full_view_s = first.full_view_s;
        } else if (index == 0) {
            base.first_chunk_s = result.first_chunk_s;
            base.full_view_s = result.full_view_s;
        }
        result.filled = settings.open and count >= room;
        std.log.info("  {d:.2} cpu ms/tick, {d:.1} tps, {s} mspt, action p99 {d:.1} ms, {d:.0} MB, {d:.1} KB/s per player, {d} problems{s}{s}", .{
            result.window.cpu_ms_per_tick, result.window.tps,                          try msptText(allocator, result.window.mspt), result.window.action_p99_ms,
            result.window.rss_mb_max,      result.window.received_kb_per_s_per_player, result.problems.len,                         if (result.limit.len != 0) ", stopping: " else "",
            result.limit,
        });
        if (result.limit.len != 0 or index == steps.len - 1) {
            last = result;
            break;
        }
        try append(allocator, io, results_path, result);
    }

    // What only the end of the run tells, which goes with its last step.
    run.phase = "stop";
    swarm.stop();
    swarm_stopped = true;
    last.traffic = try traffic(allocator, swarm);
    var problems: std.ArrayList([]const u8) = .fromOwnedSlice(@constCast(last.problems));
    if (!server.exited.load(.acquire)) {
        const before_stop = try process.sample(server.pid);
        // The most any sample of the run found.
        for (run.samples.items) |entry| last.peak_rss_mb = @max(last.peak_rss_mb, entry.rss_mb);
        last.total_disk_write_mb = megabytes(before_stop.disk_write_bytes);
    }
    const ending = try server.stop(180);
    stopped = true;
    last.stop_s = ending.seconds;
    last.clean_stop = ending.clean;
    if (!ending.clean) try problems.append(allocator, "the server did not stop in time and was killed");
    for (kind.worldPaths()) |name| {
        const world = try std.fs.path.join(allocator, &.{ directory, name });
        last.world_mb += megabytes(diskUsage(allocator, io, world) catch 0);
        if (!settings.keep_worlds) std.Io.Dir.cwd().deleteTree(io, world) catch {};
    }
    if (last.world_mb == 0) try problems.append(allocator, "the server saved no world");
    last.problems = problems.items;
    try append(allocator, io, results_path, last);
    try writeJson(allocator, io, try std.fs.path.join(allocator, &.{ directory, "result.json" }), last);
    if (last.problems.len != 0) std.log.warn("the run had problems, see {s}", .{results_path});
    return .{ .held = last.limit.len == 0, .startup = startup orelse .{ .startup_s = base.startup_s, .first_chunk_s = base.first_chunk_s, .full_view_s = base.full_view_s } };
}

/// Measures how fast a server runs ticks with no one near: it builds the farm, moves its player a
/// thousand blocks away, runs the warp's ticks back to back as /tick sprint does, timed by the game
/// time that player is sent, then a player joins to check every cane grew three tall and every
/// cow is there.
/// How often the bench asks every server for a tick report while it measures: vanilla's report
/// covers the last 100 ticks, five seconds, so one every five seconds covers the window.
const tick_query_interval_ns = 5 * std.time.ns_per_s;

/// How often the bench looks at the game time its player was last sent while a warp runs: short,
/// so little of the time after it ends is timed.
const warp_poll_ms = 20;

fn measureWarp(allocator: std.mem.Allocator, io: std.Io, root: []const u8, settings: Settings, kind: server_module.Kind, results_path: []const u8, host: Host) !void {
    const directory = try std.fmt.allocPrint(allocator, "{s}/{s}/warp/{s}", .{ settings.out, @tagName(settings.terrain), @tagName(kind) });
    std.Io.Dir.cwd().deleteTree(io, directory) catch {};
    var result: Result = .{
        .server = @tagName(kind),
        .version = try server_module.version(kind, allocator, io, root),
        .host = host,
        .terrain = @tagName(settings.terrain),
        .scenario = "warp",
        .players = 0,
        .cows = farm.cows,
        .started_unix_s = std.Io.Clock.now(.real, io).toSeconds(),
        .repeat = settings.repeat,
        .startup_s = 0,
        .warp = .{ .ticks = farm.warp_ticks, .canes = farm.canes, .cows = farm.cows },
    };
    var problems: std.ArrayList([]const u8) = .empty;
    if (!kind.warps()) {
        result.limit = "the server cannot run ticks back to back";
        try problems.append(allocator, result.limit);
        result.problems = problems.items;
        try append(allocator, io, results_path, result);
        return;
    }

    if (bot.probe(config.port)) return error.PortInUse;
    const server = try Server.start(allocator, io, .{
        .kind = kind,
        .root = root,
        .directory = directory,
        // The player that timed the warp may not be gone yet from a server as the one that checks
        // the farm joins.
        .players = 2,
        .cows = 0,
        .cpus = settings.server_cpus.?,
        .java_heap_mb = settings.java_heap_mb,
        .terrain = settings.terrain,
    });
    const launched = server.launched_ns;
    var stopped = false;
    defer if (!stopped) {
        _ = server.stop(10) catch {};
    };
    while (!bot.probe(config.port)) {
        if (server.exited.load(.acquire)) return error.ServerExited;
        if (now() - launched > 300 * std.time.ns_per_s) return error.ServerNeverReady;
        try io.sleep(.fromMilliseconds(100), .awake);
    }
    result.startup_s = seconds(now() - launched);
    try server.configure();

    // A player stands in the farm while it is built, to see every block and cow come, then waits
    // out the warp far from it, timing it by the game time the server sends it.
    std.log.info("{s} warp: building the farm", .{@tagName(kind)});
    const build_start = now();
    const failed_frames = openDirectory(allocator, directory);
    defer if (failed_frames) |fd| {
        _ = linux.close(fd);
    };
    const swarm_configuration: bot.Configuration = .{ .port = config.port, .kind = .warp, .terrain = settings.terrain, .join_interval_ns = settings.join_interval_ms * std.time.ns_per_ms, .read_interval_ns = settings.read_interval_us * std.time.ns_per_us, .failed_frames = failed_frames };
    const builder = try bot.Swarm.init(allocator, swarm_configuration, 1, 1);
    var building: Run = .{ .allocator = allocator, .io = io, .server = server, .swarm = builder, .started_ns = launched, .memory_limit_mb = host.memory_mb * limits.memory_share };
    try builder.start();
    builder.admit(1);
    building.phase = "build";
    const built: anyerror!void = if (!try building.wait(120, Run.joined))
        error.BuilderNeverJoined
    else if (!try building.wait(120, Run.viewed))
        error.BuilderNeverViewed
    else
        server.buildFarm(allocator, builder);
    const away: anyerror!void = if (built) |_| moved: {
        try server.teleport(builder.bots[0].label(), farm.away_spot);
        if (!try building.wait(120, Run.placedViewed)) break :moved error.NeverViewedAway;
    } else |err| err;
    away catch |err| {
        builder.stop();
        // A server that never confirms the farm cannot warp it, which the results say rather
        // than leaving the server out.
        result.limit = switch (err) {
            error.BuilderNeverJoined => "the player that watches the farm built never joined",
            error.BuilderNeverViewed => "the player that watches the farm built had no full view",
            error.FarmNotBuilt => "the player never saw the farm's blocks",
            error.CowsNotSummoned => "the player never saw the farm's cows",
            error.NeverViewedAway => "the player moved away from the farm had no full view there",
            else => @errorName(err),
        };
        try problems.append(allocator, result.limit);
        result.problems = problems.items;
        const ending = try server.stop(180);
        stopped = true;
        result.stop_s = ending.seconds;
        result.clean_stop = ending.clean;
        try append(allocator, io, results_path, result);
        std.log.warn("{s} warp: {s}", .{ @tagName(kind), result.limit });
        return;
    };
    result.warp.build_s = seconds(now() - build_start);
    // Lighting and the fills' block updates finish before the warp, and the player is sent the
    // game time again where it waits.
    try io.sleep(.fromSeconds(5), .awake);

    // Timed by the protocol alike on every server: from asking for the sprint until the player is
    // sent a game time its ticks reached, counted from the last one it was sent before. Servers
    // send it every 20 ticks, a sprint's too, so a little of the sprint's end may go untimed
    // but none of the normal ticks after it.
    std.log.info("{s} warp: running {d} ticks", .{ @tagName(kind), farm.warp_ticks });
    const first = try process.sample(server.pid);
    var rss_max = first.rss_bytes;
    const from, const told = builder.gameTime();
    // Every server sends the game time at least once a second, which the player waited five.
    if (told == 0) {
        builder.stop();
        return error.NoGameTime;
    }
    const warp_start = now();
    try server.sprint(farm.warp_ticks);
    var finished = false;
    while (!finished) {
        if (now() - warp_start > settings.warp_limit_s * std.time.ns_per_s) break;
        try io.sleep(.fromMilliseconds(warp_poll_ms), .awake);
        if (server.exited.load(.acquire)) {
            builder.stop();
            return error.ServerExited;
        }
        finished = builder.gameTime()[0] >= from + farm.warp_ticks;
        rss_max = @max(rss_max, (try process.sample(server.pid)).rss_bytes);
    }
    const warp_end = now();
    builder.stop();
    const last = try process.sample(server.pid);
    result.warp.seconds = seconds(warp_end - warp_start);
    result.warp.rss_mb_max = megabytes(rss_max);
    if (finished) {
        result.warp.ran = farm.warp_ticks;
        result.warp.ms_per_tick = result.warp.seconds * 1000 / @as(f64, @floatFromInt(result.warp.ran));
        result.warp.cpu_ms_per_tick = @as(f64, @floatFromInt(last.cpu_ns - first.cpu_ns)) / std.time.ns_per_ms / @as(f64, @floatFromInt(result.warp.ran));
        std.log.info("  {d} ticks in {d:.1} s, {d:.3} ms/tick, {d:.3} cpu ms/tick", .{ result.warp.ran, result.warp.seconds, result.warp.ms_per_tick, result.warp.cpu_ms_per_tick });
    } else {
        result.limit = try std.fmt.allocPrint(allocator, "the ticks did not finish within {d} s", .{settings.warp_limit_s});
        try problems.append(allocator, result.limit);
    }

    // One player joins to check the farm, new to the server, which would put the one that timed
    // the warp back where it left, far from the farm.
    var check_configuration = swarm_configuration;
    check_configuration.name = "check";
    const swarm = try bot.Swarm.init(allocator, check_configuration, 1, 1);
    var run: Run = .{ .allocator = allocator, .io = io, .server = server, .swarm = swarm, .started_ns = launched, .memory_limit_mb = host.memory_mb * limits.memory_share };
    try swarm.start();
    swarm.admit(1);
    run.phase = "check";
    if (!try run.wait(120, Run.joined)) try problems.append(allocator, "the player never joined to check the farm");
    if (!try run.wait(120, Run.viewed)) try problems.append(allocator, "the player had no full view of the farm");
    _ = try run.wait(60, Run.sawFarmCows);
    swarm.stop();
    result.warp.cane_full = swarm.total(.cane_full);
    result.warp.cane_short = swarm.total(.cane_short);
    result.warp.cows_seen = swarm.total(.cows_seen);
    result.warp.cows_unmoved = swarm.total(.cows_unmoved);
    std.log.info("  the player saw {d} cows, {d} still where they were summoned", .{ result.warp.cows_seen, result.warp.cows_unmoved });
    if (result.warp.cane_full != farm.canes) try problems.append(allocator, try std.fmt.allocPrint(allocator, "{d} of {d} cane grew three tall, {d} short", .{ result.warp.cane_full, farm.canes, result.warp.cane_short }));
    if (result.warp.cows_seen != farm.cows) try problems.append(allocator, try std.fmt.allocPrint(allocator, "the player saw {d} of {d} cows", .{ result.warp.cows_seen, farm.cows }));
    for (swarm.joining()) |*each| if (each.phase.load(.acquire) == .failed)
        try problems.append(allocator, try std.fmt.allocPrint(allocator, "{s} failed: {s} {s} ({s})", .{ each.label(), @errorName(each.failure.?), each.reasonText(), each.stateText() }));
    if (result.limit.len == 0 and problems.items.len != 0) result.limit = "the farm did not grow as vanilla's does";

    result.peak_rss_mb = result.warp.rss_mb_max;
    const ending = try server.stop(180);
    stopped = true;
    result.stop_s = ending.seconds;
    result.clean_stop = ending.clean;
    for (kind.worldPaths()) |name| {
        const world = try std.fs.path.join(allocator, &.{ directory, name });
        result.world_mb += megabytes(diskUsage(allocator, io, world) catch 0);
        if (!settings.keep_worlds) std.Io.Dir.cwd().deleteTree(io, world) catch {};
    }
    result.problems = problems.items;
    try append(allocator, io, results_path, result);
    try writeJson(allocator, io, try std.fs.path.join(allocator, &.{ directory, "result.json" }), result);
    if (result.problems.len != 0) std.log.warn("the warp had problems, see {s}", .{results_path});
}

/// One step of a run: the players up to `players` join, settle and are measured, and the step
/// is checked against the limits.
fn step(allocator: std.mem.Allocator, io: std.Io, settings: Settings, run: *Run, scenario_kind: scenario.Kind, players: usize, cows: usize, item_count: usize, tnt_count: usize, launched: u64, base: Result) !Result {
    const swarm = run.swarm;
    const server = run.server;
    var result = base;
    result.players = players;
    result.cows = cows;
    result.items = item_count;
    result.tnt = tnt_count;
    var problems: std.ArrayList([]const u8) = .empty;
    // A join burst's players join in its measured window, the bursts themselves what it measures.
    const bursting = scenario_kind == .@"join-burst";
    const until = if (bursting) swarm.admitted else players;
    const newcomers = until - swarm.admitted;
    const opening = swarm.admitted == 0;
    const admitted_at = now();
    // The step's samples are kept from here on, each with its phase, not the window's alone.
    const begun = run.samples.items.len;
    swarm.admit(until);

    run.phase = "join";
    run.moved = try allocator.alloc(bool, newcomers);
    @memset(run.moved, false);
    run.move_from = until - newcomers;
    run.move_error = null;
    if (!try run.wait(newcomers * settings.join_interval_ms / 1000 + 120, Run.joinedAndMoved)) try problems.append(allocator, "not every bot joined in time");
    if (run.move_error) |err| return err;
    result.join_s = seconds(latest(swarm, .spawned_ns) -| admitted_at);
    var chunkless: usize = 0;
    var cows_missing: u64 = 0;
    if (cows > run.cows) {
        // The step's new cows around the player, before warming up, and every cow sent to it.
        run.phase = "cows";
        // Servers load the field around the player while it joins, and refuse a cow in a chunk
        // not yet loaded, so the first cows come once the player holds a full view.
        if (run.cows == 0 and !try run.wait(120, Run.viewed)) try problems.append(allocator, "the player had no full view to summon cows in");
        try server.summonCows(run.cows, cows, swarm.bots[0].origin);
        run.cows = cows;
        if (!try run.wait(120, Run.sawCows)) {
            cows_missing = cows -| swarm.total(.cows_seen);
            try problems.append(allocator, try std.fmt.allocPrint(allocator, "the player saw {d} of {d} cows", .{ swarm.total(.cows_seen), cows }));
        }
    }
    if (scenario_kind.tntLoad()) |load| if (tnt_count > run.tnt) {
        // The step's box, built again for its count, once the player holds a full view, then its
        // TNT, from now on through warming up and measuring.
        run.phase = "tnt";
        if (run.tnt == 0 and !try run.wait(120, Run.viewed)) try problems.append(allocator, "the player had no full view to build the TNT's box in");
        run.tnt_centre = swarm.bots[0].origin;
        try server.buildTnt(swarm, load, tnt_count, run.tnt_centre);
        run.tnt_load = load;
        run.tnt = tnt_count;
        run.tnt_next_ns = 0;
    };
    var items_missing: u64 = 0;
    if (item_count > run.items) {
        // The step's new items, before warming up, and every item sent to the player: the loop's
        // built first, beside the player, once it holds a full view.
        run.phase = "items";
        if (run.items == 0) {
            if (!try run.wait(120, Run.viewed)) try problems.append(allocator, "the player had no full view to summon items in");
            if (scenario_kind == .@"item-loop") try server.buildLoop(swarm, swarm.bots[0].origin);
        }
        try server.summonItems(scenario_kind == .@"item-loop", run.items, item_count, swarm.bots[0].origin);
        run.items = item_count;
        if (!try run.wait(120, Run.sawItems)) {
            items_missing = item_count -| loopItems(swarm);
            try problems.append(allocator, try std.fmt.allocPrint(allocator, "the player saw {d} of {d} items", .{ loopItems(swarm), item_count }));
        }
    }
    if (scenario_kind.travels()) {
        run.phase = "travel";
        const travel_start = now();
        if (!try run.wait(300, Run.arrived)) try problems.append(allocator, "not every bot reached its spot in time");
        result.travel_s = seconds(now() - travel_start);
    }
    if (scenario_kind.moves()) {
        // Measured once every player holds its view where it was moved to, so every server is
        // measured holding its players rather than while it loads them, however fast it loads.
        // What loading took is a result of its own.
        run.phase = "settle";
        const settle_start = now();
        if (!try run.wait(settings.view_limit_s, Run.placedViews)) try problems.append(allocator, try std.fmt.allocPrint(allocator, "not every player held its view within {d} s of arriving", .{settings.view_limit_s}));
        result.settle_s = seconds(now() - settle_start);
        const arrival = gapStats(swarm.bots[players - newcomers .. players], .placed_ns, .placed_view_ns);
        result.arrival_view_s = arrival.median;
        result.arrival_view_max_s = arrival.maximum;
    }
    run.phase = "warmup";
    // The first step also waits out a server warming up after its start, as a JVM compiling its
    // hot code, so its first count costs what that count does rather than the start.
    // A join burst has nothing to warm up: its first step, of one player, takes the server's own.
    _ = try run.wait(if (bursting) 0 else settings.warmup_s + if (opening) first_warmup_s else 0, null);
    // A chain's window starts as a cube is lit, so a window of whole periods holds whole chains,
    // the same number on every server, rather than whatever parts of them its start cut.
    if (run.tnt_load == .chain) _ = try run.wait(tnt.periodNs(.chain) / std.time.ns_per_s + 1, Run.periodStarting);
    // The window's ticks are counted from a world time the bots heard, which a server sends a
    // player a moment after it joins, as late as a second on: a join burst's first step has none
    // before it.
    _ = try run.wait(2, Run.timeHeard);

    run.phase = "measure";
    try run.sample();
    const first = run.samples.items.len - 1;
    const window_start = now();
    const first_usage = try process.sample(server.pid);
    const first_bots = try process.sample(linux.getpid());
    const first_threads = try threadTimes(allocator, io, server.pid);
    const first_time, const first_time_ns = swarm.gameTime();
    const first_received = swarm.total(.bytes_in);
    const first_sent = swarm.total(.bytes_out);
    const first_chunks = swarm.total(.chunks);
    const first_laps = swarm.total(.laps);
    const first_lap_ns = swarm.total(.lap_ns);
    const first_explosions = swarm.total(.explosions);
    const first_corrections = swarm.total(.corrections);
    const first_latency = swarm.latency(.ping);
    const first_actions = swarm.latency(.action);
    run.last_query_ns = now();
    if (bursting) chunkless = try joinBursts(allocator, run, settings, players, &problems, &result) else _ = try run.wait(settings.measure_s, null);
    try run.sample();
    const window_end = now();
    const last_usage = try process.sample(server.pid);
    const last_bots = try process.sample(linux.getpid());
    const last_threads = try threadTimes(allocator, io, server.pid);
    const last_time, const last_time_ns = swarm.gameTime();
    const last_latency = swarm.latency(.ping);
    const last_actions = swarm.latency(.action);
    // The last report, which covers the window's last ticks, a moment after its end.
    try server.queryTicks();
    try io.sleep(.fromMilliseconds(500), .awake);

    const window = &result.window;
    window.seconds = seconds(window_end - window_start);
    window.tps = if (last_time_ns > first_time_ns and last_time > first_time) @as(f64, @floatFromInt(last_time - first_time)) / seconds(last_time_ns - first_time_ns) else 0;
    const ticks = if (window.tps > 0) window.tps * window.seconds else 20 * window.seconds;
    window.cpu_ms_per_tick = @as(f64, @floatFromInt(last_usage.cpu_ns - first_usage.cpu_ns)) / std.time.ns_per_ms / ticks;
    window.cpu_cores = seconds(last_usage.cpu_ns - first_usage.cpu_ns) / window.seconds;
    window.bot_cpu = seconds(last_bots.cpu_ns - first_bots.cpu_ns) / window.seconds / @as(f64, @floatFromInt(cpuCount(settings.bot_cpus.?)));
    window.threads = try threadBreakdown(allocator, first_threads, last_threads, ticks);
    if (server.options.kind.tickThread()) |name| window.tick_thread_cpu_ms_per_tick = threadMs(first_threads, last_threads, name, ticks);
    window.mspt = reportedTicks(server, window_start, window_end + std.time.ns_per_s);
    for (run.samples.items[first..]) |entry| {
        window.rss_mb_mean += entry.rss_mb;
        window.rss_mb_max = @max(window.rss_mb_max, entry.rss_mb);
    }
    window.rss_mb_mean /= @floatFromInt(run.samples.items.len - first);
    window.received_kb_per_s = kilobytes(swarm.total(.bytes_in) - first_received) / window.seconds;
    window.received_kb_per_s_per_player = window.received_kb_per_s / @as(f64, @floatFromInt(players));
    window.sent_kb_per_s = kilobytes(swarm.total(.bytes_out) - first_sent) / window.seconds;
    window.chunks_per_s = @as(f64, @floatFromInt(swarm.total(.chunks) - first_chunks)) / window.seconds;
    // How fast the tracers came round the loop, one lap of its length each.
    const laps = swarm.total(.laps) - first_laps;
    if (laps > 0) window.item_blocks_per_s = @as(f64, @floatFromInt(laps * items_module.loop_length)) / seconds(swarm.total(.lap_ns) - first_lap_ns);
    if (tnt_count > 0) window.explosions_per_s = @as(f64, @floatFromInt(swarm.total(.explosions) - first_explosions)) / window.seconds;
    window.disk_read_mb = megabytes(last_usage.disk_read_bytes - first_usage.disk_read_bytes);
    window.disk_write_mb = megabytes(last_usage.disk_write_bytes - first_usage.disk_write_bytes);
    var pings: [bot.Latency.buckets]u64 = undefined;
    for (&pings, first_latency, last_latency) |*count, before, after| count.* = after - before;
    window.pings = 0;
    for (pings) |count| window.pings += count;
    window.ping_p50_ms = percentile(&pings, window.pings, 0.50);
    window.ping_p99_ms = percentile(&pings, window.pings, 0.99);
    var actions: [bot.Latency.buckets]u64 = undefined;
    for (&actions, first_actions, last_actions) |*count, before, after| count.* = after - before;
    window.actions = 0;
    for (actions) |count| window.actions += count;
    window.action_p50_ms = percentile(&actions, window.actions, 0.50);
    window.action_p99_ms = percentile(&actions, window.actions, 0.99);
    if (window.tps == 0) try problems.append(allocator, "no world time reached the bots, so ticks per second is unknown");
    if (window.actions == 0) try problems.append(allocator, "no placed block was shown, so the delay players feel is unknown");

    result.view_s = try medianGap(allocator, swarm, .spawned_ns, .viewed_ns);
    result.first_chunk_s = seconds(earliest(swarm, .first_chunk_ns) -| launched);
    result.full_view_s = seconds(earliest(swarm, .viewed_ns) -| launched);
    result.bots = summarize(swarm);
    result.total_received_mb = megabytes(swarm.total(.bytes_in));
    result.peak_rss_mb = window.rss_mb_max;
    if (land.distance(scenario_kind)) |chunks| {
        run.phase = "land";
        result.land = try server.checkLand(swarm, swarm.bots[0..players], chunks);
        if (result.land.ticking != result.land.checked) try problems.append(allocator, try std.fmt.allocPrint(allocator, "land ticking around {d} of {d} checked players: of {d} sand set {d} chunks out, {d} shown and {d} fell", .{ result.land.ticking, result.land.checked, result.land.cells, chunks, result.land.shown, result.land.fell }));
    }
    try check(allocator, swarm, scenario_kind, &problems);
    result.problems = problems.items;

    // The first limit the step broke, in order of how plainly it is the server's.
    // A join burst stalls any server while it lasts, so its limit is the burst itself: every
    // player connected and sent a first chunk in time. Its ticks and the staying player's actions
    // are measured all the same.
    const failed = swarm.count(.failed);
    var viewless: usize = 0;
    for (swarm.joining()) |*each| viewless += @intFromBool(each.phase.load(.acquire) != .failed and !scenario_kind.heldView(&each.counters));
    const corrections = swarm.total(.corrections) - first_corrections;
    // Items never despawn or merge in a run, and the player is the only other entity, so any
    // entity removed but the tracers it picked up is an item the server lost.
    const items_removed = if (item_count > 0) swarm.total(.entities_removed) -| swarm.total(.tracer_pickups) else 0;
    const broken: []const u8 = if (failed != 0)
        try std.fmt.allocPrint(allocator, "{d} {s} disconnected", .{ failed, if (failed == 1) "player was" else "players were" })
    else if (!bursting and window.tps < limits.tps)
        try std.fmt.allocPrint(allocator, "{d:.1} TPS", .{window.tps})
        // The world time a player is sent counts the ticks of the part of the world around it alone
        // on a server that ticks regions apart (Folia), which keeps time while a region further off
        // falls behind. The ticks the server reports, its busiest region's, are held to the same 20
        // a second, which a server ticking one world falls under as its TPS does.
    else if (!bursting and window.mspt.reports != 0 and window.mspt.mean_ms > limits.mspt)
        try std.fmt.allocPrint(allocator, "mspt {d:.1}", .{window.mspt.mean_ms})
    else if (!bursting and window.actions != 0 and window.action_p99_ms > limits.action_p99_ms)
        try std.fmt.allocPrint(allocator, "placed block shown p99 {d:.0} ms", .{window.action_p99_ms})
    else if (chunkless != 0)
        try std.fmt.allocPrint(allocator, "{d} {s} no first chunk within {d} s", .{ chunkless, if (chunkless == 1) "player got" else "players got", burst_limit_s })
    else if (cows_missing != 0)
        try std.fmt.allocPrint(allocator, "the player never got {d} cows", .{cows_missing})
    else if (items_missing != 0)
        try std.fmt.allocPrint(allocator, "the player never got {d} items", .{items_missing})
    else if (items_removed != 0)
        try std.fmt.allocPrint(allocator, "the server removed {d} items", .{items_removed})
    else if (scenario_kind == .@"item-loop" and window.item_blocks_per_s < limits.item_blocks_per_s)
        try std.fmt.allocPrint(allocator, "the items stopped flowing, {d:.2} blocks a second", .{window.item_blocks_per_s})
    else if (tnt_count > 0 and window.explosions_per_s == 0)
        "the server set off none of its TNT"
    else if (viewless != 0)
        try std.fmt.allocPrint(allocator, "{d} {s} no full view", .{ viewless, if (viewless == 1) "player had" else "players had" })
    else if (result.land.ticking != result.land.checked)
        try std.fmt.allocPrint(allocator, "land ticking around {d} of {d} checked players", .{ result.land.ticking, result.land.checked })
    else if (corrections != 0)
        try std.fmt.allocPrint(allocator, "players moved back {d} times", .{corrections})
    else
        "";
    // Bots too busy could have broken any of the others themselves, which leaves the step
    // inconclusive, but what else broke is kept with it, as it may still be the server's. Bots
    // that fall behind for good delay what they time without bound, seconds and more.
    // A join burst's bots are busiest in the burst itself, which the window, with the leaving
    // between bursts, averages away.
    const busy = @max(window.bot_cpu, result.burst.bot_cpu);
    result.bot_bound = busy >= limits.bot_cpu;
    result.limit = if (!result.bot_bound)
        broken
    else if (broken.len == 0)
        try std.fmt.allocPrint(allocator, "the bots were {d:.0}% busy, too busy to measure the server", .{busy * 100})
    else
        try std.fmt.allocPrint(allocator, "the bots were {d:.0}% busy, too busy to measure the server, and {s}", .{ busy * 100, broken });
    result.samples = run.samples.items[begun..];
    return result;
}

/// The round trip a share of pings came back within, in milliseconds, from the middle of its
/// bucket.
fn percentile(counts: []const u64, total: u64, share: f64) f64 {
    if (total == 0) return 0;
    const wanted: u64 = @intFromFloat(@ceil(@as(f64, @floatFromInt(total)) * share));
    var seen: u64 = 0;
    for (counts, 0..) |count, index| {
        seen += count;
        if (seen >= wanted) return bot.Latency.milliseconds(index);
    }
    return bot.Latency.milliseconds(counts.len - 1);
}

/// CPUs in a list like 0-3,8.
fn cpuCount(list: []const u8) usize {
    var count: usize = 0;
    var ranges = std.mem.tokenizeScalar(u8, list, ',');
    while (ranges.next()) |range| {
        const dash = std.mem.indexOfScalar(u8, range, '-') orelse {
            count += 1;
            continue;
        };
        const low = std.fmt.parseInt(usize, range[0..dash], 10) catch continue;
        const high = std.fmt.parseInt(usize, range[dash + 1 ..], 10) catch continue;
        count += high - low + 1;
    }
    return @max(1, count);
}

test "cpu lists count every cpu" {
    try std.testing.expectEqual(@as(usize, 5), cpuCount("0-3,8"));
    try std.testing.expectEqual(@as(usize, 1), cpuCount("2"));
}

/// What the bots must have seen for a run to count: everyone in, a full view each, the server
/// never pulling anyone back, and whatever the scenario asks for.
fn check(allocator: std.mem.Allocator, swarm: *bot.Swarm, kind: scenario.Kind, problems: *std.ArrayList([]const u8)) !void {
    const players = swarm.joining().len;
    for (swarm.joining()) |*each| {
        const counters = &each.counters;
        if (each.phase.load(.acquire) == .failed) {
            try problems.append(allocator, try std.fmt.allocPrint(allocator, "{s} failed: {s} {s} ({s})", .{ each.label(), @errorName(each.failure.?), each.reasonText(), each.stateText() }));
            continue;
        }
        if (!kind.heldView(counters)) {
            const at = counters.get(.view_missing_at);
            try problems.append(allocator, try std.fmt.allocPrint(allocator, "{s} got {d} chunks, short of a full view by {d}, as at {d},{d} from its own", .{ each.label(), counters.get(.chunks), counters.get(.view_missing), @as(i8, @bitCast(@as(u8, @truncate(at >> 8)))), @as(i8, @bitCast(@as(u8, @truncate(at)))) }));
        }
        if (counters.get(.corrections) != 0) try problems.append(allocator, try std.fmt.allocPrint(allocator, "{s} was moved back {d} times", .{ each.label(), counters.get(.corrections) }));
        // A burst's players are gone again long before the server would ask one.
        if (kind != .@"join-burst" and counters.get(.keepalives) == 0) try problems.append(allocator, try std.fmt.allocPrint(allocator, "{s} got no keep alive", .{each.label()}));
        switch (kind) {
            .idle, .wander => if (counters.get(.players_seen) + 1 < players)
                try problems.append(allocator, try std.fmt.allocPrint(allocator, "{s} saw {d} of {d} other players", .{ each.label(), counters.get(.players_seen), players - 1 })),
            .spread, .build => if (counters.get(.arrived_ns) == 0) try problems.append(allocator, try std.fmt.allocPrint(allocator, "{s} never reached its spot", .{each.label()})),
            // Measured when the cows were summoned, before warming up.
            .explore, .cows, .warp, .items, .@"item-loop", .@"join-burst", .@"tnt-water", .@"tnt-chain" => {},
        }
        // Servers acknowledge every edit up to a sequence, often several at once, so the newest
        // acknowledged sequence must keep within a second of the newest edit sent.
        if (kind == .build and counters.get(.acked_sequence) + 20 < @as(u64, @intCast(each.sequence)))
            try problems.append(allocator, try std.fmt.allocPrint(allocator, "{s} had edits acknowledged up to {d} of {d}", .{ each.label(), counters.get(.acked_sequence), each.sequence }));
        if (kind == .build and counters.get(.block_changes) == 0)
            try problems.append(allocator, try std.fmt.allocPrint(allocator, "{s} saw no block change", .{each.label()}));
        if (kind == .explore) {
            // A bot flying a block a tick into new terrain needs a new column of chunks every 16 ticks.
            const expected = scenario.viewChunks() + each.ticks / 16 * (2 * scenario.view_distance) / 2;
            if (counters.get(.chunks) < expected) try problems.append(allocator, try std.fmt.allocPrint(allocator, "{s} got {d} chunks while exploring, expected at least {d}", .{ each.label(), counters.get(.chunks), expected }));
        }
    }
}

fn summarize(swarm: *bot.Swarm) BotSummary {
    return .{
        .joined = swarm.reached(.joined_ns),
        .failed = swarm.count(.failed),
        .corrections = swarm.total(.corrections),
        .chunks = swarm.total(.chunks),
        .chunk_bytes = swarm.total(.chunk_bytes),
        .unloads = swarm.total(.unloads),
        .players_seen = swarm.total(.players_seen),
        .entities_seen = swarm.total(.entities_seen),
        .edits = swarm.total(.edits),
        .acks = swarm.total(.acks),
        .block_changes = swarm.total(.block_changes),
        .packets_received = swarm.total(.packets_in),
        .packets_sent = swarm.total(.packets_out),
    };
}

/// The first time any bot reached a mark, or zero when none did.
fn earliest(swarm: *bot.Swarm, counter: bot.Counter) u64 {
    var value: u64 = std.math.maxInt(u64);
    for (swarm.bots) |*each| {
        const at = each.counters.get(counter);
        if (at != 0) value = @min(value, at);
    }
    return if (value == std.math.maxInt(u64)) 0 else value;
}

fn latest(swarm: *bot.Swarm, counter: bot.Counter) u64 {
    var value: u64 = 0;
    for (swarm.bots) |*each| value = @max(value, each.counters.get(counter));
    return value;
}

fn reportedTicks(server: *Server, from_ns: u64, to_ns: u64) Mspt {
    var reports: [256]server_module.TickReport = undefined;
    const count = server.tickReports(from_ns, to_ns, &reports);
    if (count == 0) return .{};
    var mspt: Mspt = .{ .source = if (reports[0].percentiles) "tick query" else "region report", .reports = count };
    for (reports[0..count]) |entry| {
        mspt.mean_ms += entry.mean_ms;
        mspt.p99_ms = @max(mspt.p99_ms, entry.p99_ms);
    }
    mspt.mean_ms /= @floatFromInt(count);
    return mspt;
}

/// The mean and p99 tick time as the log shows them, n/a where the server reported none.
fn msptText(allocator: std.mem.Allocator, mspt: Mspt) ![]const u8 {
    if (std.mem.eql(u8, mspt.source, "none")) return "n/a";
    if (std.mem.eql(u8, mspt.source, "region report")) return std.fmt.allocPrint(allocator, "{d:.2} (p99 n/a)", .{mspt.mean_ms});
    return std.fmt.allocPrint(allocator, "{d:.2} (p99 {d:.2})", .{ mspt.mean_ms, mspt.p99_ms });
}

/// CPU per tick of the one thread named `name`, null where none or more than one has it.
fn threadMs(first: []const ThreadTime, last: []const ThreadTime, name: []const u8, ticks: f64) ?f64 {
    var found: ?u64 = null;
    for (last) |thread| {
        if (!std.mem.eql(u8, thread.name, name)) continue;
        if (found != null) return null;
        var before: u64 = 0;
        for (first) |earlier| if (earlier.id == thread.id) {
            before = earlier.ticks;
        };
        found = thread.ticks -| before;
    }
    return @as(f64, @floatFromInt((found orelse return null) * 10)) / ticks;
}

/// The loop's items the player was sent, but the tracers it dropped.
fn loopItems(swarm: *bot.Swarm) u64 {
    return swarm.total(.items_seen) -| swarm.total(.tracer_drops);
}

const ThreadTime = struct { id: u32, name: []const u8, ticks: u64 };

fn threadTimes(allocator: std.mem.Allocator, io: std.Io, pid: linux.pid_t) ![]const ThreadTime {
    var list: std.ArrayList(ThreadTime) = .empty;
    const path = try std.fmt.allocPrint(allocator, "/proc/{d}/task", .{pid});
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        const id = std.fmt.parseInt(u32, entry.name, 10) catch continue;
        var buffer: [1024]u8 = undefined;
        const read = process.readProc(try std.fmt.allocPrintSentinel(allocator, "/proc/{d}/task/{s}/stat", .{ pid, entry.name }, 0), &buffer) catch continue;
        const stat = try allocator.dupe(u8, read);
        const open = std.mem.indexOfScalar(u8, stat, '(') orelse continue;
        const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse continue;
        var fields = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
        var index: usize = 3;
        var ticks: u64 = 0;
        while (fields.next()) |field| : (index += 1) {
            if (index == 14 or index == 15) ticks += std.fmt.parseInt(u64, field, 10) catch 0;
            if (index == 15) break;
        }
        try list.append(allocator, .{ .id = id, .name = stat[open + 1 .. close], .ticks = ticks });
    }
    return list.items;
}

/// CPU per tick by kind of thread, numbered pools folded together, busiest first.
fn threadBreakdown(allocator: std.mem.Allocator, first: []const ThreadTime, last: []const ThreadTime, ticks: f64) ![]const ThreadCpu {
    var groups: std.StringArrayHashMapUnmanaged(u64) = .empty;
    for (last) |thread| {
        var before: u64 = 0;
        for (first) |earlier| if (earlier.id == thread.id) {
            before = earlier.ticks;
        };
        const name = std.mem.trimEnd(u8, thread.name, "0123456789-#_ ");
        const entry = try groups.getOrPutValue(allocator, if (name.len == 0) thread.name else name, 0);
        entry.value_ptr.* += thread.ticks -| before;
    }
    var list: std.ArrayList(ThreadCpu) = .empty;
    var iterator = groups.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.* == 0) continue;
        try list.append(allocator, .{ .name = entry.key_ptr.*, .ms_per_tick = @as(f64, @floatFromInt(entry.value_ptr.* * 10)) / ticks });
    }
    std.mem.sort(ThreadCpu, list.items, {}, struct {
        fn busier(_: void, a: ThreadCpu, b: ThreadCpu) bool {
            return a.ms_per_tick > b.ms_per_tick;
        }
    }.busier);
    return list.items[0..@min(list.items.len, 12)];
}

fn diskUsage(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !u64 {
    std.Io.Dir.cwd().access(io, path, .{}) catch return 0;
    const result = try std.process.run(allocator, io, .{ .argv = &.{ "du", "-sb", path } });
    if (result.term != .exited or result.term.exited != 0) return 0;
    var words = std.mem.tokenizeAny(u8, result.stdout, " \t\n");
    return std.fmt.parseInt(u64, words.next() orelse return 0, 10);
}

fn writeJson(allocator: std.mem.Allocator, io: std.Io, path: []const u8, value: anytype) !void {
    var output: std.Io.Writer.Allocating = .init(allocator);
    try std.json.Stringify.value(value, .{ .whitespace = .indent_1 }, &output.writer);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = output.written() });
}

fn append(allocator: std.mem.Allocator, io: std.Io, path: []const u8, result: Result) !void {
    var output: std.Io.Writer.Allocating = .init(allocator);
    try std.json.Stringify.value(result, .{}, &output.writer);
    try output.writer.writeByte('\n');
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
    defer file.close(io);
    const end = try file.length(io);
    try file.writePositionalAll(io, output.written(), end);
}

fn seconds(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_s;
}

fn megabytes(bytes: u64) f64 {
    return @as(f64, @floatFromInt(bytes)) / (1024 * 1024);
}

fn kilobytes(bytes: u64) f64 {
    return @as(f64, @floatFromInt(bytes)) / 1024;
}

test {
    _ = bot;
    _ = scenario;
    _ = server_module;
    _ = process;
    _ = @import("cfb8.zig");
    _ = @import("tile.zig");
    _ = @import("items.zig");
    _ = tnt;
    _ = @import("charts.zig");
    _ = @import("report.zig");
}

test "thread times cover the threads of a process" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const threads = try threadTimes(arena.allocator(), std.testing.io, linux.getpid());
    try std.testing.expect(threads.len >= 1);
    var burned: u64 = 0;
    const started = now();
    while (now() - started < 50 * std.time.ns_per_ms) burned +%= 1;
    std.mem.doNotOptimizeAway(burned);
    const later = try threadTimes(arena.allocator(), std.testing.io, linux.getpid());
    const breakdown = try threadBreakdown(arena.allocator(), threads, later, 1);
    try std.testing.expect(breakdown.len >= 1);
}

/// The median time between two moments of each bot, over the bots that saw both.
fn medianGap(allocator: std.mem.Allocator, swarm: *bot.Swarm, from: bot.Counter, to: bot.Counter) !f64 {
    var gaps: std.ArrayList(u64) = .empty;
    for (swarm.bots) |*each| {
        const start = each.counters.get(from);
        const end = each.counters.get(to);
        if (start != 0 and end >= start) try gaps.append(allocator, end - start);
    }
    if (gaps.items.len == 0) return 0;
    std.mem.sort(u64, gaps.items, {}, std.sort.asc(u64));
    return seconds(gaps.items[gaps.items.len / 2]);
}

/// A join burst's step, in its measured window: `burst_repeats` times, the last players leave and
/// `players` join all at once, each burst timed from the moment they connected, and the bots' own
/// CPU over it. A burst some player of which failed, or got no first chunk, is the last. Returns
/// how many players of the last burst got none.
fn joinBursts(allocator: std.mem.Allocator, run: *Run, settings: Settings, players: usize, problems: *std.ArrayList([]const u8), result: *Result) !usize {
    const swarm = run.swarm;
    // Each burst's spawn p100, then first chunk and full view at p50, p95 and p100.
    var timings: [7][burst_repeats]f64 = undefined;
    var bot_cpu: f64 = 0;
    var taken: Traffic = .{};
    var chunkless: usize = 0;
    var done: usize = 0;
    while (done < burst_repeats) {
        // The last players gone first, so every burst joins an empty server.
        if (swarm.admitted > 0) {
            run.phase = "leave";
            swarm.release();
            _ = try run.wait(burst_leave_s, null);
        }
        run.phase = "burst";
        const bots_before = try process.sample(linux.getpid());
        const started = now();
        swarm.admit(swarm.admitted + players);
        if (!try run.wait(burst_limit_s, Run.burstChunks)) try problems.append(allocator, try std.fmt.allocPrint(allocator, "not every player of a burst got a first chunk within {d} s", .{burst_limit_s}));
        _ = try run.wait(settings.view_limit_s, Run.burstViews);
        const bots_after = try process.sample(linux.getpid());
        const burst = swarm.joining();
        taken.add(burst);
        const chunk = percentiles(burst, .admitted_ns, .first_chunk_ns);
        const view = percentiles(burst, .admitted_ns, .viewed_ns);
        for ([_]f64{ percentiles(burst, .admitted_ns, .spawned_ns).p100_s, chunk.p50_s, chunk.p95_s, chunk.p100_s, view.p50_s, view.p95_s, view.p100_s }, 0..) |value, at| timings[at][done] = value;
        bot_cpu = @max(bot_cpu, seconds(bots_after.cpu_ns - bots_before.cpu_ns) / seconds(now() - started) / @as(f64, @floatFromInt(cpuCount(settings.bot_cpus.?))));
        done += 1;
        for (burst) |*each| chunkless += @intFromBool(each.phase.load(.acquire) != .failed and each.counters.get(.first_chunk_ns) == 0);
        if (chunkless != 0 or swarm.count(.failed) != 0) break;
    }
    result.burst = .{
        .spawn_p100_s = median(timings[0][0..done]),
        .first_chunk = .{ .p50_s = median(timings[1][0..done]), .p95_s = median(timings[2][0..done]), .p100_s = median(timings[3][0..done]) },
        .view = .{ .p50_s = median(timings[4][0..done]), .p95_s = median(timings[5][0..done]), .p100_s = median(timings[6][0..done]) },
        .bot_cpu = bot_cpu,
        .bursts = done,
        .received = taken.received(),
    };
    return chunkless;
}

/// p50, p95 and p100 of the gap between two moments of each of these bots that has both: the
/// value a share of them took no longer than, of the gaps in order.
fn percentiles(group: []bot.Bot, from: bot.Counter, to: bot.Counter) Spread {
    var gaps: [4096]u64 = undefined;
    var count: usize = 0;
    for (group) |*each| {
        const start = each.counters.get(from);
        const end = each.counters.get(to);
        if (start == 0 or end < start or count == gaps.len) continue;
        gaps[count] = end - start;
        count += 1;
    }
    if (count == 0) return .{};
    std.mem.sort(u64, gaps[0..count], {}, std.sort.asc(u64));
    const at = struct {
        fn share(sorted: []const u64, p: f64) f64 {
            const index: usize = @intFromFloat(@ceil(p * @as(f64, @floatFromInt(sorted.len))));
            return seconds(sorted[@max(index, 1) - 1]);
        }
    }.share;
    return .{ .p50_s = at(gaps[0..count], 0.50), .p95_s = at(gaps[0..count], 0.95), .p100_s = at(gaps[0..count], 1.0) };
}

/// The middle of a few values, the lower middle of an even count.
fn median(values: []f64) f64 {
    if (values.len == 0) return 0;
    std.mem.sort(f64, values, {}, std.sort.asc(f64));
    return values[(values.len - 1) / 2];
}

test "percentiles of a burst are the gaps a share of its players took no longer than" {
    var input: [16]u8 = undefined;
    var output: [16]u8 = undefined;
    var group: [20]bot.Bot = undefined;
    for (&group, 0..) |*each, index| {
        each.* = .{ .index = @intCast(index), .input = &input, .output = &output, .random = .init(0) };
        each.counters.set(.admitted_ns, 1000);
        each.counters.set(.viewed_ns, 1000 + (index + 1) * std.time.ns_per_ms);
    }
    const spread = percentiles(&group, .admitted_ns, .viewed_ns);
    try std.testing.expectApproxEqAbs(@as(f64, 0.010), spread.p50_s, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.019), spread.p95_s, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.020), spread.p100_s, 1e-9);
}
test "what a burst's players received averages those that hold their view alone" {
    var input: [16]u8 = undefined;
    var output: [16]u8 = undefined;
    var group: [3]bot.Bot = undefined;
    for (&group, 0..) |*each, index| {
        each.* = .{ .index = @intCast(index), .input = &input, .output = &output, .random = .init(0) };
        each.counters.set(.bytes_in, (index + 1) * 1024 * 1024);
        each.counters.set(.chunks, 4);
        each.counters.set(.chunk_bytes, 8 * 1024);
        each.counters.set(.viewed_ns, 1);
    }
    // One that never held its view, whose bytes are not a join's.
    group[2].counters.set(.viewed_ns, 0);
    var taken: Traffic = .{};
    taken.add(&group);
    const received = taken.received();
    try std.testing.expectEqual(@as(usize, 2), received.players);
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), received.mb_per_player, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 4), received.chunks_per_player, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 2), received.kb_per_chunk, 1e-9);
    try std.testing.expectEqual(@as(usize, 0), (Traffic{}).received().players);
}

test "the median of bursts is the middle one, the lower of two" {
    var three = [_]f64{ 3, 1, 2 };
    try std.testing.expectEqual(@as(f64, 2), median(&three));
    var two = [_]f64{ 4, 1 };
    try std.testing.expectEqual(@as(f64, 1), median(&two));
}

/// The median and the slowest gap between two moments of each of these bots that has both.
fn gapStats(group: []bot.Bot, from: bot.Counter, to: bot.Counter) struct { median: f64, maximum: f64 } {
    var gaps: [1024]u64 = undefined;
    var count: usize = 0;
    for (group) |*each| {
        const start = each.counters.get(from);
        const end = each.counters.get(to);
        if (start == 0 or end < start or count == gaps.len) continue;
        gaps[count] = end - start;
        count += 1;
    }
    if (count == 0) return .{ .median = 0, .maximum = 0 };
    std.mem.sort(u64, gaps[0..count], {}, std.sort.asc(u64));
    return .{ .median = seconds(gaps[count / 2]), .maximum = seconds(gaps[count - 1]) };
}

fn traffic(allocator: std.mem.Allocator, swarm: *bot.Swarm) !TrafficSummary {
    const players: f64 = @floatFromInt(swarm.joining().len);
    var summary: TrafficSummary = .{};
    var totals: [256]bot.Traffic = @splat(.{});
    for (swarm.workers) |*each| {
        summary.setup_kb_per_player += kilobytes(each.setup.wire_bytes) / players;
        summary.setup_decoded_kb_per_player += kilobytes(each.setup.decoded_bytes) / players;
        for (&totals, each.play) |*total, kind| {
            total.count += kind.count;
            total.wire_bytes += kind.wire_bytes;
            total.decoded_bytes += kind.decoded_bytes;
        }
    }
    var packets: std.ArrayList(PacketTraffic) = .empty;
    for (totals, 0..) |total, id| {
        if (total.count == 0) continue;
        summary.play_kb_per_player += kilobytes(total.wire_bytes) / players;
        summary.play_decoded_kb_per_player += kilobytes(total.decoded_bytes) / players;
        try packets.append(allocator, .{
            .name = bot.playPacketName(id),
            .count_per_player = @as(f64, @floatFromInt(total.count)) / players,
            .kb_per_player = kilobytes(total.wire_bytes) / players,
            .decoded_kb_per_player = kilobytes(total.decoded_bytes) / players,
        });
    }
    std.mem.sort(PacketTraffic, packets.items, {}, struct {
        fn heavier(_: void, a: PacketTraffic, b: PacketTraffic) bool {
            return a.kb_per_player > b.kb_per_player;
        }
    }.heavier);
    summary.packets = packets.items;
    return summary;
}

/// Joins bots to a server already running on this machine, as a run would, and keeps them playing
/// their scenario until stopped, saying every five seconds how they fare and why any left, so
/// someone logged in beside them can watch them play.
fn bots(allocator: std.mem.Allocator, io: std.Io, settings: Settings) !void {
    const kind = settings.scenario orelse return usage();
    if (settings.players.len != 1 or settings.players[0] == 0) return usage();
    const players = settings.players[0];
    if (!bot.probe(settings.port)) {
        std.log.err("nothing is listening on port {d}", .{settings.port});
        return error.NothingListening;
    }
    const swarm = try bot.Swarm.init(allocator, .{ .port = settings.port, .kind = kind, .terrain = settings.terrain, .join_interval_ns = settings.join_interval_ms * std.time.ns_per_ms, .read_interval_ns = settings.read_interval_us * std.time.ns_per_us }, players, settings.bot_threads.?);
    try swarm.start();
    defer swarm.stop();
    swarm.admit(players);
    std.log.info("{d} bots joining port {d} to {s}: {s}", .{ players, settings.port, @tagName(kind), kind.description() });
    const reported = try allocator.alloc(bool, players);
    @memset(reported, false);
    while (true) {
        try io.sleep(.fromSeconds(5), .awake);
        for (swarm.bots, reported) |*each, *told| {
            if (told.* or each.phase.load(.acquire) != .failed) continue;
            told.* = true;
            std.log.warn("{s} left: {s}", .{ each.label(), each.reasonText() });
        }
        std.log.info("{d} of {d} spawned, {d} with a full view, {d} left, {d} chunks, moved back {d} times", .{
            swarm.reached(.spawned_ns), players,                   swarm.reached(.viewed_ns), swarm.count(.failed),
            swarm.total(.chunks),       swarm.total(.corrections),
        });
        if (swarm.count(.failed) == players) return error.EveryBotLeft;
    }
}

/// Seconds the first step of a run settles beyond the others.
const first_warmup_s: u64 = 30;

/// How long a join burst waits for the last step's players to be gone before the next join.
const burst_leave_s: u64 = 5;
/// Bursts a join burst's step takes, its timings the median of them.
const burst_repeats = 3;
/// How long a join burst gives every player for its first chunk, past which the burst is more than
/// the server can take.
const burst_limit_s: u64 = 60;

/// Generates a world runs start from with the server given, and reports its size.
fn pregen(allocator: std.mem.Allocator, io: std.Io, root: []const u8, settings: Settings) !void {
    const kind = settings.server orelse .vanilla;
    const directory = try pregen_module.generate(allocator, io, root, .{
        .kind = kind,
        .terrain = settings.terrain,
        .radius = settings.radius,
        .dimension = settings.dimension,
        .cpus = settings.server_cpus.?,
        .java_heap_mb = settings.java_heap_mb,
    });
    const world = try std.fs.path.join(allocator, &.{ directory, kind.worldPaths()[0] });
    std.log.info("world of {d:.0} MB in {s}", .{ megabytes(try diskUsage(allocator, io, world)), world });
}

/// Copies a server's pregenerated tile out into the grid of a tiled world, in place, and reports
/// its size.
fn tileWorld(allocator: std.mem.Allocator, io: std.Io, settings: Settings) !void {
    const kind = settings.server orelse .vanilla;
    const directory = try server_module.Terrain.tiled.directory(allocator, @tagName(kind));
    try @import("tile.zig").tile(allocator, io, directory, switch (kind) {
        .vanilla => .vanilla,
        .steel => .steel,
        else => return usage(),
    });
    const world = try std.fs.path.join(allocator, &.{ directory, kind.worldPaths()[0] });
    std.log.info("world of {d:.0} MB in {s}", .{ megabytes(try diskUsage(allocator, io, world)), world });
}

/// A run's directory, open for bots to save frames they could not read into, or null when it
/// cannot be opened, which only loses those.
fn openDirectory(allocator: std.mem.Allocator, directory: []const u8) ?linux.fd_t {
    const path = std.fmt.allocPrintSentinel(allocator, "{s}", .{directory}, 0) catch return null;
    const opened = linux.open(path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return null;
    return @intCast(opened);
}
