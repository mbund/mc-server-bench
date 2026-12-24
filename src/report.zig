//! Writes the results of runs as one Markdown file: the servers measured, then for every terrain
//! and scenario its machine, its charts over its counts and a table for every count with a row per
//! server.

const std = @import("std");
const server_module = @import("server.zig");
const scenario = @import("scenario.zig");
const charts = @import("charts.zig");
const config = @import("config.zig");

const Object = std.json.ObjectMap;

pub fn write(allocator: std.mem.Allocator, io: std.Io, directory: []const u8, charts_url: ?[]const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const lines = try cwd.readFileAlloc(io, try std.fs.path.join(allocator, &.{ directory, "results.jsonl" }), allocator, .limited(1 << 30));
    var runs: std.ArrayList(Object) = .empty;
    var each = std.mem.tokenizeScalar(u8, lines, '\n');
    while (each.next()) |line| {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, allocator, line, .{});
        if (value != .object) return error.InvalidResults;
        try runs.append(allocator, value.object);
    }
    if (runs.items.len == 0) return error.NoResults;

    var output: std.Io.Writer.Allocating = .init(allocator);
    const writer = &output.writer;
    try writer.print(
        \\# Minecraft server benchmark
        \\
        \\{d} runs. `./run.sh` reproduces them all, `./run.sh <server>` one server, and
        \\`scenarios/<scenario>.sh` one scenario, as CI runs each on a machine of its own.
        \\Every server gets the same render distance, {d} chunks, and simulation distance, {d} chunks, and
        \\bots on their own CPUs. The Java servers may grow their heap to three quarters of the
        \\machine's memory, and the others may use all of it.
        \\
    , .{ runs.items.len, scenario.view_distance, config.simulation_distance });
    try writer.writeAll(
        \\Every server runs in offline mode, with no session encrypted and no one asked who players
        \\are: Soulshale's release build asks Mojang at an address no setting changes, so it can run
        \\no other way without Mojang, and every server runs the one way all of them can.
        \\
    );
    try writer.writeAll(
        \\Each scenario names the machine its runs measured on and charts how its measures grow with
        \\players, or cows in the cows scenario, followed by a table for every count.
        \\
        \\## Servers
        \\
        \\| Server | Version |
        \\|---|---|
        \\
    );
    for (std.enums.values(server_module.Kind)) |kind| {
        const run = for (runs.items) |candidate| {
            if (std.mem.eql(u8, text(candidate, &.{"server"}), @tagName(kind))) break candidate;
        } else continue;
        // Results from before versions were recorded have none.
        const recorded = text(run, &.{"version"});
        try writer.print("| {s} | {s} |\n", .{ @tagName(kind), if (recorded.len == 0) "not recorded" else recorded });
    }
    try writer.writeAll(
        \\
        \\Columns, per player where it says so:
        \\- **Total KB** is everything a bot received over the whole run, joining included.
        \\- **KB/s** is what a bot received in the measured window, after joining and warming up.
        \\- **KB/chunk** and **Chunks** count chunk packets over the whole run.
        \\- **MB/join** and **Chunks/join** are, in a join burst, what each player that held its full
        \\  view received until its burst ended, in place of the three above, and **KB/chunk** is
        \\  those players' alone.
        \\- **CPU ms/tick** is the CPU time of every server thread, measured from outside the server.
        \\- **mspt** is the server's own tick time, the wall time from a tick's start to its end, from
        \\  the `tick query` every server is asked on its console every five seconds, each answer over
        \\  the last 100 ticks: the mean of the answers, and the highest of their p99s. Folia has no
        \\  tick command, so its is the busiest region's mean from `tps`, over the last 15 seconds,
        \\  with no p99. n/a is a server that answered neither.
        \\- **Tick thread CPU ms** is the CPU time per tick of the one thread a server ticks on, read
        \\  from outside the server as **CPU ms/tick** is, a crosscheck of mspt: vanilla's, Paper's and
        \\  Fabric's `Server thread`, Lightning Rod's main thread, Pumpkin's `Simulation` and
        \\  Soulshale's `World minecraft`. Folia ticks regions on threads of their own and SteelMC
        \\  splits its tick between two threads, so theirs is n/a.
        \\- **Action p99 ms** is how long a block each player places a little above its head about
        \\  once a second takes to be shown to it, as the server shows every player in view: a change
        \\  to the world, so a tick and what the server still has to send, the delay players feel.
        \\  Each goes in an air cell within reach that no other player's block or box is in, and a
        \\  player with none places nothing that time. One not shown in 5 s counts as the time waited.
        \\- **Peak RAM MB** is the most memory the server held of its own, RssAnon and RssShmem, of
        \\  any sample once a second: mapped files, its binary, a JVM's jars and its world's page
        \\  cache, are left out, the same for every server.
        \\- **Disk MB** is what the server wrote in the measured window, and **World MB** its world
        \\  on disk afterwards, caches included.
        \\- **Land ticking**, where players are spread out, is how many of up to 16 checked players,
        \\  the first and the last to join among them, had land that ticks around them once a step was
        \\  measured. Sand is set high in the air four ways round each, 7 chunks out from those who
        \\  stand still and 4 from those who fly, and must be seen to fall, as its own scheduled tick
        \\  makes it on every server two ticks later. A step where any stays is not held.
        \\- **Problems** counts what went wrong in the run. A row with any comes after every row with
        \\  none, its numbers kept. **incomplete:** marks a run where the server left part of the
        \\  scenario's work undone, as cane not grown or cows not seen, so its numbers measure less.
        \\
        \\
    );

    try startupSection(allocator, io, writer, directory, charts_url, runs.items);
    for ([_]server_module.Terrain{ .real, .tiled, .flat, .wide }) |terrain| for (std.enums.values(scenario.Kind)) |kind| {
        var counts: std.ArrayList(u64) = .empty;
        for (runs.items) |run| {
            if (!matches(run, terrain, kind)) continue;
            const players: u64 = @intFromFloat(number(run, &.{kind.counted()}));
            if (std.mem.indexOfScalar(u64, counts.items, players) == null) try counts.append(allocator, players);
        }
        if (counts.items.len == 0) continue;
        std.mem.sort(u64, counts.items, {}, std.sort.asc(u64));
        try writer.print("## {s} terrain, {s}\n\n{s}\n\n", .{ terrainName(terrain), @tagName(kind), kind.description() });
        try machines(allocator, writer, runs.items, terrain, kind);
        if (kind == .warp) {
            try warpTable(allocator, writer, runs.items, terrain);
            continue;
        }
        if (counts.items.len > 1) try chartSection(allocator, io, writer, directory, charts_url, runs.items, terrain, kind, counts.items);
        try heldTable(allocator, writer, runs.items, terrain, kind);
        for (counts.items) |players| try table(allocator, writer, runs.items, terrain, kind, players);
    };
    const path = try std.fs.path.join(allocator, &.{ directory, "report.md" });
    try cwd.writeFile(io, .{ .sub_path = path, .data = try withContents(allocator, output.written()) });
    std.log.info("wrote {s}", .{path});
}

/// Every machine a scenario measured on: one in CI, where a scenario runs in a job of its own,
/// and more only when results were joined from elsewhere.
fn machines(allocator: std.mem.Allocator, writer: *std.Io.Writer, runs: []const Object, terrain: server_module.Terrain, kind: scenario.Kind) !void {
    var seen: std.ArrayList(Object) = .empty;
    for (runs) |run| {
        if (!matches(run, terrain, kind) or text(run, &.{ "host", "cpu" }).len == 0) continue;
        for (seen.items) |other| {
            if (std.mem.eql(u8, text(other, &.{ "host", "cpu" }), text(run, &.{ "host", "cpu" })) and number(other, &.{ "host", "cpus" }) == number(run, &.{ "host", "cpus" }) and
                std.mem.eql(u8, text(other, &.{ "host", "kernel" }), text(run, &.{ "host", "kernel" }))) break;
        } else try seen.append(allocator, run);
    }
    if (seen.items.len == 0) return;
    // Repetitions each run on a machine of their own, with every server of one on the same.
    const repeated = (try repeats(allocator, runs, terrain, kind)).len > 1;
    try writer.writeAll(if (seen.items.len == 1)
        (if (repeated) "**Machine** of every repetition:" else "**Machine:**")
    else if (repeated)
        "**Machines** of the repetitions, each repetition's servers on the same one:"
    else
        "**Machines** (these runs were joined from more than one, so they compare less exactly):");
    for (seen.items, 0..) |run, index| {
        try writer.print("{s} {s}, {d:.0} CPUs", .{ if (index == 0) "" else ";", text(run, &.{ "host", "cpu" }), number(run, &.{ "host", "cpus" }) });
        if (number(run, &.{ "host", "cores" }) != 0) try writer.print(" on {d:.0} cores", .{number(run, &.{ "host", "cores" })});
        try writer.print(", {d:.1} GB memory, Linux {s}", .{ number(run, &.{ "host", "memory_mb" }) / 1024, text(run, &.{ "host", "kernel" }) });
        if (text(run, &.{ "host", "server_cpus" }).len != 0) try writer.print(", the server on CPUs {s} and the bots on {s}", .{ text(run, &.{ "host", "server_cpus" }), text(run, &.{ "host", "bot_cpus" }) });
    }
    try writer.writeAll("\n\n");
}

/// Draws a scenario's charts into the report's charts directory and links them. The link is the
/// URL a `name url` line of the chart URLs gives for the file, as CI uploads each chart to a page
/// of its own, or else the file beside the report.
fn chartSection(allocator: std.mem.Allocator, io: std.Io, writer: *std.Io.Writer, directory: []const u8, charts_url: ?[]const u8, runs: []const Object, terrain: server_module.Terrain, kind: scenario.Kind, counts: []const u64) !void {
    var panels: std.ArrayList(charts.Panel) = .empty;
    // One line a server, from its first repetition; the held table shows how far the others went.
    const repeat = (try repeats(allocator, runs, terrain, kind))[0];
    // The machine's memory, which the memory panel reads against, with the share of it a Java
    // server's heap may take.
    var machine_mb: f64 = 0;
    for (runs) |run| if (matches(run, terrain, kind)) {
        machine_mb = @max(machine_mb, number(run, &.{ "host", "memory_mb" }));
    };
    for (charts.measures) |measure| {
        if (measure.rate and kind == .@"join-burst") continue;
        var series: std.ArrayList(charts.Series) = .empty;
        for (std.enums.values(server_module.Kind)) |server| {
            const values = try allocator.alloc(?f64, counts.len);
            var any = false;
            for (counts, values) |players, *value| {
                value.* = null;
                const run = latest(runs, server, terrain, kind, players, repeat) orelse continue;
                const measured = number(run, measure.path) * measure.factor;
                // A log scale has no place for zero.
                if (measured <= 0) continue;
                value.* = measured;
                any = true;
            }
            if (any) try series.append(allocator, .{ .server = server, .values = values });
        }
        // A measure no server has here takes no panel.
        if (series.items.len == 0) continue;
        var panel: charts.Panel = .{ .measure = measure, .series = series.items };
        if (std.mem.eql(u8, measure.path[0], "peak_rss_mb") and machine_mb > 0) {
            const machine = machine_mb * measure.factor;
            panel.top = machine;
            panel.thresholds = try allocator.dupe(charts.Threshold, &.{
                .{ .value = machine, .label = "machine" },
                .{ .value = machine * config.java_heap_share, .label = "Java heap limit" },
            });
        }
        try panels.append(allocator, panel);
    }
    const name = try std.fmt.allocPrint(allocator, "{s}-{s}.svg", .{ @tagName(terrain), @tagName(kind) });
    const title = try std.fmt.allocPrint(allocator, "{s} terrain, {s}", .{ terrainName(terrain), @tagName(kind) });
    const image = try charts.svg(allocator, title, kind.counted(), counts, panels.items);
    const folder = try std.fs.path.join(allocator, &.{ directory, "charts" });
    try std.Io.Dir.cwd().createDirPath(io, folder);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(allocator, &.{ folder, name }), .data = image });
    try writer.print("![{s}: CPU time, tick time, traffic, memory and action latency by number of {s}, with the bench's limits]({s})\n\n", .{ title, kind.counted(), try chartLink(allocator, charts_url, name) });
    try writer.writeAll("A gap in a line is a player count without a result, and a server with no tick reports has no mspt line.\n\n");
}

/// Where the report links a chart: under the URL the charts were published to, as CI publishes
/// them where the run's summary can show them, or else the file beside the report.
fn chartLink(allocator: std.mem.Allocator, charts_url: ?[]const u8, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ charts_url orelse "charts", name });
}

/// A measure of a server itself rather than of how it grows with players, taken from the idle
/// runs: the median of all of them, or that of the last step of the ramp, where the server stopped
/// and its world was measured.
const ServerMeasure = struct {
    title: []const u8,
    column: []const u8,
    unit: []const u8,
    path: []const []const u8,
    median: bool,
};

const server_measures = [_]ServerMeasure{
    .{ .title = "Status answered", .column = "Status", .unit = "s", .path = &.{"startup_s"}, .median = true },
    .{ .title = "First chunk", .column = "First chunk", .unit = "s", .path = &.{"first_chunk_s"}, .median = true },
    .{ .title = "Full render distance", .column = "Full view", .unit = "s", .path = &.{"full_view_s"}, .median = true },
    // From a player arriving where it stands to it holding the view there, each step's median
    // and slowest player, as the median over the steps.
    .{ .title = "Arrival to full view", .column = "Arrival view", .unit = "s", .path = &.{"arrival_view_s"}, .median = true },
    .{ .title = "Slowest arrival to full view", .column = "Slowest arrival", .unit = "s", .path = &.{"arrival_view_max_s"}, .median = true },
    .{ .title = "World on disk", .column = "World", .unit = "MB", .path = &.{"world_mb"}, .median = false },
};

/// How long each server takes to start, three ways, to load a player that arrives, and how much it
/// keeps on disk, which no player count changes. All come from the idle runs.
fn startupSection(allocator: std.mem.Allocator, io: std.Io, writer: *std.Io.Writer, directory: []const u8, charts_url: ?[]const u8, runs: []const Object) !void {
    const terrains = [_]server_module.Terrain{ .flat, .real };
    comptime std.debug.assert(terrains.len == charts.terrains.len);
    var panels: [server_measures.len]charts.DotPanel = undefined;
    var any = false;
    for (server_measures, &panels) |measure, *panel| {
        var rows: std.ArrayList(charts.Row) = .empty;
        for (std.enums.values(server_module.Kind)) |server| {
            var row: charts.Row = .{ .server = server, .values = @splat(null) };
            for (terrains, &row.values) |terrain, *value| {
                var samples: std.ArrayList(f64) = .empty;
                var last: ?Object = null;
                for (runs) |run| {
                    if (!matches(run, terrain, .idle) or !std.mem.eql(u8, text(run, &.{"server"}), @tagName(server))) continue;
                    const measured = number(run, measure.path);
                    if (measured > 0) try samples.append(allocator, measured);
                    if (last == null or number(run, &.{"players"}) > number(last.?, &.{"players"})) last = run;
                }
                if (measure.median) {
                    if (samples.items.len == 0) continue;
                    std.mem.sort(f64, samples.items, {}, std.sort.asc(f64));
                    value.* = samples.items[samples.items.len / 2];
                } else if (last) |run| {
                    const measured = number(run, measure.path);
                    if (measured > 0) value.* = measured;
                }
            }
            if (row.values[0] != null or row.values[1] != null) try rows.append(allocator, row);
        }
        any = any or rows.items.len != 0;
        panel.* = .{ .title = measure.title, .unit = measure.unit, .rows = rows.items };
    }
    if (!any) return;
    const name = "startup-world.svg";
    const image = try charts.dots(allocator, "Startup, loading and world size", &panels);
    const folder = try std.fs.path.join(allocator, &.{ directory, "charts" });
    try std.Io.Dir.cwd().createDirPath(io, folder);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(allocator, &.{ folder, name }), .data = image });
    try writer.print(
        \\## Startup, loading and world size
        \\
        \\**Startup** is timed from launching the server three ways: to its first answer to a status
        \\request, to a player logged in, without authentication, holding its first chunk, and to
        \\that player holding every chunk of its render distance. Each is the median of the server's
        \\idle runs.
        \\
        \\**Arrival to full view** is how long a player moved to where it stands waits for every
        \\chunk of its render distance there: each step's median player, and its slowest, as the
        \\median over the idle steps. Players arrive one join interval apart, the same for every
        \\server, and a step is measured only once all of them hold their views.
        \\
        \\**World on disk** is everything the server keeps for its world once its idle ramp stopped,
        \\caches included. On real terrain every server starts from the same square of pregenerated
        \\chunks, which SteelMC, reading no vanilla worlds, generates itself.
        \\
        \\![Startup times, loading times and world size on disk of every server, flat and real terrain, on log scales]({s})
        \\
        \\| Server |
    , .{try chartLink(allocator, charts_url, name)});
    for (server_measures) |measure| for (charts.terrains) |terrain| try writer.print(" {s} {s} {s} |", .{ measure.column, terrain, measure.unit });
    try writer.writeAll("\n|---|");
    for (0..server_measures.len * charts.terrains.len) |_| try writer.writeAll("---:|");
    try writer.writeByte('\n');
    for (std.enums.values(server_module.Kind)) |server| {
        var line: std.Io.Writer.Allocating = .init(allocator);
        var present = false;
        for (panels) |panel| {
            const row = for (panel.rows) |row| {
                if (row.server == server) break row;
            } else charts.Row{ .server = server, .values = @splat(null) };
            for (row.values) |value| {
                if (value) |v| {
                    present = true;
                    try line.writer.print(" {d:.2} |", .{v});
                } else try line.writer.writeAll(" n/a |");
            }
        }
        if (present) try writer.print("| {s} |{s}\n", .{ @tagName(server), line.written() });
    }
    try writer.writeByte('\n');
}

/// A run's problems, none in results without them.
fn problemsOf(run: Object) []const std.json.Value {
    const value = lookup(run, &.{"problems"}) orelse return &.{};
    return if (value == .array) value.array.items else &.{};
}

/// Whether a problem says the server left part of the scenario's work undone: a farm that did not
/// grow, cows, items or players not seen, a view, a spot or a first chunk not reached, edits not
/// shown. Its number then measures less work than the others', which ranks it after them.
fn undone(problem: []const u8) bool {
    const markers = [_][]const u8{ "cane grew three tall", "the player saw ", "other players", "reached its spot", "full view", "held its view", "first chunk within", "while exploring", "edits acknowledged", "saw no block change", "land ticking around" };
    for (markers) |marker| if (std.mem.indexOf(u8, problem, marker) != null) return true;
    return false;
}

/// Whether some problem of the run says it left the scenario's work undone.
fn incomplete(run: Object) bool {
    for (problemsOf(run)) |problem| if (problem == .string and undone(problem.string)) return true;
    return false;
}

/// Whether `a` ranks before `b` by problems alone: a run with none before every run with some,
/// the same for every server, whatever its number, which stays in its row.
fn fewerProblems(a: Object, b: Object) bool {
    return problemsOf(a).len == 0 and problemsOf(b).len != 0;
}

/// The warp: each server's latest, those with no problem first, then the fastest first, and those
/// that could not warp or whose farm did not grow after them.
fn warpTable(allocator: std.mem.Allocator, writer: *std.Io.Writer, runs: []const Object, terrain: server_module.Terrain) !void {
    try writer.writeAll(
        \\| Server | Ticks/s | ms/tick | CPU ms/tick | Seconds | Peak RSS MB | Cane grown | Cows seen | Problems |
        \\|---|---:|---:|---:|---:|---:|---:|---:|---|
        \\
    );
    var order: std.ArrayList(Object) = .empty;
    const repeated = try repeats(allocator, runs, terrain, .warp);
    for (std.enums.values(server_module.Kind)) |server| for (repeated) |repeat| {
        var found: ?Object = null;
        for (runs) |run| {
            if (matches(run, terrain, .warp) and std.mem.eql(u8, text(run, &.{"server"}), @tagName(server)) and repeatOf(run) == repeat) found = run;
        }
        if (found) |run| try order.append(allocator, run);
    };
    const Speed = struct {
        fn key(run: Object) f64 {
            const ms = number(run, &.{ "warp", "ms_per_tick" });
            return if (ms == 0) std.math.inf(f64) else ms;
        }
        fn faster(_: void, a: Object, b: Object) bool {
            if (fewerProblems(a, b) or fewerProblems(b, a)) return fewerProblems(a, b);
            return key(a) < key(b);
        }
    };
    std.mem.sort(Object, order.items, {}, Speed.faster);
    for (order.items) |run| {
        const ms = number(run, &.{ "warp", "ms_per_tick" });
        const name = if (repeated.len > 1) try std.fmt.allocPrint(allocator, "{s} #{d}", .{ text(run, &.{"server"}), repeatOf(run) }) else text(run, &.{"server"});
        const problems = problemsOf(run);
        var listed: std.ArrayList(u8) = .empty;
        if (incomplete(run)) try listed.appendSlice(allocator, "incomplete: ");
        for (problems, 0..) |problem, index| {
            if (index != 0) try listed.appendSlice(allocator, "; ");
            try listed.appendSlice(allocator, problem.string);
        }
        if (ms == 0) {
            try writer.print("| {s} | n/a | n/a | n/a | n/a | n/a | n/a | n/a | {s} |\n", .{ name, listed.items });
            continue;
        }
        try writer.print("| {s} | {d:.0} | {d:.3} | {d:.3} | {d:.1} | {d:.0} | {d:.0} of {d:.0} | {d:.0} of {d:.0} | {s} |\n", .{
            name,                                         1000 / ms,                                           ms,
            number(run, &.{ "warp", "cpu_ms_per_tick" }), number(run, &.{ "warp", "seconds" }),                number(run, &.{ "warp", "rss_mb_max" }),
            number(run, &.{ "warp", "cane_full" }),       number(run, &.{ "warp", "canes" }),                  number(run, &.{ "warp", "cows_seen" }),
            number(run, &.{ "warp", "cows" }),            if (listed.items.len == 0) "none" else listed.items,
        });
    }
    try writer.writeByte('\n');
}

/// How far each server went before breaking a limit, in each repetition: the most it kept up
/// with, and what ended its run, or that it kept up with every step. How far apart repetitions on
/// one machine land shows how much a single run can be trusted.
fn heldTable(allocator: std.mem.Allocator, writer: *std.Io.Writer, runs: []const Object, terrain: server_module.Terrain, kind: scenario.Kind) !void {
    const repeated = try repeats(allocator, runs, terrain, kind);
    if (repeated.len > 1) try writer.print("Each cell holds every repetition's result, {d} in all, in order.\n\n", .{repeated.len});
    try writer.print(
        \\| Server | Most {s} held | Ended by |
        \\|---|---:|---|
        \\
    , .{kind.counted()});
    for (std.enums.values(server_module.Kind)) |server| {
        var held_cell: std.ArrayList(u8) = .empty;
        var ended_cell: std.ArrayList(u8) = .empty;
        for (repeated) |repeat| {
            var held: f64 = 0;
            var tried: f64 = 0;
            var ended: []const u8 = "";
            var bot_bound = false;
            var filled = false;
            for (runs) |run| {
                if (!matches(run, terrain, kind) or !std.mem.eql(u8, text(run, &.{"server"}), @tagName(server)) or repeatOf(run) != repeat) continue;
                if (lookup(run, &.{"filled"})) |value| filled = filled or (value == .bool and value.bool);
                const count = number(run, &.{kind.counted()});
                tried = @max(tried, count);
                const limit = text(run, &.{"limit"});
                if (limit.len == 0) held = @max(held, count) else {
                    ended = limit;
                    bot_bound = botBound(run);
                }
            }
            if (tried == 0) continue;
            if (held_cell.items.len != 0) {
                try held_cell.appendSlice(allocator, " / ");
                try ended_cell.appendSlice(allocator, " / ");
            }
            // The bots running out of CPU says nothing of the server, which held at least as many.
            if (bot_bound) {
                try held_cell.print(allocator, "at least {d:.0}", .{held});
                try ended_cell.print(allocator, "inconclusive: {s}", .{ended});
            } else {
                if (held == 0) try held_cell.appendSlice(allocator, "none") else try held_cell.print(allocator, "{d:.0}", .{held});
                try ended_cell.appendSlice(allocator, if (ended.len != 0) ended else if (filled) "no limit: the scenario has room for no more" else "kept up with every step");
            }
        }
        if (held_cell.items.len == 0) continue;
        try writer.print("| {s} | {s} | {s} |\n", .{ @tagName(server), held_cell.items, ended_cell.items });
    }
    try writer.writeByte('\n');
}

fn table(allocator: std.mem.Allocator, writer: *std.Io.Writer, runs: []const Object, terrain: server_module.Terrain, kind: scenario.Kind, players: u64) !void {
    const repeated = try repeats(allocator, runs, terrain, kind);
    // Folded away, as a ramp measures many counts.
    try writer.print("<details><summary>{d} {s}</summary>\n\n", .{ players, if (players == 1) kind.counted()[0 .. kind.counted().len - 1] else kind.counted() });
    defer writer.writeAll("</details>\n\n") catch {};
    const bursting = kind == .@"join-burst";
    // A join burst's traffic is what each join received, its own bursts' alone: the bots' totals
    // take in every earlier step's, all other bots, and a rate says how long the bursts took.
    if (bursting) try writer.writeAll(
        \\| Server | MB/join | KB/chunk | Chunks/join | CPU ms/tick | TPS | mspt mean | mspt p99 | Tick thread CPU ms | Action p99 ms | Peak RAM MB | Disk MB | World MB | Problems |
        \\|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
        \\
    ) else try writer.writeAll(
        \\| Server | Total KB | KB/s | KB/chunk | Chunks | CPU ms/tick | TPS | mspt mean | mspt p99 | Tick thread CPU ms | Action p99 ms | Peak RAM MB | Disk MB | World MB | Problems |
        \\|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
        \\
    );
    // Each server's rows in their order, those with no problem first.
    const Row = struct {
        server: server_module.Kind,
        repeat: u32,
        run: Object,
        fn before(_: void, a: @This(), b: @This()) bool {
            return fewerProblems(a.run, b.run);
        }
    };
    var rows: std.ArrayList(Row) = .empty;
    for (std.enums.values(server_module.Kind)) |server| for (repeated) |repeat| {
        const run = latest(runs, server, terrain, kind, players, repeat) orelse continue;
        try rows.append(allocator, .{ .server = server, .repeat = repeat, .run = run });
    };
    std.mem.sort(Row, rows.items, {}, Row.before);
    var problems: usize = 0;
    for (rows.items) |row| {
        const server = row.server;
        const repeat = row.repeat;
        const run = row.run;
        const count = problemsOf(run).len;
        problems += count;
        // Per player, over the run until this step was measured.
        const present = @max(1, number(run, &.{"players"}));
        const chunks = number(run, &.{ "bots", "chunks" });
        if (bursting) {
            try writer.print("| {s} | ", .{try rowName(allocator, server, terrain, repeat, repeated.len > 1)});
            // None of a burst whose players all failed, or of results from before it was recorded.
            if (number(run, &.{ "burst", "received", "players" }) == 0) try writer.writeAll("n/a | n/a | n/a | ") else try writer.print("{d:.2} | {d:.2} | {d:.0} | ", .{
                number(run, &.{ "burst", "received", "mb_per_player" }),
                number(run, &.{ "burst", "received", "kb_per_chunk" }),
                number(run, &.{ "burst", "received", "chunks_per_player" }),
            });
            try writer.print("{d:.2} | ", .{number(run, &.{ "window", "cpu_ms_per_tick" })});
        } else try writer.print("| {s} | {d:.0} | {d:.2} | {d:.2} | {d:.0} | {d:.2} | ", .{
            try rowName(allocator, server, terrain, repeat, repeated.len > 1),
            number(run, &.{"total_received_mb"}) * 1024 / present,
            number(run, &.{ "window", "received_kb_per_s_per_player" }),
            if (chunks == 0) 0 else number(run, &.{ "bots", "chunk_bytes" }) / 1024 / chunks,
            chunks / present,
            number(run, &.{ "window", "cpu_ms_per_tick" }),
        });
        try writer.print("{d:.1} | ", .{number(run, &.{ "window", "tps" })});
        const source = text(run, &.{ "window", "mspt", "source" });
        if (std.mem.eql(u8, source, "tick query")) {
            try writer.print("{d:.2} | {d:.2} | ", .{ number(run, &.{ "window", "mspt", "mean_ms" }), number(run, &.{ "window", "mspt", "p99_ms" }) });
        } else if (std.mem.eql(u8, source, "region report")) {
            // Folia's region reports give a mean alone.
            try writer.print("{d:.2} | n/a | ", .{number(run, &.{ "window", "mspt", "mean_ms" })});
        } else try writer.writeAll("n/a | n/a | ");
        // A server with no one thread its ticks run on has no crosscheck.
        if (lookup(run, &.{ "window", "tick_thread_cpu_ms_per_tick" }) == null or lookup(run, &.{ "window", "tick_thread_cpu_ms_per_tick" }).? == .null) try writer.writeAll("n/a | ") else try writer.print("{d:.2} | ", .{number(run, &.{ "window", "tick_thread_cpu_ms_per_tick" })});
        if (number(run, &.{ "window", "actions" }) > 0) try writer.print("{d:.1} | ", .{number(run, &.{ "window", "action_p99_ms" })}) else try writer.writeAll("n/a | ");
        try writer.print("{d:.0} | {d:.1} | {d:.1} | {s}{d} |\n", .{
            number(run, &.{"peak_rss_mb"}),
            number(run, &.{ "window", "disk_write_mb" }),
            number(run, &.{"world_mb"}),
            if (incomplete(run)) "incomplete: " else "",
            count,
        });
    }
    try writer.writeByte('\n');
    // Whether the land ticked, where it was checked: none in results from before it was.
    var checked = false;
    for (rows.items) |row| {
        const players_checked = number(row.run, &.{ "land", "checked" });
        if (players_checked == 0) continue;
        try writer.print("{s} {s} {d:.0} of {d:.0}", .{ if (checked) "," else "**Land ticking** around the players checked:", try rowName(allocator, row.server, terrain, row.repeat, repeated.len > 1), number(row.run, &.{ "land", "ticking" }), players_checked });
        checked = true;
    }
    if (checked) try writer.writeAll(".\n\n");
    // A join burst's own timings, from the moment its players all connected, each the median of
    // the step's bursts.
    if (kind == .@"join-burst") {
        try writer.writeAll(
            \\| Server | First chunk p50 s | First chunk p95 s | First chunk p100 s | Full view p50 s | Full view p95 s | Full view p100 s |
            \\|---|---:|---:|---:|---:|---:|---:|
            \\
        );
        for (rows.items) |row| {
            const run = row.run;
            try writer.print("| {s} | {d:.2} | {d:.2} | {d:.2} | {d:.2} | {d:.2} | {d:.2} |\n", .{
                try rowName(allocator, row.server, terrain, row.repeat, repeated.len > 1),
                number(run, &.{ "burst", "first_chunk", "p50_s" }),
                number(run, &.{ "burst", "first_chunk", "p95_s" }),
                number(run, &.{ "burst", "first_chunk", "p100_s" }),
                number(run, &.{ "burst", "view", "p50_s" }),
                number(run, &.{ "burst", "view", "p95_s" }),
                number(run, &.{ "burst", "view", "p100_s" }),
            });
        }
        try writer.writeByte('\n');
    }
    if (problems == 0) return;
    // Each server's problems folded away under their count, as a run with many bots can list
    // one for each.
    for (rows.items) |row| {
        const list = problemsOf(row.run);
        if (list.len == 0) continue;
        try writer.print("<details><summary>{s}: {d} {s}</summary>\n\n", .{ try rowName(allocator, row.server, terrain, row.repeat, repeated.len > 1), list.len, if (list.len == 1) "problem" else "problems" });
        for (list) |problem| try writer.print("- {s}\n", .{problem.string});
        try writer.writeAll("\n</details>\n\n");
    }
}

fn matches(run: Object, terrain: server_module.Terrain, kind: scenario.Kind) bool {
    return std.mem.eql(u8, text(run, &.{"terrain"}), @tagName(terrain)) and std.mem.eql(u8, text(run, &.{"scenario"}), @tagName(kind));
}

/// The last run of a combination in a repetition, so a rerun replaces an earlier one.
fn latest(runs: []const Object, server: server_module.Kind, terrain: server_module.Terrain, kind: scenario.Kind, players: u64, repeat: u32) ?Object {
    var found: ?Object = null;
    for (runs) |run| {
        if (!matches(run, terrain, kind) or !std.mem.eql(u8, text(run, &.{"server"}), @tagName(server))) continue;
        if (number(run, &.{kind.counted()}) != @as(f64, @floatFromInt(players)) or repeatOf(run) != repeat) continue;
        found = run;
    }
    return found;
}

/// Which repetition of its scenario on its machine a run was: the first in
/// results from before they were counted.
fn repeatOf(run: Object) u32 {
    return @max(1, @as(u32, @intFromFloat(number(run, &.{"repeat"}))));
}

/// The repetitions a scenario on a terrain ran, in order.
fn repeats(allocator: std.mem.Allocator, runs: []const Object, terrain: server_module.Terrain, kind: scenario.Kind) ![]const u32 {
    var found: std.ArrayList(u32) = .empty;
    for (runs) |run| {
        if (!matches(run, terrain, kind)) continue;
        if (std.mem.indexOfScalar(u32, found.items, repeatOf(run)) == null) try found.append(allocator, repeatOf(run));
    }
    std.mem.sort(u32, found.items, {}, std.sort.asc(u32));
    return found.items;
}

/// A server's name in a table, with its repetition where there are more than one.
/// A server's row, marked "own terrain" where SteelMC ran on the world it generated itself rather
/// than vanilla's: on real terrain its results compare with the others' only loosely, while flat
/// and wide flat worlds are the same everywhere.
fn rowName(allocator: std.mem.Allocator, server: server_module.Kind, terrain: server_module.Terrain, repeat: u32, repeated: bool) ![]const u8 {
    const own = server == .steel and (terrain == .real or terrain == .tiled);
    const name = if (own) "steel (own terrain)" else @tagName(server);
    return if (repeated) std.fmt.allocPrint(allocator, "{s} #{d}", .{ name, repeat }) else name;
}

fn lookup(object: Object, path: []const []const u8) ?std.json.Value {
    var current: std.json.Value = .{ .object = object };
    for (path) |name| {
        if (current != .object) return null;
        current = current.object.get(name) orelse return null;
    }
    return current;
}

fn number(object: Object, path: []const []const u8) f64 {
    return switch (lookup(object, path) orelse return 0) {
        .integer => |value| @floatFromInt(value),
        .float => |value| value,
        else => 0,
    };
}

/// Whether a step ended because the bots ran out of CPU, as results said before they recorded it.
fn botBound(run: Object) bool {
    if (lookup(run, &.{"bot_bound"})) |value| if (value == .bool) return value.bool;
    return std.mem.eql(u8, text(run, &.{"limit"}), "the bots ran out of CPU");
}

fn text(object: Object, path: []const []const u8) []const u8 {
    return switch (lookup(object, path) orelse return "") {
        .string => |value| value,
        else => "",
    };
}

fn terrainName(terrain: server_module.Terrain) []const u8 {
    return switch (terrain) {
        .real => "Real",
        .flat => "Flat",
        .wide => "Wide flat",
        .tiled => "Tiled real",
    };
}

/// The report with a list of its sections before the first, each a link to its heading.
fn withContents(allocator: std.mem.Allocator, markdown: []const u8) ![]const u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    const writer = &output.writer;
    const first = if (std.mem.startsWith(u8, markdown, "## ")) 0 else (std.mem.indexOf(u8, markdown, "\n## ") orelse return markdown) + 1;
    try writer.writeAll(markdown[0..first]);
    try writer.writeAll("## Contents\n\n");
    var seen: std.StringHashMapUnmanaged(u32) = .empty;
    // The list's own heading takes its anchor first, as GitHub numbers repeats in order.
    try seen.put(allocator, "contents", 1);
    var lines = std.mem.splitScalar(u8, markdown[first..], '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "## ")) continue;
        const title = std.mem.trim(u8, line[3..], " ");
        const base = try anchor(allocator, title);
        const entry = try seen.getOrPut(allocator, base);
        const id = if (entry.found_existing) try std.fmt.allocPrint(allocator, "{s}-{d}", .{ base, entry.value_ptr.* }) else base;
        entry.value_ptr.* = if (entry.found_existing) entry.value_ptr.* + 1 else 1;
        try writer.print("- [{s}](#{s})\n", .{ title, id });
    }
    try writer.writeAll("\n");
    try writer.writeAll(markdown[first..]);
    return output.written();
}

/// A heading's anchor as GitHub makes it: lowercased, letters, digits, spaces, hyphens and
/// underscores kept, other punctuation dropped, and spaces turned to hyphens.
fn anchor(allocator: std.mem.Allocator, title: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    for (title) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_') {
            try result.append(allocator, std.ascii.toLower(byte));
        } else if (byte == ' ') {
            try result.append(allocator, '-');
        } else if (byte >= 0x80) try result.append(allocator, byte);
    }
    return result.items;
}

test "the contents link every section, before the first, as GitHub anchors them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const report = try withContents(arena.allocator(),
        \\# Title
        \\
        \\Intro.
        \\
        \\## Servers
        \\
        \\## Startup, loading and world size
        \\
        \\## Real terrain, item-loop
        \\
        \\## Servers
        \\
    );
    try std.testing.expectEqualStrings(
        \\# Title
        \\
        \\Intro.
        \\
        \\## Contents
        \\
        \\- [Servers](#servers)
        \\- [Startup, loading and world size](#startup-loading-and-world-size)
        \\- [Real terrain, item-loop](#real-terrain-item-loop)
        \\- [Servers](#servers-1)
        \\
        \\## Servers
        \\
        \\## Startup, loading and world size
        \\
        \\## Real terrain, item-loop
        \\
        \\## Servers
        \\
    , report);
}

test "a run with a problem ranks after every run without one, its number kept, and incomplete is marked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const lines = [_][]const u8{
        \\{"server":"lightning-rod","terrain":"flat","scenario":"warp","warp":{"ms_per_tick":0.2},"problems":[]}
        ,
        \\{"server":"pumpkin","terrain":"flat","scenario":"warp","warp":{"ms_per_tick":0.1},"problems":["0 of 5146 cane grew three tall, 5146 short"]}
        ,
        \\{"server":"soulshale","terrain":"flat","scenario":"warp","warp":{"ms_per_tick":0.05},"problems":["the server did not stop in time and was killed"]}
        ,
        \\{"server":"vanilla","terrain":"flat","scenario":"wander","players":4,"problems":["the player saw 3 of 4 other players"]}
        ,
        \\{"server":"lightning-rod","terrain":"flat","scenario":"wander","players":4,"problems":[]}
        ,
    };
    var runs: [lines.len]Object = undefined;
    for (&runs, lines) |*run, line| run.* = (try std.json.parseFromSliceLeaky(std.json.Value, allocator, line, .{})).object;

    var warp: std.Io.Writer.Allocating = .init(allocator);
    try warpTable(allocator, &warp.writer, &runs, .flat);
    const warp_rows = warp.written();
    const lightning_rod = std.mem.indexOf(u8, warp_rows, "| lightning-rod | 5000 |").?;
    const soulshale = std.mem.indexOf(u8, warp_rows, "| soulshale | 20000 |").?;
    const pumpkin = std.mem.indexOf(u8, warp_rows, "| pumpkin | 10000 |").?;
    try std.testing.expect(lightning_rod < soulshale and soulshale < pumpkin);
    try std.testing.expect(std.mem.indexOf(u8, warp_rows, "| incomplete: 0 of 5146 cane grew three tall, 5146 short |\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, warp_rows, "| the server did not stop in time and was killed |\n") != null);

    var steps: std.Io.Writer.Allocating = .init(allocator);
    try table(allocator, &steps.writer, &runs, .flat, .wander, 4);
    const step_rows = steps.written();
    const kept = std.mem.indexOf(u8, step_rows, "| lightning-rod |").?;
    const short = std.mem.indexOf(u8, step_rows, "| vanilla |").?;
    try std.testing.expect(kept < short);
    try std.testing.expect(std.mem.indexOf(u8, step_rows, "| incomplete: 1 |\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, step_rows, "| 0 |\n") != null);
}
