//! Decrypts any stretch of an AES-CFB8 stream on its own. Each byte's mask comes from the 16 bytes
//! of ciphertext before it alone, so whoever keeps the ciphertext as it came decrypts only what it
//! reads, wherever that is, and several bytes at once.

const std = @import("std");
const aes = std.crypto.core.aes;
const rounds = aes.Aes128.rounds;

/// How much ciphertext before a byte decrypting it reads.
pub const lead = 16;
/// Bytes decrypted at once: the blocks that fill the AES units for the latency of one.
pub const step = 8;
/// How far past the stretch decrypted the stream and the output are read and written, as each
/// step takes all its bytes.
pub const slack = step - 1;

pub const Decipher = struct {
    key: aes.AesEncryptCtx(aes.Aes128),
    /// What stands before the stream's first byte: the shared secret, as Minecraft has it.
    secret: [lead]u8,

    pub fn init(secret: [lead]u8) Decipher {
        return .{ .key = aes.Aes128.initEnc(secret), .secret = secret };
    }

    /// The `step` bytes at `at`, whose `lead` bytes before them are in the stream too.
    pub inline fn bytes(self: *const Decipher, stream: []const u8, at: usize) [step]u8 {
        const around = stream[at - lead ..][0 .. lead + step];
        if (comptime aes.has_hardware_support) return vector(&self.key.key_schedule.round_keys, around);
        var out: [step]u8 = undefined;
        inline for (&out, 0..) |*byte, index| {
            var mask: [16]u8 = undefined;
            self.key.encrypt(&mask, around[index..][0..16]);
            byte.* = around[lead + index] ^ mask[0];
        }
        return out;
    }

    /// `stream[from..to]` into the start of `out`.
    pub fn stretch(self: *const Decipher, stream: []const u8, from: usize, to: usize, out: []u8) void {
        var at = from;
        while (at < to) : (at += step) out[at - from ..][0..step].* = self.bytes(stream, at);
    }

    inline fn vector(keys: *const [rounds + 1]aes.Block, around: *const [lead + step]u8) [step]u8 {
        const Blocks = aes.BlockVec(step);
        const width = Blocks.native_word_size;
        const wide = width / 16;
        const Word = @Vector(width, u8);
        const Repr = @typeInfo(@FieldType(Blocks, "repr")).array.child;
        // Each block is the 16 bytes before its byte, loaded straight into a register: written to
        // memory first, loading them together would wait on the store of each.
        const load = struct {
            inline fn word(from: *const [lead + step]u8, comptime first: usize) Word {
                var value: @Vector(16, u8) = from[first..][0..16].*;
                if (wide == 1) return value;
                var joined: Word = @splat(0);
                inline for (0..wide) |lane| {
                    value = from[first + lane ..][0..16].*;
                    const mask = comptime mask: {
                        var indices: [width]i32 = undefined;
                        for (&indices, 0..) |*index, position| index.* = if (position / 16 == lane) ~@as(i32, @intCast(position % 16)) else @intCast(position);
                        break :mask indices;
                    };
                    const padding: @Vector(width - 16, u8) = @splat(0);
                    joined = @shuffle(u8, joined, std.simd.join(value, padding), mask);
                }
                return joined;
            }
        }.word;
        const round = struct {
            inline fn key(from: *const [rounds + 1]aes.Block, index: usize) Blocks {
                const repeated: Repr = std.simd.repeat(2 * wide, from[index].repr);
                return .{ .repr = @splat(repeated) };
            }
        }.key;
        var blocks: Blocks = undefined;
        inline for (&blocks.repr, 0..) |*repr, index| repr.* = @bitCast(load(around, index * wide));
        blocks = blocks.xorBlocks(round(keys, 0));
        inline for (1..rounds) |index| blocks = blocks.encrypt(round(keys, index));
        blocks = blocks.encryptLast(round(keys, rounds));
        // The first byte of every block, the blocks of a register in different lanes of it.
        var gathered: Repr = @splat(0);
        inline for (blocks.repr, 0..) |repr, index| gathered |= (repr & @as(Repr, @splat(0xff))) << @splat(8 * wide * index);
        var masks: u64 = 0;
        inline for (0..wide) |lane| masks |= gathered[2 * lane] << (8 * lane);
        return @bitCast(std.mem.readInt(u64, around[lead..][0..step], .little) ^ masks);
    }
};

test "any stretch of a stream decrypts on its own, as the whole of it does" {
    const java = @import("minecraft_java");
    var prng: std.Random.DefaultPrng = .init(3);
    const random = prng.random();
    for (0..20) |_| {
        var secret: [lead]u8 = undefined;
        random.bytes(&secret);
        var message: [1024]u8 = undefined;
        random.bytes(&message);
        var stream: [lead + message.len + slack]u8 = undefined;
        stream[0..lead].* = secret;
        var cipher = java.Cipher.init(secret);
        cipher.transform(.encrypt, &message, stream[lead..][0..message.len]);
        random.bytes(stream[lead + message.len ..]);
        const decipher: Decipher = .init(secret);
        for (0..200) |_| {
            const from = random.uintAtMost(usize, message.len);
            const to = from + random.uintAtMost(usize, @min(message.len - from, if (random.boolean()) 20 else message.len));
            var out: [message.len + slack]u8 = undefined;
            decipher.stretch(&stream, lead + from, lead + to, &out);
            try std.testing.expectEqualSlices(u8, message[from..to], out[0 .. to - from]);
        }
    }
}
