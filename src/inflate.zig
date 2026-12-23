//! The start of a zlib stream, inflated as zlib's puff does: each Huffman code is decoded a bit at
//! a time from the counts of its code lengths, with no lookup table to build but the code length
//! code's, of 128 entries, which a dynamic block decodes hundreds of symbols in. Bots read most
//! packets only for their first few bytes, and building a block's tables for them was most of what
//! the bots spent, servers that send light with every block change above all.

const std = @import("std");

const max_bits = 15;
const max_literals = 288;
const max_distances = 30;

/// A canonical Huffman code: how many codes each length has, and the length of each symbol's.
/// Which symbol a code stands for is found as it is decoded, among the symbols of its length,
/// rather than sorted out for every symbol first: a packet read for its first bytes decodes few.
const Huffman = struct {
    counts: [max_bits + 1]u16,
    lengths: []const u8,

    /// The code of these lengths, refused where more codes are given than its lengths have
    /// room for. A code with room left over decodes until it meets a code it lacks.
    fn init(lengths: []const u8) error{InvalidCode}!Huffman {
        // Counted four apart, so no count waits on the one before it.
        var lanes: [4][max_bits + 1]u16 = @splat(@splat(0));
        var index: usize = 0;
        while (index + 4 <= lengths.len) : (index += 4) {
            inline for (0..4) |lane| lanes[lane][lengths[index + lane]] += 1;
        }
        for (lengths[index..]) |length| lanes[0][length] += 1;
        var code: Huffman = .{ .counts = undefined, .lengths = lengths };
        for (&code.counts, 0..) |*count, length| count.* = lanes[0][length] + lanes[1][length] + lanes[2][length] + lanes[3][length];
        var left: i32 = 1;
        for (1..max_bits + 1) |length| {
            left = left * 2 - code.counts[length];
            if (left < 0) return error.InvalidCode;
        }
        return code;
    }

    /// The symbol `rank` places past the first whose code is `length` bits long, in symbol
    /// order, which the counts say there is.
    fn symbol(self: *const Huffman, length: u8, rank: usize) u16 {
        const Chunk = @Vector(16, u8);
        var left = rank;
        var from: usize = 0;
        while (from + 16 <= self.lengths.len) : (from += 16) {
            const chunk: Chunk = self.lengths[from..][0..16].*;
            var mask: u16 = @bitCast(chunk == @as(Chunk, @splat(length)));
            const count = @popCount(mask);
            if (left < count) {
                for (0..left) |_| mask &= mask - 1;
                return @intCast(from + @ctz(mask));
            }
            left -= count;
        }
        for (self.lengths[from..], from..) |each, at| if (each == length) {
            if (left == 0) return @intCast(at);
            left -= 1;
        };
        unreachable;
    }
};

const fixed_literal_lengths: [max_literals]u8 = lengths: {
    var lengths: [max_literals]u8 = undefined;
    for (&lengths, 0..) |*length, at| length.* = if (at < 144) 8 else if (at < 256) 9 else if (at < 280) 7 else 8;
    break :lengths lengths;
};
const fixed_distance_lengths: [max_distances]u8 = @splat(5);

const fixed_literals: Huffman = fixed: {
    @setEvalBranchQuota(10_000);
    break :fixed Huffman.init(&fixed_literal_lengths) catch unreachable;
};

const fixed_distances: Huffman = Huffman.init(&fixed_distance_lengths) catch unreachable;

const length_base = [29]u16{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 };
const length_extra = [29]u4{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 };
const distance_base = [30]u16{ 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577 };
const distance_extra = [30]u4{ 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13 };

/// The order a dynamic block gives the lengths of its code length code in.
const length_order = [19]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };

pub const Error = error{ EndOfStream, InvalidCode, InvalidStream };

/// The code length code looked up by its next `short_bits` bits as they come, each entry its
/// symbol and its length in the high byte, zero where the code has none.
const short_bits = 7;
const ShortTable = [1 << short_bits]u16;

fn shortTable(code: *const Huffman) ShortTable {
    // The first code of each length, which its symbols take in order.
    var next: [short_bits + 1]u32 = undefined;
    var first: u32 = 0;
    for (1..short_bits + 1) |length| {
        next[length] = first;
        first = (first + code.counts[length]) << 1;
    }
    var table: ShortTable = @splat(0);
    for (code.lengths, 0..) |length, symbol| if (length != 0) {
        // Codes go first bit first, so the table is indexed by their bits reversed.
        const reversed = @bitReverse(@as(u7, @intCast(next[length] << @intCast(short_bits - length))));
        next[length] += 1;
        var fill: usize = reversed;
        while (fill < table.len) : (fill += @as(usize, 1) << @intCast(length)) table[fill] = @as(u16, @intCast(symbol)) | @as(u16, length) << 8;
    };
    return table;
}

const State = struct {
    input: []const u8,
    position: usize = 0,
    held: u64 = 0,
    held_count: u7 = 0,
    output: []u8,
    written: usize = 0,

    /// Takes in as many whole bytes as the held bits have room for.
    fn refill(self: *State) void {
        while (self.held_count <= 56 and self.position < self.input.len) {
            self.held |= @as(u64, self.input[self.position]) << @intCast(self.held_count);
            self.position += 1;
            self.held_count += 8;
        }
    }

    fn take(self: *State, count: u7) void {
        self.held >>= @intCast(count);
        self.held_count -= count;
    }

    fn bits(self: *State, count: u5) Error!u32 {
        if (self.held_count < count) {
            self.refill();
            if (self.held_count < count) return error.EndOfStream;
        }
        const value: u32 = @intCast(self.held & ((@as(u64, 1) << count) - 1));
        self.take(count);
        return value;
    }

    fn decode(self: *State, code: *const Huffman) Error!u16 {
        if (self.held_count < max_bits) self.refill();
        var value: i32 = 0;
        var first: i32 = 0;
        for (1..max_bits + 1) |length| {
            if (length > self.held_count) return error.EndOfStream;
            value |= @intCast((self.held >> @intCast(length - 1)) & 1);
            const count: i32 = code.counts[length];
            if (value - count < first) {
                self.take(@intCast(length));
                return code.symbol(@intCast(length), @intCast(value - first));
            }
            first = (first + count) << 1;
            value <<= 1;
        }
        return error.InvalidCode;
    }

    fn decodeShort(self: *State, table: *const ShortTable) Error!u16 {
        if (self.held_count < short_bits) self.refill();
        const entry = table[@intCast(self.held & (table.len - 1))];
        const length: u7 = @intCast(entry >> 8);
        if (length == 0) return if (self.held_count < short_bits) error.EndOfStream else error.InvalidCode;
        if (length > self.held_count) return error.EndOfStream;
        self.take(length);
        return entry & 0xff;
    }

    fn full(self: *const State) bool {
        return self.written == self.output.len;
    }

    fn stored(self: *State) Error!void {
        // A stored block starts at the next byte, and the whole bytes held go back to the input.
        self.position -= self.held_count / 8;
        self.held = 0;
        self.held_count = 0;
        if (self.input.len - self.position < 4) return error.EndOfStream;
        const length = std.mem.readInt(u16, self.input[self.position..][0..2], .little);
        const complement = std.mem.readInt(u16, self.input[self.position + 2 ..][0..2], .little);
        if (length != ~complement) return error.InvalidStream;
        self.position += 4;
        const taken = @min(length, self.output.len - self.written);
        if (self.input.len - self.position < taken) return error.EndOfStream;
        @memcpy(self.output[self.written..][0..taken], self.input[self.position..][0..taken]);
        self.written += taken;
        self.position += taken;
    }

    fn codes(self: *State, literals: *const Huffman, distances: *const Huffman) Error!void {
        while (!self.full()) {
            const symbol = try self.decode(literals);
            if (symbol < 256) {
                self.output[self.written] = @intCast(symbol);
                self.written += 1;
                continue;
            }
            if (symbol == 256) return;
            const index = symbol - 257;
            if (index >= length_base.len) return error.InvalidStream;
            const length = length_base[index] + try self.bits(length_extra[index]);
            const place = try self.decode(distances);
            if (place >= distance_base.len) return error.InvalidStream;
            const distance = distance_base[place] + try self.bits(distance_extra[place]);
            if (distance > self.written) return error.InvalidStream;
            // Byte by byte, as a match may overlap what it copies, and only as far as wanted.
            for (0..@min(length, self.output.len - self.written)) |_| {
                self.output[self.written] = self.output[self.written - distance];
                self.written += 1;
            }
        }
    }

    fn dynamic(self: *State) Error!void {
        const literal_count = try self.bits(5) + 257;
        const distance_count = try self.bits(5) + 1;
        const length_count = try self.bits(4) + 4;
        if (literal_count > 286 or distance_count > max_distances) return error.InvalidStream;
        var lengths: [max_literals + max_distances]u8 = @splat(0);
        for (length_order[0..length_count]) |symbol| lengths[symbol] = @intCast(try self.bits(3));
        const length_code = shortTable(&try Huffman.init(lengths[0..19]));
        var index: usize = 0;
        while (index < literal_count + distance_count) {
            const symbol = try self.decodeShort(&length_code);
            if (symbol < 16) {
                lengths[index] = @intCast(symbol);
                index += 1;
                continue;
            }
            const value: u8, const repeat = switch (symbol) {
                16 => .{ if (index == 0) return error.InvalidStream else lengths[index - 1], 3 + try self.bits(2) },
                17 => .{ 0, 3 + try self.bits(3) },
                else => .{ 0, 11 + try self.bits(7) },
            };
            if (index + repeat > literal_count + distance_count) return error.InvalidStream;
            @memset(lengths[index..][0..repeat], value);
            index += repeat;
        }
        if (lengths[256] == 0) return error.InvalidStream;
        const literals = try Huffman.init(lengths[0..literal_count]);
        const distances = try Huffman.init(lengths[literal_count..][0..distance_count]);
        return self.codes(&literals, &distances);
    }
};

/// The first `output.len` bytes the zlib stream in `compressed` decodes to, inflating no further,
/// and how many bytes of the stream it read for them, at most: any stream that starts with those
/// bytes decodes to the same. Fails when `compressed` ends before them, as it does when only the
/// start of a stream was decrypted, or when the stream itself ends first. The stream's checksum,
/// at its end, goes unchecked.
pub fn start(compressed: []const u8, output: []u8) Error!usize {
    if (compressed.len < 2) return error.EndOfStream;
    const method = compressed[0];
    const flags = compressed[1];
    if (method & 0x0f != 8 or (@as(u16, method) << 8 | flags) % 31 != 0 or flags & 0x20 != 0) return error.InvalidStream;
    var state: State = .{ .input = compressed[2..], .output = output };
    while (!state.full()) {
        const last = try state.bits(1) == 1;
        switch (try state.bits(2)) {
            0 => try state.stored(),
            1 => try state.codes(&fixed_literals, &fixed_distances),
            2 => try state.dynamic(),
            else => return error.InvalidStream,
        }
        if (last and !state.full()) return error.InvalidStream;
    }
    return 2 + state.position;
}

/// The starts of streams inflated lately, by their first bytes. A server sends many players the
/// same packet, compressed the same, which every bot but the first finds here rather than
/// inflating it again: every player is sent light with every block changed near it, each
/// packet's tables hundreds of codes to decode. An entry is keyed by every byte `start` read for
/// it, compared whole: inflating is a function of the bits it consumes, all of which lie in those
/// bytes, so a stream that begins with them decodes to the same start however it goes on. A
/// stream's whole bytes could not be the key, as a bot decrypts only the start of a packet.
pub const Recent = struct {
    entries: [slots]Entry = @splat(.{}),

    const slots = 256;
    /// The most of a stream an entry keeps, past which a start is not kept.
    const key_maximum = 256;
    /// The most of a start an entry keeps.
    pub const output_maximum = 16;
    /// How much of a stream picks its slot.
    const hashed = 32;

    const Entry = struct {
        hash: u64 = 0,
        key_len: u16 = 0,
        output_len: u8 = 0,
        key: [key_maximum]u8 = undefined,
        output: [output_maximum]u8 = undefined,
    };

    fn hashOf(compressed: []const u8) u64 {
        return std.hash.Wyhash.hash(0, compressed[0..@min(compressed.len, hashed)]);
    }

    /// The first `output.len` bytes of the stream, as `start` decodes them. Starts longer than an
    /// entry keeps, as of the chunks bots read the ground of, are inflated each time.
    pub fn first(self: *Recent, compressed: []const u8, output: []u8) Error!void {
        if (output.len > output_maximum) {
            _ = try start(compressed, output);
            return;
        }
        const hash = hashOf(compressed);
        const entry = &self.entries[hash % slots];
        if (entry.key_len != 0 and entry.hash == hash and entry.output_len >= output.len and compressed.len >= entry.key_len and
            std.mem.eql(u8, compressed[0..entry.key_len], entry.key[0..entry.key_len]))
        {
            @memcpy(output, entry.output[0..output.len]);
            return;
        }
        const read = try start(compressed, output);
        if (read > key_maximum) return;
        entry.* = .{ .hash = hash, .key_len = @intCast(read), .output_len = @intCast(output.len) };
        @memcpy(entry.key[0..read], compressed[0..read]);
        @memcpy(entry.output[0..output.len], output);
    }
};

test "a zlib stream's first bytes inflate from its start alone, whatever its blocks" {
    var encoder: @import("deflate").Encoder = try .init(std.testing.allocator, 6);
    defer encoder.deinit();
    var prng: std.Random.DefaultPrng = .init(1);
    var data: [64 * 1024]u8 = undefined;
    var compressed: [80 * 1024]u8 = undefined;
    var other: [80 * 1024]u8 = undefined;
    var output: [4096]u8 = undefined;
    // Random bytes, which are stored, a short text, which takes the fixed code, runs from the
    // first byte, and a chunk's shape of a short header and long runs, which take dynamic codes.
    for (0..40) |round| {
        const size: usize = switch (round % 4) {
            0 => size: {
                prng.random().bytes(&data);
                break :size data.len;
            },
            1 => size: {
                @memcpy(data[0..11], "hello hello");
                break :size 11;
            },
            2 => size: {
                @memset(&data, @truncate(round));
                break :size 1 + prng.random().uintLessThan(usize, data.len);
            },
            else => size: {
                prng.random().bytes(data[0..16]);
                for (data[16..], 16..) |*byte, index| byte.* = @truncate(index / (1 + round * 31) + prng.random().uintLessThan(u8, 2));
                break :size data.len;
            },
        };
        const stream = try encoder.encode(data[0..size], &compressed);
        for ([_]usize{ 1, 9, 16, 2048, output.len }) |asked| {
            const wanted = @min(asked, size);
            const read = try start(stream, output[0..wanted]);
            try std.testing.expectEqualSlices(u8, data[0..wanted], output[0..wanted]);
            // What it says it read is enough to decode them again, and decodes to them whatever
            // follows it, which is what lets `Recent` key a start by those bytes alone.
            _ = try start(stream[0..read], output[0..wanted]);
            try std.testing.expectEqualSlices(u8, data[0..wanted], output[0..wanted]);
            @memcpy(other[0..read], stream[0..read]);
            prng.random().bytes(other[read..stream.len]);
            _ = try start(other[0..stream.len], output[0..wanted]);
            try std.testing.expectEqualSlices(u8, data[0..wanted], output[0..wanted]);
        }
        // Too little of the stream fails rather than decoding something else, and so does asking
        // for more than it holds.
        try std.testing.expectError(error.EndOfStream, start(stream[0..2], output[0..@min(16, size)]));
        if (size < output.len) try std.testing.expect(std.meta.isError(start(stream, output[0 .. size + 1])));
    }
}

test "a stream's start comes from the starts inflated lately only where the stream begins the same" {
    var encoder: @import("deflate").Encoder = try .init(std.testing.allocator, 6);
    defer encoder.deinit();
    var recent: Recent = .{};
    var prng: std.Random.DefaultPrng = .init(2);
    var data: [4096]u8 = undefined;
    var compressed: [2][8192]u8 = undefined;
    var output: [Recent.output_maximum]u8 = undefined;
    for (0..200) |_| {
        // Two packets alike but for their first byte, or but for their last, each read twice.
        prng.random().bytes(data[0..64]);
        for (data[64..], 64..) |*byte, index| byte.* = @truncate(index / 100);
        const first = try encoder.encode(&data, &compressed[0]);
        const change = if (prng.random().boolean()) 0 else data.len - 1;
        data[change] +%= 1;
        const second = try encoder.encode(&data, &compressed[1]);
        for ([_][]const u8{ first, second, first, second }, [_]u8{ 0, 1, 0, 1 }) |stream, which| {
            const wanted = 1 + prng.random().uintLessThan(usize, output.len);
            try recent.first(stream, output[0..wanted]);
            var expected: [Recent.output_maximum]u8 = undefined;
            _ = try start(stream, expected[0..wanted]);
            try std.testing.expectEqualSlices(u8, expected[0..wanted], output[0..wanted]);
            if (which == 1 and change == 0) try std.testing.expectEqual(data[0], output[0]);
        }
    }
}
