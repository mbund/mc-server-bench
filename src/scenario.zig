//! What bots do each tick. Every scenario is deterministic per bot, so two runs ask the same of
//! every server.

const std = @import("std");
const Bot = @import("bot.zig").Bot;
const bot_module = @import("bot.zig");
const Blocks = @import("blocks.zig");

const config = @import("config.zig");
const tile = @import("tile.zig");
const items = @import("items.zig");

/// The view distance bots ask for and servers are configured with.
pub const view_distance = config.view_distance;
/// Blocks per tick of creative flight.
const flight_speed = 1.0;
/// Blocks per tick a bot walks to its spot, the most a scenario moves a bot on the ground.
pub const travel_speed = 0.5;
/// How high explorers fly over the flat ground.
const explore_height = 16;
/// How far from its spot a bot in `spread` looks for firm ground, where its spot has none.
const stand_reach = 8;
/// Blocks between neighbouring spots in `spread`: wider than a view, so views do not overlap.
const spread_spacing = 2 * (view_distance + 1) * 16;
/// How far wandering bots stray from the origin.
const wander_radius = 24;
/// Blocks between the spots of building bots.
const build_spacing = 4;
/// Blocks between the spots idle and wandering bots start from.
const spot_spacing = 2;
const golden_angle = std.math.pi * (3 - @sqrt(5.0));

pub const Kind = enum {
    /// Everyone stands still on the ground near the origin, at a spot of their own.
    idle,
    /// Everyone is moved to a spot of their own on the ground near the origin, then walks about
    /// as BotMark's bots do, in sight of the others.
    wander,
    /// Everyone is moved to a spot of their own on the ground, far from the others, and stands
    /// there.
    spread,
    /// Everyone flies back and forth across the pregenerated flat world, never stopping.
    explore,
    /// Everyone places and breaks blocks at a spot of their own near the origin.
    build,
    /// One player stands at spawn among cows the server summons on a square field around them.
    cows,
    /// No one is online while the server runs ticks back to back over a force loaded sugar cane
    /// farm with idle cows on it, then one player joins to check every cane grew.
    warp,
    /// One player stands at spawn among items the server summons lying on the ground around them.
    items,
    /// One player stands at spawn beside a loop of water over ice that carries the items the
    /// server summons in it round and round.
    @"item-loop",
    /// Three times a step, the last players leave and as many as the step counts join at once,
    /// with no gap between them, and stand where they spawned; the step measures the bursts.
    @"join-burst",
    /// One player stands at spawn beside a box of water that TNT is summoned in each second, more
    /// each step, exploding in it as in a cannon.
    @"tnt-water",
    /// One player stands at spawn beside a box holding a cube of TNT blocks, refilled and lit every
    /// ten seconds, larger each step.
    @"tnt-chain",

    /// What a run's count counts.
    pub fn counted(kind: Kind) []const u8 {
        return switch (kind) {
            .cows => "cows",
            .items, .@"item-loop" => "items",
            .@"tnt-water", .@"tnt-chain" => "tnt",
            else => "players",
        };
    }

    /// Whether the run counts things the server summons around its one player, rather than
    /// players.
    pub fn summons(kind: Kind) bool {
        return kind == .cows or kind == .items or kind == .@"item-loop" or kind.tntLoad() != null;
    }

    /// The TNT a TNT scenario explodes, or null for the others.
    pub fn tntLoad(kind: Kind) ?@import("tnt.zig").Load {
        return switch (kind) {
            .@"tnt-water" => .water,
            .@"tnt-chain" => .chain,
            else => null,
        };
    }

    /// The most a scenario has room for on a terrain, where a ramp that keeps up ends. Players near
    /// the origin stay in sight of each other up to 2048, spread over a square whose corners are
    /// 128 blocks apart, and the spread and field scenarios end where their worlds do.
    pub fn room(kind: Kind, terrain: @import("server.zig").Terrain) usize {
        return switch (kind) {
            .spread => terrain.spreadRoom(),
            .cows => config.cow_maximum,
            .items => @import("items.zig").ground_maximum,
            .@"item-loop" => 131072,
            .warp => 0,
            .@"tnt-water" => @import("tnt.zig").room(.water),
            .@"tnt-chain" => @import("tnt.zig").room(.chain),
            .idle, .wander, .explore, .build, .@"join-burst" => 2048,
        };
    }

    /// Whether bots must reach a place before measuring starts.
    /// Whether the server moves each player to where the scenario starts as it joins.
    pub fn moves(kind: Kind) bool {
        return !kind.summons() and kind != .warp and kind != .@"join-burst";
    }

    /// Whether a bot holds a full view: where it was moved to for a scenario that moves it,
    /// otherwise anywhere it was sent one.
    pub fn heldView(kind: Kind, counters: *const bot_module.Counters) bool {
        return if (kind.moves()) counters.get(.placed_view_ns) != 0 else counters.get(.viewed_ns) != 0;
    }

    /// Whether bot `index` places blocks. The warp's player watches the farm built and timed,
    /// which its blocks would change. A join burst's players act only in the one that stays, the
    /// first, so every server is given the same actions however long its bursts take, and a crowd
    /// stood on one block does not run out of cells to place in.
    pub fn acts(kind: Kind, index: usize) bool {
        return switch (kind) {
            .warp => false,
            .@"join-burst" => index == 0,
            else => true,
        };
    }

    pub fn travels(kind: Kind) bool {
        return kind != .explore and !kind.summons() and kind != .warp and kind != .@"join-burst";
    }

    pub fn description(kind: Kind) []const u8 {
        return switch (kind) {
            .idle => "Everyone is moved to a spot of their own on the ground near the origin, two blocks from the next, and stands still there. The spots are the nearest on firm ground, past water, lava and treetops, the same on every server.",
            .wander => "Everyone is moved to a spot of their own on the ground near the origin, then gets about as Pumpkin's BotMark has its bots do: walking a few blocks at a time on the terrain in random directions, jumping, looking around, swinging an arm now and then and chatting every 8 to 12 seconds, within 24 blocks of the origin, in sight of each other.",
            .spread => "Everyone is moved to a spot of their own on the ground, far enough apart that views never overlap, and stands still there, on the nearest firm ground.",
            .explore => "Everyone flies back and forth across the pregenerated world at 20 blocks a second, 16 blocks over the ground, so servers load and send terrain from disk.",
            .build => "Everyone places or breaks a block every tick at a spot of their own near the origin.",
            .cows => "One player stands at spawn while cows are summoned touching on a square spiral around them, more each step, all in view and ticking.",
            .warp => "122,880 ticks back to back with no one online, like `/tick sprint`, over a sugar cane farm with 128 cows. A player then joins to check every cane grew.",
            .items => "One player stands at spawn while items are summoned lying on the ground around them, a third of a block apart in nine kinds, none within a block of another of its kind, more each step, all within 32 blocks of them, as far as Paper sends items. Past 34,888 they lie between those already there, in kinds of their own.",
            .@"join-burst" => "Three times a step, the last players leave and as many players as the step counts join all at once, with no gap between them, then stand where they spawned. It times how long the last of them takes to be spawned, to get its first chunk and to hold its full view, the median of the three bursts, and measures the server while they join.",
            .@"tnt-water" => "One player stands at spawn beside a box of obsidian full of water, 16 by 4 by 16 inside, that TNT is summoned in each second, as many each second as the step counts, a block apart over its floor and in layers above. Each waits the 80 ticks a summoned TNT does, so four seconds of it is primed at once, and explodes in the water, breaking nothing and pushing every TNT near it, as in a cannon.",
            .@"tnt-chain" => "One player stands at spawn beside a box of obsidian holding a cube of as many TNT blocks as the step counts, with two blocks of air around it. Every ten seconds the cube is filled again and a TNT summoned in its middle, whose explosion 80 ticks later breaks and lights the blocks around it, and those the ones around them, until the cube is gone.",
            .@"item-loop" => "One player stands in a loop of water a block wide round a square of 10 by 10, all at one height over blue ice, in glass, that carries the items summoned in it round and round: four stretches of flowing water, each from a sign the items slide through on the ice, more items each step. The player stands in the channel, its head through an opening in the glass, and drops eight saddles into the water that it picks up as they come round, dropping each again. How fast they came round is how fast the items flow, measured on every server by the pickups each must tell the player of.",
        };
    }
};

/// The chunks a player renders around one spot: those vanilla's ChunkTrackingView.isWithinDistance
/// counts within the render distance, each axis a chunk short, 257 at a distance of 8. Vanilla
/// sends a ring more, so the client can draw the edge, which this leaves out.
pub fn viewChunks() u64 {
    return view_chunks;
}

const view_chunks: u64 = count: {
    @setEvalBranchQuota(10_000);
    var count: u64 = 0;
    const reach: i64 = view_distance + 1;
    var x: i64 = -reach;
    while (x <= reach) : (x += 1) {
        var z: i64 = -reach;
        while (z <= reach) : (z += 1) {
            const dx: i64 = @max(0, (if (x < 0) -x else x) - 1);
            const dz: i64 = @max(0, (if (z < 0) -z else z) - 1);
            if (dx * dx + dz * dz < view_distance * view_distance) count += 1;
        }
    }
    break :count count;
};

/// The chunks of a full view, as offsets from the chunk the player stands in.
pub const view_offsets: [view_chunks][2]i8 = offsets: {
    @setEvalBranchQuota(10_000);
    var result: [view_chunks][2]i8 = undefined;
    var count: usize = 0;
    const reach: i64 = view_distance + 1;
    var x: i64 = -reach;
    while (x <= reach) : (x += 1) {
        var z: i64 = -reach;
        while (z <= reach) : (z += 1) {
            const dx: i64 = @max(0, (if (x < 0) -x else x) - 1);
            const dz: i64 = @max(0, (if (z < 0) -z else z) - 1);
            if (dx * dx + dz * dz < view_distance * view_distance) {
                result[count] = .{ @intCast(x), @intCast(z) };
                count += 1;
            }
        }
    }
    break :offsets result;
};

test "a full view is the chunks vanilla tracks" {
    if (view_distance == 8) try std.testing.expectEqual(@as(u64, 257), viewChunks());
    try std.testing.expectEqual(viewChunks(), view_offsets.len);
}

/// Where the server moves a bot as it joins, as /tp does, and where the bot starts the scenario,
/// or null where it starts where it spawned. Moving it there takes a tick, where flying there
/// above the terrain took minutes a step and measured nothing.
pub fn startSpot(configuration: bot_module.Configuration, bot: *const Bot, count: usize) ?[3]f64 {
    return switch (configuration.kind) {
        .idle => (idleSpot(bot) orelse return null).at,
        .wander => groundSpot(bot),
        .spread => (standAt(bot, configuration.terrain, spreadSpot(bot, configuration.terrain)) orelse return null).at,
        .explore => exploreStart(bot),
        .build => buildTarget(bot, count),
        .@"item-loop" => station(bot),
        .warp => @import("farm.zig").away_spot,
        .cows, .items, .@"join-burst", .@"tnt-water", .@"tnt-chain" => null,
    };
}

/// Whether the bot is at its start, holding still until the server moved it there. Once moved,
/// it steps a sixteenth of a block east and back, as a player moved somewhere moves, which keeps
/// a bot on a block's middle within its block. Pumpkin sends a player moved the chunks around
/// it only once it moves. The last fraction of a block the server's move rounds away it covers
/// itself, which marks it arrived.
fn arrive(bot: *Bot, target: [3]f64, flying: bool) !bool {
    if (!bot.placed) {
        try still(bot);
        return false;
    }
    if (flying) try bot.fly();
    if (!bot.stepped) {
        bot.stepped = true;
        bot.position[0] += arrival_step;
        try bot.move(false);
        return false;
    }
    return travel(bot, target, travel_speed);
}

/// How far a bot steps once moved to its start.
const arrival_step = 1.0 / 16.0;

pub fn step(configuration: bot_module.Configuration, bot: *Bot, count: usize) !void {
    try bot.confirm(false);
    switch (configuration.kind) {
        .idle => try idle(bot),
        .cows, .items, .@"join-burst", .@"tnt-water", .@"tnt-chain" => try still(bot),
        .warp => try waitAway(bot),
        .wander => try wander(bot),
        .spread => try spread(bot, configuration.terrain),
        .explore => try explore(bot),
        .build => try build(bot, count),
        .@"item-loop" => try loop(bot),
    }
    try bot.endTick();
}

/// A vanilla client that does not move still reports its position once a second.
fn still(bot: *Bot) !void {
    if ((bot.ticks + bot.index) % 20 == 0) try bot.move(false);
}

/// The warp's player, once moved away from the farm, stands there.
fn waitAway(bot: *Bot) !void {
    if (try arrive(bot, @import("farm.zig").away_spot, false)) try still(bot);
}

/// The bot's place at the item loop's station, from where it spawned, as the loop's.
fn station(bot: *const Bot) [3]f64 {
    return items.stationPosition(items.loopBase(bot.origin));
}

/// The item loop's player: at the station, looking down into the water, it drops the tracers
/// and picks them up again as they come round.
fn loop(bot: *Bot) !void {
    if (!try arrive(bot, station(bot), true)) return;
    if (bot.pitch != 90) {
        bot.pitch = 90;
        try bot.face();
    }
    try bot.tendTracers();
    try still(bot);
}

/// The bot's own spot near the origin, as x and z, where wandering bots set out from.
fn spot(bot: *const Bot) [2]f64 {
    const at = config.spotPosition(bot.index, bot.home(), spot_spacing);
    return .{ at[0], at[2] };
}

/// Where an idle bot stands, once the bots know the ground around the origin: on firm ground,
/// two blocks from the next, as `Blocks.standSpot` lays the spots out.
fn idleSpot(bot: *const Bot) ?Blocks.Spot {
    const ground = bot.ground orelse return null;
    const blocks = ground.blocks orelse return null;
    return blocks.standSpot(bot.index, spot_spacing);
}

/// Where a bot standing still at its spot in `spread` stands, once it knows the ground there,
/// and whether on firm ground. On firm ground at the spot, or else on the nearest east and south
/// of it, up to `stand_reach` blocks, looked for in the same order on every server. Where there
/// is none it hovers over the spot, on top of what is there. The ground is read where the
/// terrain is the same as at the spot, near the origin, where the bots hold it from joining: on
/// flat terrain in the chunk at the origin, as every column is the same, and on a tiled world in
/// the tile around the origin.
fn standAt(bot: *const Bot, terrain: @import("server.zig").Terrain, at: [2]f64) ?Blocks.Spot {
    const blocks = blocksOf(bot) orelse return null;
    const read: [2]f64 = switch (terrain) {
        .flat, .wide => .{ @mod(at[0], 16), @mod(at[1], 16) },
        .tiled => .{ @mod(at[0] + tile.spacing / 2, tile.spacing) - tile.spacing / 2, @mod(at[1] + tile.spacing / 2, tile.spacing) - tile.spacing / 2 },
        .real => at,
    };
    var radius: i32 = 0;
    while (radius <= stand_reach) : (radius += 1) {
        var dz: i32 = 0;
        while (dz <= radius) : (dz += 1) {
            var dx: i32 = 0;
            while (dx <= radius) : (dx += 1) {
                if (@max(dx, dz) != radius) continue;
                const x: f64 = @floatFromInt(dx);
                const z: f64 = @floatFromInt(dz);
                const ground = blocks.stand(read[0] + x, read[1] + z) orelse return null;
                if (ground.firm) return .{ .at = .{ at[0] + x, ground.y, at[1] + z }, .firm = true };
            }
        }
    }
    const ground = blocks.stand(read[0], read[1]) orelse return null;
    return .{ .at = .{ at[0], ground.y, at[1] }, .firm = false };
}

/// Where an explorer starts, over the origin at its height over the ground.
fn exploreStart(bot: *const Bot) ?[3]f64 {
    const ground = bot.ground orelse return null;
    const height = ground.at(0, 0) orelse return null;
    return .{ bot.home()[0], height + explore_height, bot.home()[2] };
}

/// Whether bots of the scenario stand on the ground the swarm keeps the blocks of.
pub fn standsOnGround(kind: Kind) bool {
    return kind == .idle or kind == .spread or kind == .wander;
}

/// A bot standing still, moved to where it stands, on firm ground or hovering, and held still.
fn standStill(bot: *Bot, stand: ?Blocks.Spot) !void {
    const at = stand orelse return still(bot);
    if (try arrive(bot, at.at, !at.firm)) try still(bot);
}

/// The bot's own spot near the origin on the ground, where wandering bots set out from, once it
/// knows the ground there, which the chunks it is sent as it joins show.
fn groundSpot(bot: *const Bot) ?[3]f64 {
    const blocks = blocksOf(bot) orelse return null;
    const at = spot(bot);
    return .{ at[0], blocks.spot(at[0], at[1]) orelse return null, at[1] };
}

fn blocksOf(bot: *const Bot) ?*const Blocks {
    const ground = bot.ground orelse return null;
    return ground.blocks;
}

/// Whether the server can move the bot to where its scenario starts: once it knows the ground
/// there, for a scenario starting on or over it. The bench asks from its own thread while the
/// bots fill in the ground, each chunk of which is published whole.
pub fn readyToStart(configuration: bot_module.Configuration, bot: *const Bot) bool {
    return switch (configuration.kind) {
        .idle, .wander, .spread, .explore => startSpot(configuration, bot, 0) != null,
        else => true,
    };
}

fn idle(bot: *Bot) !void {
    try standStill(bot, idleSpot(bot));
}

/// How a wandering bot gets about, as Pumpkin's BotMark has its bots do, with its timings in
/// ticks and its physics: walks of 20 to 60 ticks in a random direction with pauses of 20 to 80
/// between, jumping at random as it goes, turning its head smoothly toward where it walks and
/// looking around as it stands, swinging its arm now and then and saying something in chat every
/// 150 to 250 ticks. It tells the server only what changed, as BotMark's do. Unlike BotMark's, it
/// walks among the blocks the server sent rather than on a level at spawn's height, moving as a
/// vanilla client moves so no server puts it back: it steps up what is no higher than a step,
/// jumps where it walks into more, turns where a jump does not clear it or the drop ahead would
/// hurt, and turns back toward the origin from past `wander_radius`.
pub const Walk = struct {
    velocity: [3]f64 = @splat(0),
    walking: bool = false,
    walk_ticks: u32 = 0,
    walk_cooldown: u32 = 0,
    /// Where it walks, as x and z.
    direction: [2]f64 = @splat(0),
    jump_cooldown: u32 = 0,
    /// A turn of the head, as yaw and pitch, from where it looked to where it will, and how far
    /// through it is.
    turn_from: [2]f32 = @splat(0),
    turn_to: [2]f32 = @splat(0),
    turned: f32 = 1,
    turn_cooldown: u32 = 0,
    swing_cooldown: u32 = 0,
    chat_cooldown: u32 = 0,
    /// What the server was last told.
    sent_position: [3]f64 = @splat(0),
    sent_look: [2]f32 = @splat(0),
    sent_ground: bool = false,
    since_sent: u32 = 0,
    /// Whether it was held back last tick from a drop, or from blocks it was not sent, and turns.
    blocked: bool = false,
};

/// BotMark's message.
const chat_message = "Please do not spam!";
/// The deepest fall a player takes no harm from.
const safe_fall = 3;

fn wander(bot: *Bot) !void {
    if (bot.counters.get(.arrived_ns) == 0) {
        // On the ground at its spot, where the server moved it.
        _ = try arrive(bot, groundSpot(bot) orelse return still(bot), false);
        return;
    }
    const walk = &bot.walk;
    const random = bot.random.random();
    if (walk.chat_cooldown == 0) {
        try bot.chat(chat_message);
        walk.chat_cooldown = between(random, 150, 250);
    } else walk.chat_cooldown -= 1;
    if (walk.swing_cooldown == 0) {
        if (random.float(f64) < 0.01) {
            try bot.swing();
            walk.swing_cooldown = between(random, 20, 40);
        }
    } else walk.swing_cooldown -= 1;
    steer(bot);
    turn(bot);
    physics(bot);
    try sync(bot);
}

/// A whole number from `low` up to but not including `high`.
fn between(random: std.Random, low: u32, high: u32) u32 {
    return low + random.uintLessThan(u32, high - low);
}

fn within(random: std.Random, low: f64, high: f64) f64 {
    return low + random.float(f64) * (high - low);
}

/// Walks on or stands, jumping now and then as it walks and where it walks into a block, and
/// turning away from what a jump did not clear and from drops.
fn steer(bot: *Bot) void {
    const walk = &bot.walk;
    const random = bot.random.random();
    if (walk.walking) {
        if (walk.blocked or (bot.collided and !bot.on_ground and walk.velocity[1] < 0)) {
            const ahead = std.math.atan2(-walk.direction[0], walk.direction[1]);
            head(bot, ahead + std.math.pi + within(random, -std.math.pi / 2.0, std.math.pi / 2.0));
            walk.blocked = false;
        }
        const acceleration: f64 = if (bot.on_ground) 0.08 else 0.02;
        walk.velocity[0] += walk.direction[0] * acceleration;
        walk.velocity[2] += walk.direction[1] * acceleration;
        if (bot.on_ground and (bot.collided or (walk.jump_cooldown == 0 and random.float(f64) < 0.04))) {
            walk.velocity[1] = 0.42;
            bot.on_ground = false;
            walk.jump_cooldown = between(random, 15, 40);
        } else if (walk.jump_cooldown > 0) walk.jump_cooldown -= 1;
        walk.walk_ticks -|= 1;
        if (walk.walk_ticks == 0) {
            walk.walking = false;
            walk.walk_cooldown = between(random, 20, 80);
        }
        return;
    }
    if (walk.walk_cooldown == 0) {
        var angle = within(random, -std.math.pi, std.math.pi);
        // Past the edge, back toward the origin.
        const dx = bot.home()[0] - bot.position[0];
        const dz = bot.home()[2] - bot.position[2];
        if (dx * dx + dz * dz > wander_radius * wander_radius) angle = std.math.atan2(-dx, dz);
        walk.walk_ticks = between(random, 20, 60);
        walk.walking = true;
        head(bot, angle);
    } else walk.walk_cooldown -= 1;
    if (walk.jump_cooldown > 0) walk.jump_cooldown -= 1;
    walk.blocked = false;
}

/// Sets off walking toward the angle, turning its head there.
fn head(bot: *Bot, angle: f64) void {
    const walk = &bot.walk;
    walk.direction = .{ -@sin(angle), @cos(angle) };
    walk.turn_from = .{ bot.yaw, bot.pitch };
    walk.turn_to = .{ @floatCast(std.math.radiansToDegrees(angle)), @floatCast(within(bot.random.random(), -10, 10)) };
    walk.turned = 0;
}

/// Turns the head along an S curve over 20 ticks, toward where it walks or, standing, somewhere
/// at random every 40 to 100 ticks.
fn turn(bot: *Bot) void {
    const walk = &bot.walk;
    const random = bot.random.random();
    if (walk.turned >= 1) {
        if (walk.turn_cooldown != 0) {
            walk.turn_cooldown -= 1;
        } else if (!walk.walking) {
            walk.turn_from = .{ bot.yaw, bot.pitch };
            walk.turn_to = .{ @floatCast(within(random, -180, 180)), @floatCast(within(random, -30, 30)) };
            walk.turned = 0;
            walk.turn_cooldown = between(random, 40, 100);
        }
        return;
    }
    walk.turned = @min(1, walk.turned + 0.05);
    const t = 3 * walk.turned * walk.turned - 2 * walk.turned * walk.turned * walk.turned;
    var yaw = @rem(walk.turn_to[0] - walk.turn_from[0], 360);
    if (yaw > 180) yaw -= 360 else if (yaw < -180) yaw += 360;
    bot.yaw = @rem(walk.turn_from[0] + yaw * t, 360);
    bot.pitch = std.math.clamp(walk.turn_from[1] + (walk.turn_to[1] - walk.turn_from[1]) * t, -90, 90);
}

/// The move of a tick through the blocks, then gravity and drag, as vanilla's LivingEntity.travel
/// has them for a player walking on blocks of plain friction. A drop deeper than a fall a player
/// takes no harm from is not walked or jumped over the edge of.
fn physics(bot: *Bot) void {
    const walk = &bot.walk;
    const v = &walk.velocity;
    const blocks = blocksOf(bot) orelse return;
    const box = Blocks.Box.player(bot.position);
    // Blocks it was not sent hold it where it is.
    var moved = blocks.collide(box, v.*, bot.on_ground) orelse {
        v.* = @splat(0);
        walk.blocked = true;
        return;
    };
    if (moved[0] != 0 or moved[2] != 0) {
        const fall = blocks.drop(box.moved(moved), safe_fall) orelse safe_fall;
        if (fall >= safe_fall) {
            moved = blocks.collide(box, .{ 0, v[1], 0 }, bot.on_ground) orelse return;
            v[0] = 0;
            v[2] = 0;
            walk.blocked = true;
        }
    }
    const across = [2]bool{ moved[0] != v[0], moved[2] != v[2] };
    const vertical = moved[1] != v[1];
    bot.on_ground = vertical and v[1] < 0;
    bot.collided = across[0] or across[1];
    if (across[0]) v[0] = 0;
    if (across[1]) v[2] = 0;
    if (vertical) v[1] = 0;
    for (&bot.position, moved) |*axis, by| axis.* += by;
    v[1] = (v[1] - 0.08) * 0.98;
    const friction: f64 = if (bot.on_ground) 0.6 * 0.91 else 0.91;
    v[0] *= friction;
    v[2] *= friction;
    for (v) |*axis| if (@abs(axis.*) < 0.003) {
        axis.* = 0;
    };
}

/// Tells the server what changed since it last heard, or that the bot is still there once a
/// second, as BotMark's bots do.
fn sync(bot: *Bot) !void {
    const walk = &bot.walk;
    var moved = false;
    for (bot.position, walk.sent_position) |now, sent| moved = moved or @abs(now - sent) > 1e-4;
    const turned = @abs(bot.yaw - walk.sent_look[0]) > 0.01 or @abs(bot.pitch - walk.sent_look[1]) > 0.01;
    const since = walk.since_sent;
    walk.since_sent += 1;
    if (moved) {
        try bot.move(turned);
        walk.since_sent = 0;
    } else if (turned) {
        try bot.face();
        walk.since_sent = 0;
    } else if (bot.on_ground != walk.sent_ground or since >= 20) {
        try bot.stand();
        walk.since_sent = 0;
    }
    walk.sent_position = bot.position;
    walk.sent_look = .{ bot.yaw, bot.pitch };
    walk.sent_ground = bot.on_ground;
}

/// The bot's own spot in `spread`: a sunflower layout, which keeps neighbours about the spacing
/// apart however many bots there are.
fn spreadTarget(bot: *const Bot) [2]f64 {
    const index: f64 = @floatFromInt(bot.index + 1);
    const radius = @as(f64, spread_spacing) / @sqrt(std.math.pi) * @sqrt(index);
    const angle = index * golden_angle;
    return .{ bot.home()[0] + @cos(angle) * radius, bot.home()[2] + @sin(angle) * radius };
}

/// The bot's own spot in `spread` on a tiled world: the middle of a copy of its own, on a square
/// spiral of copies out from the one around the origin, so its view holds only that copy.
fn tiledTarget(bot: *const Bot) [2]f64 {
    const at = config.spotPosition(bot.index, .{ 0, 0, 0 }, tile.spacing);
    return .{ at[0], at[2] };
}

/// The bot's own spot in `spread`, as x and z.
fn spreadSpot(bot: *const Bot, terrain: @import("server.zig").Terrain) [2]f64 {
    return if (terrain == .tiled) tiledTarget(bot) else spreadTarget(bot);
}

fn spread(bot: *Bot, terrain: @import("server.zig").Terrain) !void {
    try standStill(bot, standAt(bot, terrain, spreadSpot(bot, terrain)));
}

/// Blocks from the origin where an exploring bot turns back, so its view stays inside the flat
/// world every server pregenerated.
const explore_reach: f64 = @floatFromInt((@import("server.zig").Terrain.flat.radius() - view_distance - 1) * 16);

/// Back and forth along a line of its own through the origin, turning where its view would leave
/// the pregenerated world, so every chunk it reaches is on disk and none is generated.
fn explore(bot: *Bot) !void {
    if (bot.counters.get(.arrived_ns) == 0) {
        _ = try arrive(bot, exploreStart(bot) orelse return still(bot), true);
        return;
    }
    // The heading is 0 flying out along the bot's line and pi flying back.
    var angle = @as(f64, @floatFromInt(bot.index + 1)) * golden_angle + bot.heading;
    const dx = bot.position[0] - bot.home()[0];
    const dz = bot.position[2] - bot.home()[2];
    if (dx * dx + dz * dz >= explore_reach * explore_reach and dx * @cos(angle) + dz * @sin(angle) > 0) {
        bot.heading = if (bot.heading == 0) std.math.pi else 0;
        angle += std.math.pi;
    }
    bot.position[0] += @cos(angle) * flight_speed;
    bot.position[2] += @sin(angle) * flight_speed;
    bot.yaw = yawOf(angle);
    try bot.move(true);
}

/// The bot's own spot in `build`, on a square grid around the origin.
pub fn buildTarget(bot: *const Bot, count: usize) [3]f64 {
    const side = std.math.sqrt(count) + 1;
    const column: f64 = @floatFromInt(bot.index % side);
    const row: f64 = @floatFromInt(bot.index / side);
    const half: f64 = @floatFromInt(side / 2);
    // Laid out from the origin, the same on every server, at the height of the ground the bot stands on.
    return .{
        @floor(bot.home()[0]) + 0.5 + (column - half) * build_spacing,
        bot.origin[1],
        @floor(bot.home()[2]) + 0.5 + (row - half) * build_spacing,
    };
}

fn build(bot: *Bot, count: usize) !void {
    const target = buildTarget(bot, count);
    if (!try arrive(bot, target, false)) return;
    try bot.stock(bot_module.item_stone);
    // The block east of the bot, standing on the ground it stands on.
    const at: [3]i32 = .{ @as(i32, @intFromFloat(@floor(target[0]))) + 1, @intFromFloat(@floor(target[1])), @intFromFloat(@floor(target[2])) };
    if (bot.ticks % 2 == 0) {
        try bot.place(.{ at[0], at[1] - 1, at[2] });
    } else {
        try bot.dig(at);
    }
    if ((bot.ticks + bot.index) % 20 == 0) try bot.move(false);
}

/// Moves toward a target at a speed and reports whether the bot is there. The first arrival
/// marks the bot arrived.
fn travel(bot: *Bot, target: [3]f64, speed: f64) !bool {
    var offset: [3]f64 = undefined;
    var distance: f64 = 0;
    for (&offset, bot.position, target) |*axis, from, to| {
        axis.* = to - from;
        distance += axis.* * axis.*;
    }
    distance = @sqrt(distance);
    if (distance < 1e-6) {
        bot.counters.mark(.arrived_ns, bot_module.now());
        return true;
    }
    const fraction = @min(1, speed / distance);
    for (&bot.position, offset) |*axis, delta| axis.* += delta * fraction;
    bot.yaw = yawOf(std.math.atan2(offset[2], offset[0]));
    try bot.move(true);
    return false;
}

/// Minecraft's yaw for a heading in the horizontal plane: zero faces +z, ninety faces -x.
fn yawOf(heading: f64) f32 {
    return @floatCast(std.math.radiansToDegrees(heading) - 90);
}
