//! Copies one tile of a pregenerated world into a square grid of copies, every chunk written to
//! the world's own files as the server saved it, so runs where players spread far apart stream
//! real terrain everywhere, from disk, without generating a world that large: generating real
//! terrain takes the time of minutes per thousand chunks, and copying it far less. The copying is
//! quick enough that CI keeps only the tile, which is small, and copies it out where it runs.
//!
//! The tile is a square of chunks around the origin well wider than a player's view, so a player
//! in the middle of a copy sees only that copy. Vanilla's chunks record their own position, and
//! those of their block entities and scheduled ticks, which every copy moves with it. Structure
//! records are left as the tile had them, as the bench uses none, and entity and point of interest
//! files are left out, as the worlds hold no entities and points of interest come back from the
//! blocks. SteelMC keeps those positions relative to the chunk, so its copies are its saved chunks
//! as they are, in other slots.

const std = @import("std");
const deflate = @import("deflate");
const nbt = @import("nbt");

/// Chunks along each side of the tile: the square pregenerating covers, nearly twice a view of
/// eight chunks either way, so the views of players in neighbouring copies never meet.
pub const tile_chunks = 32;
/// The tile's first chunk along each axis, so it is centred on the origin.
pub const tile_start = -tile_chunks / 2;
/// Copies either way of the tile along each axis: 23 by 23 copies, room for 512 players.
pub const reach = 11;
/// Blocks between the middles of neighbouring copies.
pub const spacing = tile_chunks * 16;

pub const Format = enum { vanilla, steel };

/// Turns the tile of the world in `directory` into the grid of copies, in place, unless it has
/// been already, which a file in the world's directory tells. Region files are written on every
/// core, each by a writer of its own.
pub fn tile(allocator: std.mem.Allocator, io: std.Io, directory: []const u8, format: Format) !void {
    const marker = try std.fs.path.join(allocator, &.{ directory, "tiled" });
    const cwd = std.Io.Dir.cwd();
    if (cwd.access(io, marker, .{})) |_| return else |_| {}
    const dimension = switch (format) {
        .vanilla => try std.fs.path.join(allocator, &.{ directory, "world/dimensions/minecraft/overworld" }),
        .steel => try std.fs.path.join(allocator, &.{ directory, "saves/minecraft/worlds/overworld" }),
    };
    const extension = switch (format) {
        .vanilla => "mca",
        .steel => "srg",
    };
    const region = try std.fs.path.join(allocator, &.{ dimension, "region" });
    const source = try Source.read(allocator, io, region, extension, format);
    const output = try std.fs.path.join(allocator, &.{ dimension, "region.tiled" });
    cwd.deleteTree(io, output) catch {};
    try cwd.createDirPath(io, output);

    // Every region file any copy reaches.
    const low = regionOf(tile_start - reach * tile_chunks);
    const high = regionOf(tile_start + (reach + 1) * tile_chunks - 1);
    const side: u32 = @intCast(high - low + 1);
    var work: Work = .{ .io = io, .source = &source, .output = output, .extension = extension, .low = low, .side = side };
    const workers = @min(try std.Thread.getCpuCount(), side * side);
    // The compressor allocates through a context only one thread may set at a time.
    const writers = try allocator.alloc(RegionWriter, workers);
    for (writers) |*writer| writer.* = try .init(std.heap.smp_allocator, format, source.version);
    defer for (writers) |*writer| writer.deinit();
    const results = try allocator.alloc(anyerror!void, workers);
    const threads = try allocator.alloc(std.Thread, workers - 1);
    for (threads, writers[1..], results[1..]) |*thread, *writer, *result| {
        thread.* = try std.Thread.spawn(.{}, Work.run, .{ &work, writer, result });
    }
    work.run(&writers[0], &results[0]);
    for (threads) |thread| thread.join();
    for (results) |result| try result;
    std.debug.assert(work.chunks.load(.monotonic) == (2 * reach + 1) * (2 * reach + 1) * tile_chunks * tile_chunks);

    try cwd.deleteTree(io, region);
    try cwd.rename(output, cwd, region, io);
    if (format == .vanilla) for ([_][]const u8{ "entities", "poi" }) |name| {
        try cwd.deleteTree(io, try std.fs.path.join(allocator, &.{ dimension, name }));
    };
    try cwd.writeFile(io, .{ .sub_path = marker, .data = "" });
    std.log.info("tiled {d} chunks into {d} by {d} copies on {d} threads", .{ work.chunks.load(.monotonic), 2 * reach + 1, 2 * reach + 1, workers });
}

/// The region files of the grid, which the writers take one at a time.
const Work = struct {
    io: std.Io,
    source: *const Source,
    output: []const u8,
    extension: []const u8,
    /// The first region along each axis, and how many there are along each.
    low: i32,
    side: u32,
    next: std.atomic.Value(u32) = .init(0),
    chunks: std.atomic.Value(usize) = .init(0),

    fn run(self: *Work, writer: *RegionWriter, result: *anyerror!void) void {
        result.* = self.write(writer);
    }

    fn write(self: *Work, writer: *RegionWriter) !void {
        var name: [std.fs.max_path_bytes]u8 = undefined;
        while (true) {
            const at = self.next.fetchAdd(1, .monotonic);
            if (at >= self.side * self.side) return;
            const region_x = self.low + @as(i32, @intCast(at % self.side));
            const region_z = self.low + @as(i32, @intCast(at / self.side));
            writer.begin();
            var count: usize = 0;
            for (0..32) |local_z| for (0..32) |local_x| {
                const x = region_x * 32 + @as(i32, @intCast(local_x));
                const z = region_z * 32 + @as(i32, @intCast(local_z));
                const from = copyOf(x) orelse continue;
                const from_z = copyOf(z) orelse continue;
                const chunk = self.source.chunk(from.chunk, from_z.chunk) orelse return error.TileIncomplete;
                try writer.add(local_x + local_z * 32, chunk, .{ x - from.chunk, z - from_z.chunk });
                count += 1;
            };
            _ = self.chunks.fetchAdd(count, .monotonic);
            const path = try std.fmt.bufPrint(&name, "{s}/r.{d}.{d}.{s}", .{ self.output, region_x, region_z, self.extension });
            try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = writer.finish() });
        }
    }
};

/// The region file a chunk coordinate falls in.
fn regionOf(chunk: i32) i32 {
    return @divFloor(chunk, 32);
}

/// The tile's chunk a copy's chunk is the copy of, if the coordinate falls in a copy.
fn copyOf(chunk: i32) ?struct { chunk: i32 } {
    const copy = @divFloor(chunk - tile_start, tile_chunks);
    if (copy < -reach or copy > reach) return null;
    return .{ .chunk = chunk - copy * tile_chunks };
}

test "every copy of a chunk maps back to the tile" {
    try std.testing.expectEqual(@as(i32, tile_start), copyOf(tile_start).?.chunk);
    try std.testing.expectEqual(@as(i32, tile_start), copyOf(tile_start + tile_chunks).?.chunk);
    try std.testing.expectEqual(@as(i32, tile_start + tile_chunks - 1), copyOf(tile_start - 1).?.chunk);
    try std.testing.expectEqual(@as(?@TypeOf(copyOf(0).?), null), copyOf(tile_start + (reach + 1) * tile_chunks));
    try std.testing.expect(copyOf(tile_start - reach * tile_chunks) != null);
    try std.testing.expectEqual(@as(?@TypeOf(copyOf(0).?), null), copyOf(tile_start - reach * tile_chunks - 1));
}

/// A chunk of the tile as its region file held it.
const Chunk = struct {
    /// Vanilla: the NBT, decompressed once for every copy. SteelMC: the compressed chunk.
    data: []const u8,
    compression: u8 = 0,
    /// SteelMC: the chunk's status, from its region table.
    status: u8 = 0,
    timestamp: u32 = 0,
    /// Vanilla: the ints in the NBT that hold positions, which each copy moves.
    positions: []const Position = &.{},
};

/// An int in a vanilla chunk's NBT that a copy moves: by the copy's offset in chunks along an
/// axis, times a scale, 1 for the chunk's own position and 16 for a block's.
const Position = struct {
    offset: u32,
    value: i32,
    axis: u1,
    scale: i32,
};

/// The tile's chunks, read from the region files it spans.
const Source = struct {
    chunks: [tile_chunks * tile_chunks]?Chunk,
    /// SteelMC's format version, which the copies keep.
    version: u16,

    fn read(allocator: std.mem.Allocator, io: std.Io, region: []const u8, extension: []const u8, format: Format) !Source {
        var source: Source = .{ .chunks = @splat(null), .version = 0 };
        var reader: ChunkReader = try .init(allocator);
        defer reader.deinit();
        var region_x = regionOf(tile_start);
        while (region_x <= regionOf(tile_start + tile_chunks - 1)) : (region_x += 1) {
            var region_z = regionOf(tile_start);
            while (region_z <= regionOf(tile_start + tile_chunks - 1)) : (region_z += 1) {
                const name = try std.fmt.allocPrint(allocator, "{s}/r.{d}.{d}.{s}", .{ region, region_x, region_z, extension });
                const bytes = try std.Io.Dir.cwd().readFileAlloc(io, name, allocator, .limited(1 << 30));
                for (0..tile_chunks) |z| for (0..tile_chunks) |x| {
                    const chunk_x = tile_start + @as(i32, @intCast(x));
                    const chunk_z = tile_start + @as(i32, @intCast(z));
                    if (regionOf(chunk_x) != region_x or regionOf(chunk_z) != region_z) continue;
                    const index: usize = @intCast(@mod(chunk_x, 32) + @mod(chunk_z, 32) * 32);
                    source.chunks[x + z * tile_chunks] = switch (format) {
                        .vanilla => if (try vanillaChunk(bytes, index)) |found| try reader.decode(allocator, found) else null,
                        .steel => try steelChunk(bytes, index, &source.version),
                    };
                };
            }
        }
        return source;
    }

    fn chunk(self: *const Source, x: i32, z: i32) ?Chunk {
        return self.chunks[@intCast((x - tile_start) + (z - tile_start) * tile_chunks)];
    }
};

/// Decompresses vanilla chunks and finds the positions in them.
const ChunkReader = struct {
    decoder: deflate.Decoder,
    buffer: []u8,
    nodes: []nbt.Node,
    stack: []nbt.Frame,

    fn init(allocator: std.mem.Allocator) !ChunkReader {
        return .{
            .decoder = try .init(allocator),
            .buffer = try allocator.alloc(u8, 16 << 20),
            .nodes = try allocator.alloc(nbt.Node, 1 << 18),
            .stack = try allocator.alloc(nbt.Frame, 512),
        };
    }

    fn deinit(self: *ChunkReader) void {
        self.decoder.deinit();
    }

    /// The chunk with its NBT decompressed into memory of its own: its position, and the positions
    /// of its block entities and scheduled ticks.
    fn decode(self: *ChunkReader, allocator: std.mem.Allocator, chunk: Chunk) !Chunk {
        const data = try allocator.dupe(u8, try self.decoder.decode(chunk.data, self.buffer));
        const document = try nbt.scan_named(data, self.nodes, self.stack);
        var positions: std.ArrayList(Position) = .empty;
        try positions.append(allocator, try position(data, document.childNamed("xPos") orelse return error.InvalidChunk, 0, 1));
        try positions.append(allocator, try position(data, document.childNamed("zPos") orelse return error.InvalidChunk, 1, 1));
        for ([_][]const u8{ "block_entities", "block_ticks", "fluid_ticks" }) |name| {
            const list = document.childNamed(name) orelse continue;
            var entries = list.childIterator(document.nodes);
            while (entries.next()) |entry| {
                if (entry.tag != .compound) continue;
                try positions.append(allocator, try position(data, entry.childNamed(document.nodes, "x") orelse return error.InvalidChunk, 0, 16));
                try positions.append(allocator, try position(data, entry.childNamed(document.nodes, "z") orelse return error.InvalidChunk, 1, 16));
            }
        }
        var decoded = chunk;
        decoded.data = data;
        decoded.positions = positions.items;
        return decoded;
    }

    fn position(data: []const u8, node: nbt.Node, axis: u1, scale: i32) !Position {
        return .{ .offset = @intCast(node.payload.ptr - data.ptr), .value = try node.int(), .axis = axis, .scale = scale };
    }
};

/// Anvil: a table of sector offsets and counts, a table of timestamps, then sectors holding each
/// chunk's length, compression type and compressed NBT.
fn vanillaChunk(bytes: []const u8, index: usize) !?Chunk {
    if (bytes.len < 8192) return error.InvalidRegion;
    const location = std.mem.readInt(u32, bytes[index * 4 ..][0..4], .big);
    const sector = location >> 8;
    if (sector == 0) return null;
    const start = sector * 4096;
    if (start + 5 > bytes.len) return error.InvalidRegion;
    const length = std.mem.readInt(u32, bytes[start..][0..4], .big);
    if (length < 1 or start + 4 + length > bytes.len) return error.InvalidRegion;
    const compression = bytes[start + 4];
    // Zlib, vanilla's default. Others, and chunks too large for their region file, are not
    // expected of a fresh world.
    if (compression != 2) return error.UnsupportedCompression;
    return .{ .data = bytes[start + 5 .. start + 4 + length], .compression = compression, .timestamp = std.mem.readInt(u32, bytes[4096 + index * 4 ..][0..4], .big) };
}

/// SteelMC: a header with its magic and format version, a table of sector offsets, sizes and
/// statuses, then sectors holding each compressed chunk.
fn steelChunk(bytes: []const u8, index: usize, version: *u16) !?Chunk {
    if (bytes.len < 8 + 8192 or !std.mem.eql(u8, bytes[0..4], "STLR")) return error.InvalidRegion;
    version.* = std.mem.readInt(u16, bytes[4..6], .little);
    const entry = bytes[8 + index * 8 ..][0..8];
    const sector = std.mem.readInt(u32, entry[0..4], .little);
    if (sector == 0) return null;
    const size = std.mem.readInt(u24, entry[4..7], .little);
    const start = @as(usize, sector) * 4096;
    if (start + size > bytes.len) return error.InvalidRegion;
    return .{ .data = bytes[start .. start + size], .status = entry[7] };
}

/// Builds one region file at a time.
const RegionWriter = struct {
    allocator: std.mem.Allocator,
    format: Format,
    version: u16,
    bytes: std.ArrayList(u8) = .empty,
    encoder: deflate.Encoder,
    /// A copy of a chunk's NBT, moved.
    nbt_buffer: []u8,
    compressed: []u8,

    fn init(allocator: std.mem.Allocator, format: Format, version: u16) !RegionWriter {
        return .{
            .allocator = allocator,
            .format = format,
            .version = version,
            .encoder = try .init(allocator, 6),
            .nbt_buffer = try allocator.alloc(u8, 16 << 20),
            .compressed = try allocator.alloc(u8, 17 << 20),
        };
    }

    fn deinit(self: *RegionWriter) void {
        self.encoder.deinit();
        self.allocator.free(self.nbt_buffer);
        self.allocator.free(self.compressed);
        self.bytes.deinit(self.allocator);
    }

    fn header(self: *const RegionWriter) usize {
        return switch (self.format) {
            .vanilla => 8192,
            .steel => 3 * 4096,
        };
    }

    fn begin(self: *RegionWriter) void {
        self.bytes.clearRetainingCapacity();
        self.bytes.appendNTimes(self.allocator, 0, self.header()) catch unreachable;
        if (self.format == .steel) {
            @memcpy(self.bytes.items[0..4], "STLR");
            std.mem.writeInt(u16, self.bytes.items[4..6], self.version, .little);
        }
    }

    /// Adds a copy of a chunk at a slot, moved `copy` chunks along each axis from the tile.
    fn add(self: *RegionWriter, index: usize, chunk: Chunk, copy: [2]i32) !void {
        const sector: u32 = @intCast(self.bytes.items.len / 4096);
        switch (self.format) {
            .vanilla => {
                const moved = try self.move(chunk, copy);
                try self.bytes.ensureUnusedCapacity(self.allocator, moved.len + 5 + 4096);
                var length: [4]u8 = undefined;
                std.mem.writeInt(u32, &length, @intCast(moved.len + 1), .big);
                self.bytes.appendSliceAssumeCapacity(&length);
                self.bytes.appendAssumeCapacity(chunk.compression);
                self.bytes.appendSliceAssumeCapacity(moved);
                self.pad();
                const sectors: u32 = @intCast(self.bytes.items.len / 4096 - sector);
                if (sectors > 255) return error.ChunkTooLarge;
                std.mem.writeInt(u32, self.bytes.items[index * 4 ..][0..4], sector << 8 | sectors, .big);
                std.mem.writeInt(u32, self.bytes.items[4096 + index * 4 ..][0..4], chunk.timestamp, .big);
            },
            .steel => {
                try self.bytes.appendSlice(self.allocator, chunk.data);
                self.pad();
                const entry = self.bytes.items[8 + index * 8 ..][0..8];
                std.mem.writeInt(u32, entry[0..4], sector, .little);
                std.mem.writeInt(u24, entry[4..7], @intCast(chunk.data.len), .little);
                entry[7] = chunk.status;
            },
        }
    }

    /// Pads the file to a whole sector.
    fn pad(self: *RegionWriter) void {
        const start = self.bytes.items.len;
        self.bytes.appendNTimes(self.allocator, 0, (4096 - start % 4096) % 4096) catch unreachable;
    }

    fn finish(self: *RegionWriter) []const u8 {
        return self.bytes.items;
    }

    /// A vanilla chunk moved along each axis: its NBT with every position moved, compressed.
    fn move(self: *RegionWriter, chunk: Chunk, copy: [2]i32) ![]const u8 {
        if (chunk.data.len > self.nbt_buffer.len) return error.ChunkTooLarge;
        const data = self.nbt_buffer[0..chunk.data.len];
        @memcpy(data, chunk.data);
        for (chunk.positions) |at| std.mem.writeInt(i32, data[at.offset..][0..4], at.value + copy[at.axis] * at.scale, .big);
        return self.encoder.encode(data, self.compressed);
    }
};
