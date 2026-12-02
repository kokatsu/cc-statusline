const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
pub const dir_name = "statusline-unlogged";

/// Lamport's bakery order for live reports in one session. A file lock tells
/// waiters when the owner finishes or dies, but does not order those waiters.
pub const Turn = struct {
    dir: Io.Dir,
    name: []const u8,
    ticket: Io.File,

    pub fn enter(io: Io, a: Allocator, state_dir: []const u8, id: []const u8) !Turn {
        Io.Dir.createDirAbsolute(io, state_dir, .default_dir) catch |err| if (err != error.PathAlreadyExists) return err;
        const queue = try Io.Dir.path.join(a, &.{ state_dir, ".queue" });
        Io.Dir.createDirAbsolute(io, queue, .default_dir) catch |err| if (err != error.PathAlreadyExists) return err;
        const dir = try Io.Dir.openDirAbsolute(io, queue, .{ .iterate = true });
        errdefer dir.close(io);
        var nonce: u64 = undefined;
        io.random(std.mem.asBytes(&nonce));
        const prefix = try a.print("{s}.", .{id});
        const tick: u64 = @intCast(Io.Clock.awake.now(io).nanoseconds);
        const name = try a.print("{s}{x:0>16}.{x:0>16}", .{ prefix, tick, nonce });
        // Unpublished files use the ledger's ordinary stale-temp cleanup.
        const tmp = try a.print("{s}/{s}.bin.{x}.tmp", .{ state_dir, id, nonce });
        const ticket = try Io.Dir.createFileAbsolute(io, tmp, .{ .exclusive = true, .lock = .exclusive });
        errdefer ticket.close(io);
        errdefer Io.Dir.deleteFileAbsolute(io, tmp) catch {};
        try Io.Dir.cwd().renamePreserve(tmp, dir, name, io);
        errdefer dir.deleteFile(io, name) catch {};
        var number: u64 = 0;
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file or std.mem.eql(u8, name, entry.name)) continue;
            const file = (try openTicket(dir, io, entry.name)) orelse continue;
            defer file.close(io);
            if (try file.tryLock(io, .shared)) {
                dir.deleteFile(io, entry.name) catch {};
            } else if (std.mem.startsWith(u8, entry.name, prefix)) {
                const earlier = std.mem.lessThan(u8, entry.name, name);
                const n = if (earlier) try chosenNumber(file, io) orelse continue else try readNumber(file, io);
                number = @max(number, n);
            }
        }
        number = try std.math.add(u64, number, 1);
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, number, .little);
        try ticket.writePositionalAll(io, &bytes, 0);
        it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (!std.mem.startsWith(u8, entry.name, prefix) or std.mem.eql(u8, name, entry.name)) continue;
            const file = (try openTicket(dir, io, entry.name)) orelse continue;
            defer file.close(io);
            const other = try chosenNumber(file, io) orelse continue;
            if (other < number or (other == number and std.mem.lessThan(u8, entry.name, name)))
                try file.lock(io, .shared);
        }
        return .{ .dir = dir, .name = name, .ticket = ticket };
    }

    fn openTicket(dir: Io.Dir, io: Io, name: []const u8) !?Io.File {
        return dir.openFile(io, name, .{}) catch |err| switch (err) {
            error.FileNotFound => null,
            else => err,
        };
    }

    fn readNumber(file: Io.File, io: Io) !u64 {
        var bytes: [8]u8 = undefined;
        return if (try file.readPositionalAll(io, &bytes, 0) == bytes.len) std.mem.readInt(u64, &bytes, .little) else 0;
    }

    fn chosenNumber(file: Io.File, io: Io) !?u64 {
        while (true) {
            const n = try readNumber(file, io);
            if (n != 0) return n;
            // An empty ticket is still choosing unless its owner died.
            if (try file.tryLock(io, .shared)) return null;
            try io.sleep(.fromMilliseconds(1), .awake);
        }
    }

    pub fn close(self: Turn, io: Io) void {
        self.dir.deleteFile(io, self.name) catch {};
        self.ticket.close(io);
        self.dir.close(io);
    }
};

/// Scans can run concurrently. A change to the published accounting view
/// invalidates any scan that started against an older revision.
pub const View = struct {
    file: Io.File,
    revision: u64,
    window: Window,
    cache_dirty: bool,

    pub const Window = struct {
        received_ns: i64 = 0,
        end_ms: i64 = 0,

        pub fn select(saved: Window, incoming: Window, now_ms: i64) Window {
            if (incoming.end_ms > now_ms and (incoming.received_ns > saved.received_ns or
                (incoming.received_ns == saved.received_ns and incoming.end_ms > saved.end_ms))) return incoming;
            return saved;
        }
    };

    pub fn open(io: Io, a: Allocator, config_dir: []const u8) !View {
        const dir = try Io.Dir.path.join(a, &.{ config_dir, dir_name });
        Io.Dir.createDirAbsolute(io, dir, .default_dir) catch |err| if (err != error.PathAlreadyExists) return err;
        const path = try Io.Dir.path.join(a, &.{ dir, "view.lock" });
        const file = try Io.Dir.createFileAbsolute(io, path, .{ .read = true, .truncate = false, .lock = .shared });
        errdefer file.close(io);
        const view = try read(io, file);
        file.unlock(io);
        return view;
    }

    fn read(io: Io, file: Io.File) !View {
        var bytes: [25]u8 = @splat(0);
        const size = try file.readPositionalAll(io, &bytes, 0);
        return .{
            .file = file,
            .revision = std.mem.readInt(u64, bytes[0..8], .little),
            .window = if (size >= 24) .{
                .received_ns = std.mem.readInt(i64, bytes[8..16], .little),
                .end_ms = std.mem.readInt(i64, bytes[16..24], .little),
            } else .{},
            .cache_dirty = bytes[24] != 0,
        };
    }

    pub fn lock(self: *View, io: Io) !bool {
        try self.file.lock(io, .exclusive);
        const current = try read(io, self.file);
        const unchanged = self.revision == current.revision;
        self.* = current;
        return unchanged;
    }

    pub fn advance(self: View, io: Io, window: Window, updating_cache: bool) !void {
        var bytes: [25]u8 = undefined;
        std.mem.writeInt(u64, bytes[0..8], self.revision +% 1, .little);
        std.mem.writeInt(i64, bytes[8..16], window.received_ns, .little);
        std.mem.writeInt(i64, bytes[16..24], window.end_ms, .little);
        bytes[24] = @intFromBool(self.cache_dirty or updating_cache);
        try self.file.writePositionalAll(io, &bytes, 0);
    }

    pub fn cachePublished(self: View, io: Io) void {
        // If this write fails, the next reader rebuilds from the transcripts.
        self.file.writePositionalAll(io, &.{0}, 24) catch {};
    }
};

test "window reports follow receipt order even when a newer report shortens the window" {
    const current: View.Window = .{ .received_ns = 2, .end_ms = 400 };
    const shorter: View.Window = .{ .received_ns = 3, .end_ms = 300 };
    try std.testing.expectEqual(shorter, current.select(shorter, 200));
    try std.testing.expectEqual(shorter, shorter.select(current, 200));
    try std.testing.expectEqual(shorter, shorter.select(.{}, 200));
    try std.testing.expectEqual(shorter, shorter.select(.{ .received_ns = 4, .end_ms = 200 }, 200));
}
