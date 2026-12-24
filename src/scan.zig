const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const pricing = @import("pricing.zig");
const time = @import("time.zig");
const types = @import("types.zig");
const TestTree = @import("test_tree.zig").TestTree;
// Module-level io handle: cc-statusline is single-threaded and scanning touches
// dozens of callsites, so threading io through every helper balloons the diff.
var g_io: Io = undefined;

const ScanResult = types.ScanResult;
const BlockInfo = types.BlockInfo;
const ms_per_min = types.ms_per_min;
const TokenUsage = pricing.TokenUsage;

// ============================================================
// Constants
// ============================================================

pub const cache_name = "statusline-cache.bin";
const cache_ttl_s: i64 = 30;
const block_duration_ms: i64 = 5 * 60 * 60 * 1000;
const scan_window_ms: i64 = 25 * 60 * 60 * 1000; // 25h: 24h + 1h margin for timezone offsets

const cache_magic = [4]u8{ 'C', 'C', 'S', 'L' };
// Bump on a rate or prefix-matching change too, not only a layout change: the
// cache holds computed costs, which would otherwise keep the old rates.
const cache_ver: u32 = 17;
const file_list_ttl_s: i64 = 300;
// Larger indexes fall back to caching file summaries.
const cache_max_bytes: usize = 16 * 1024 * 1024;
const cache_file_summary_size = 40 + 24 + 4; // sizes, change time, price, index hash, checkpoint, row count
// Reader buffer for JSONL streaming; must hold one full line.
const jsonl_buf_size: usize = 64 * 1024;
// Cap on the one-shot JSONL read buffer. Beyond this, `jsonlReadBuf` falls
// back to streaming via the caller's stack buffer rather than reserving
// arbitrarily large resident memory (overcommit allocators don't fail on
// alloc, they OOM at first-touch). 16 MiB covers any realistic 25-hour
// activity window of Anthropic transcripts (typical 100 KiB–5 MiB).
const jsonl_max_buf_size: usize = 16 * 1024 * 1024;
// Fast-reject prefilter for lines that lack a usage block. Must stay in sync
// with the JSON key matched at `Parser.parseUsage` — drift only degrades
// throughput (the prefilter becomes useless), it never silently drops entries.
const usage_marker = "\"input_tokens\"";

// ============================================================
// Types
// ============================================================

pub const TranscriptEntry = struct {
    timestamp_ms: i64,
    model: []const u8,
    usage: TokenUsage,
    /// Hash of (message ID, request ID), or 0 when either ID is absent.
    dedup_hash: u64 = 0,
    /// Cost of the `usage.iterations[]` advisor calls attached to this
    /// message, already priced per element at its own model's rates. Kept as
    /// a cost rather than a model+usage pair so a line mixing advisor models
    /// is not collapsed onto a single rate.
    advisor_cost: f64 = 0,
};

const Snapshot = struct {
    hash: u64 = 0,
    timestamp_ms: i64,
    cost: f64,

    /// The last physical copy prices the session even when an older row was replayed.
    last_cost: f64 = 0,

    fn fromEntry(entry: TranscriptEntry) Snapshot {
        const cost = entryCost(entry);
        return .{ .hash = entry.dedup_hash, .timestamp_ms = entry.timestamp_ms, .cost = cost, .last_cost = cost };
    }

    fn newer(a: Snapshot, b: Snapshot) bool {
        return a.timestamp_ms > b.timestamp_ms or (a.timestamp_ms == b.timestamp_ms and a.cost > b.cost);
    }

    fn costSince(self: Snapshot, start_ms: i64) f64 {
        return if (self.timestamp_ms >= start_ms) self.last_cost else 0;
    }
};

pub const CostCheckpoint = struct {
    startTime: i64,
    totalCostUSD: f64,
    totalDuration: i64,

    pub fn parse(allocator: mem.Allocator, line: []const u8, id: []const u8) ?CostCheckpoint {
        if (!containsMarker(line, "\"cost-state\"", '-')) return null;
        const Row = struct { type: []const u8, sessionId: []const u8, startTime: i64, totalCostUSD: f64, totalDuration: i64 };
        const row = std.json.parseFromSlice(Row, allocator, line, .{ .ignore_unknown_fields = true }) catch return null;
        defer row.deinit();
        const c = row.value;
        if (!mem.eql(u8, c.type, "cost-state") or !mem.eql(u8, c.sessionId, id)) return null;
        return .{ .startTime = c.startTime, .totalCostUSD = c.totalCostUSD, .totalDuration = c.totalDuration };
    }
};

pub const CachedFileEntry = struct {
    path: []const u8,
    file_size: i64,
    /// Inode change time at the last complete read; unlike the modification
    /// time, no tool can set it back. Zero makes the next full scan read the
    /// file again: a diff has since read only its tail, or it changed in the
    /// second that scan began, when a later write could leave the same time.
    ctime_ns: i64 = 0,
    /// Cost of every entry in the file, deduplicated within the file only.
    /// A cross-file dedup would make the value depend on which other files
    /// the scan saw first, so a session's transcript cost would move without
    /// any spend.
    lifetime_cost: f64 = 0,
    /// Where the next diff resumes. A partial final record starts before file_size.
    parsed_size: i64,
    /// A null index lets an oversized cache serve totals until the next change.
    snapshots: ?[]const Snapshot = &.{},
    /// Identifies the priced rows even when the on-disk index is omitted.
    index_hash: u64 = 0,
    checkpoint: ?CostCheckpoint = null,

    pub fn costSince(self: CachedFileEntry, start_ms: i64) ?f64 {
        if (start_ms == 0) return self.lifetime_cost;
        return snapshotCostSince(self.snapshots orelse return null, start_ms);
    }
};

pub const CostHistory = struct {
    bytes: []const u8 = &.{},
    keyed: bool = false,
    pub const stride = 16;
    pub const keyed_stride: usize = 24;
    pub const Price = struct { timestamp_ms: i64, amount: f64, id: u64 };

    pub fn writePrice(w: *Io.Writer, row: Price) !void {
        try w.writeInt(i64, row.timestamp_ms, .little);
        try w.writeInt(u64, @bitCast(row.amount), .little);
        try w.writeInt(u64, row.id, .little);
    }

    pub fn next(h: CostHistory, pos: *usize) ?Price {
        if (pos.* == h.bytes.len) return null;
        const row = h.bytes[pos.*..];
        pos.* += if (h.keyed) keyed_stride else stride;
        return .{
            .timestamp_ms = mem.readInt(i64, row[0..8], .little),
            .amount = @bitCast(mem.readInt(u64, row[8..16], .little)),
            .id = if (h.keyed) mem.readInt(u64, row[16..24], .little) else 0,
        };
    }

    pub fn fromRows(allocator: mem.Allocator, rows: []const Snapshot) !CostHistory {
        var out: Io.Writer.Allocating = .init(allocator);
        var anonymous_at: ?i64 = null;
        for (rows) |row| {
            if (row.hash == 0 and row.last_cost <= 0) continue;
            if (row.hash == 0 and anonymous_at == row.timestamp_ms) {
                const prev = out.written()[out.written().len - 16 ..][0..8];
                const amount: f64 = @bitCast(mem.readInt(u64, prev, .little));
                mem.writeInt(u64, prev, @bitCast(amount + row.last_cost), .little);
                continue;
            }
            try writePrice(&out.writer, .{ .timestamp_ms = row.timestamp_ms, .amount = row.last_cost, .id = row.hash });
            anonymous_at = if (row.hash == 0) row.timestamp_ms else null;
        }
        return .{ .bytes = out.written(), .keyed = out.written().len != 0 };
    }

    pub fn since(self: CostHistory, start_ms: i64) ?f64 {
        if (self.bytes.len == 0) return null;
        var total: f64 = 0;
        var pos: usize = 0;
        while (self.next(&pos)) |row| if (row.timestamp_ms >= start_ms) {
            total += row.amount;
        };
        return total;
    }
};

fn snapshotCostSince(rows: []const Snapshot, start_ms: i64) f64 {
    var cost: f64 = 0;
    for (rows) |row| cost += row.costSince(start_ms);
    return cost;
}

pub const ScanOutput = struct {
    scan: ScanResult,
    window_end_ms: ?i64 = null,
    complete: bool = true,
    /// Every transcript the scan tracks, for per-file lookups such as a
    /// session's lifetime cost.
    files: []const CachedFileEntry,
};

const CacheResult = struct {
    scan: ScanResult,
    files: []const CachedFileEntry,
    write_time_s: i64,
    last_full_scan_s: i64,
    day_start_ms: i64,
    /// The 5-hour reset this cache's block was computed from, null when it
    /// came from the gap heuristic instead. Kept apart from `scan.block`
    /// because a window nothing has been spent in yields a null block, and
    /// "no entries yet" must not read as "window unknown".
    window_end_ms: ?i64 = null,

    fn scanAt(cached: CacheResult, now_ms: i64) ScanResult {
        var result = cached.scan;
        if (result.block) |block| {
            if (now_ms >= block.end_ms) result.block = null;
        }
        return result;
    }
};

pub const CacheUpdate = struct {
    path: []const u8,
    value: CacheResult,

    pub fn publish(self: CacheUpdate) bool {
        const v = self.value;
        return writeCache(v.scan, v.files, v.write_time_s, v.last_full_scan_s, v.day_start_ms, v.window_end_ms, self.path);
    }
};

const CacheTarget = struct {
    path: []const u8,
    pending: ?*?CacheUpdate = null,

    fn store(self: CacheTarget, value: CacheResult) void {
        const update: CacheUpdate = .{ .path = self.path, .value = value };
        if (self.pending) |out| out.* = update else _ = update.publish();
    }
};

// ============================================================
// Transcript Scanning
// ============================================================

fn resolveConfigDir(allocator: std.mem.Allocator, claude_config_dir: ?[]const u8, home: ?[]const u8) ![]const u8 {
    // A relative dir would feed the *Absolute file APIs downstream: assert
    // failure in Debug, cwd-relative I/O in ReleaseFast. Reject it here so the
    // statusline degrades to "no scan data" instead.
    if (claude_config_dir) |dir| {
        if (!Io.Dir.path.isAbsolute(dir)) return error.RelativeConfigDir;
        return try allocator.dupe(u8, dir);
    }
    const h = home orelse return error.NoHome;
    if (!Io.Dir.path.isAbsolute(h)) return error.RelativeConfigDir;
    return try allocator.print("{s}/.claude", .{h});
}

pub fn getConfigDir(allocator: std.mem.Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    return resolveConfigDir(allocator, env.get("CLAUDE_CONFIG_DIR"), env.get("HOME"));
}

pub const FileInfo = struct {
    path: []const u8,
    size: i64,
    ctime_ns: i64 = 0,
};

fn logOpendirError(path: []const u8, err: anyerror) void {
    // FileNotFound is expected on fresh installs or removed subdirs — stay silent.
    // Permission / I/O errors are not, so surface them for debugging.
    if (err == error.FileNotFound) return;
    var buf: [512]u8 = undefined;
    if (mem.print(&buf, "cc-statusline: opendir {s} failed: {s}\n", .{ path, @errorName(err) })) |msg| {
        Io.File.stderr().writeStreamingAll(g_io, msg) catch {};
    } else |_| {}
}

fn collectTranscriptFiles(allocator: std.mem.Allocator, projects_path: []const u8, now_ms: i64, complete: *bool) ![]FileInfo {
    var files: std.ArrayList(FileInfo) = .empty;
    const cutoff_ms = now_ms - scan_window_ms;

    var projects_dir = Io.Dir.openDirAbsolute(g_io, projects_path, .{ .iterate = true }) catch |err| {
        logOpendirError(projects_path, err);
        if (err != error.FileNotFound) return err;
        return files.toOwnedSlice(allocator);
    };
    defer projects_dir.close(g_io);

    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var proj_it = projects_dir.iterate();
    while (proj_it.next(g_io) catch blk: {
        complete.* = false;
        break :blk null;
    }) |proj_entry| {
        if (proj_entry.kind != .directory) continue;
        const proj_path = mem.print(&path_buf, "{s}/{s}", .{ projects_path, proj_entry.name }) catch continue;
        try scanDirRecursive(allocator, proj_path, &files, cutoff_ms, complete);
    }

    return files.toOwnedSlice(allocator);
}

fn scanDirRecursive(allocator: std.mem.Allocator, dir_path: []const u8, files: *std.ArrayList(FileInfo), cutoff_ms: i64, complete: *bool) error{OutOfMemory}!void {
    var dir = Io.Dir.openDirAbsolute(g_io, dir_path, .{ .iterate = true }) catch |err| {
        logOpendirError(dir_path, err);
        if (err != error.FileNotFound) complete.* = false;
        return;
    };
    defer dir.close(g_io);

    // Reused for child paths each iteration. Safe across the recursive call
    // because the callee finishes before we touch the buffer again.
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var it = dir.iterate();
    while (it.next(g_io) catch {
        complete.* = false;
        return;
    }) |entry| {
        if (entry.kind == .directory) {
            const sub_path = mem.print(&path_buf, "{s}/{s}", .{ dir_path, entry.name }) catch continue;
            try scanDirRecursive(allocator, sub_path, files, cutoff_ms, complete);
        } else if (entry.kind == .file and mem.endsWith(u8, entry.name, ".jsonl")) {
            const stat = dir.statFile(g_io, entry.name, .{}) catch |err| {
                if (err != error.FileNotFound) complete.* = false;
                continue;
            };

            if (!isRecentLog(stat, cutoff_ms)) continue;

            const abs_path = try allocator.print("{s}/{s}", .{ dir_path, entry.name });
            try files.append(allocator, .{ .path = abs_path, .size = @intCast(stat.size), .ctime_ns = @intCast(stat.ctime.nanoseconds) });
        }
    }
}

fn isRecentLog(stat: Io.File.Stat, cutoff_ms: i64) bool {
    return stat.kind == .file and stat.mtime.nanoseconds >= @as(i96, cutoff_ms) * std.time.ns_per_ms;
}

/// Reader buffer sized so a typical transcript reads in a single syscall:
/// `fi.size` (stat-time lower bound) plus a 64 KiB slack to absorb appends
/// from an active session writing concurrently. Falls back to `stack_buf` (a
/// 64 KiB streaming buffer) when the requested size exceeds `jsonl_max_buf_size`
/// or arena alloc fails up front — the cap is what defends against pathological
/// files since overcommit allocators don't fail on alloc, they OOM at first
/// touch. Arena memory under `retain_capacity` reset can hold ~1.5× the largest
/// allocated buffer across the scan, so the cap also bounds steady-state RSS.
fn jsonlReadBuf(tmp: std.mem.Allocator, fi_size: i64, stack_buf: []u8) []u8 {
    const buf_size = @as(usize, @intCast(fi_size)) + jsonl_buf_size;
    if (buf_size > jsonl_max_buf_size) return stack_buf;
    return tmp.alloc(u8, buf_size) catch stack_buf;
}

pub fn parseJsonlContent(allocator: mem.Allocator, content: []const u8, entries: anytype) !void {
    var reader = Io.Reader.fixed(content);
    _ = try parseJsonlReader(allocator, &reader, entries);
}

/// Returns the number of bytes through the last complete record in this read.
fn parseJsonlReader(allocator: mem.Allocator, reader: *Io.Reader, entries: anytype) !i64 {
    var parsed: i64 = 0;
    var spill: Io.Writer.Allocating = .init(allocator);
    defer spill.deinit();
    while (true) {
        const line = reader.takeDelimiterExclusive('\n') catch |err| switch (err) {
            error.EndOfStream => return parsed,
            error.ReadFailed => return error.ReadFailed,
            error.StreamTooLong => blk: {
                spill.clearRetainingCapacity();
                _ = try reader.streamDelimiterEnding(&spill.writer, '\n');
                break :blk spill.written();
            },
        };
        // Both reader paths leave the newline buffered, or an empty buffer at EOF.
        const has_newline = reader.bufferedLen() != 0;
        if (!has_newline and !(try std.json.validate(allocator, line))) return parsed;
        if (@TypeOf(entries) == *FileIndex) {
            if (entries.session_id) |id| {
                if (CostCheckpoint.parse(allocator, line, id)) |c| entries.checkpoint = c;
            }
        }
        if (@TypeOf(entries) == *CheckpointStarts) {
            if (CostCheckpoint.parse(allocator, line, entries.id)) |c| {
                if (c.startTime > 0 and c.totalDuration >= 0 and c.totalCostUSD >= 0) try entries.starts.put(allocator, c.startTime, {});
            }
        } else if (containsMarker(line, usage_marker, '_')) {
            if (parseJsonlLine(line) catch null) |entry| try entries.append(allocator, entry);
        }
        parsed += @intCast(line.len);
        if (has_newline) {
            reader.toss(1);
            parsed += 1;
        }
        if (@TypeOf(entries) == *OpeningSearch) entries.checkV2Boundary(parsed);
        if (!has_newline) return parsed;
    }
}

/// `mem.find` compares a long line one byte at a time, whereas a single-byte
/// search is vectorized, so this checks only where `rare` occurs.
fn containsMarker(line: []const u8, comptime marker: []const u8, comptime rare: u8) bool {
    const lead = comptime mem.findScalar(u8, marker, rare).?;
    var pos: usize = lead;
    while (mem.findScalarPos(u8, line, pos, rare)) |at| : (pos = at + 1) {
        if (mem.startsWith(u8, line[at - lead ..], marker)) return true;
    }
    return false;
}

/// Hand-rolled SAX-style scanner for Claude transcript JSONL. Replaces
/// `std.json.Scanner` to bypass DFA tokenization, allocator plumbing, and
/// escape decoding; we only need fixed ASCII keys and raw byte values.
///
/// Schema assumptions, checked against real Claude Code transcripts:
/// - Object keys are ASCII without escapes, so a key boundary is the next `"`.
/// - String values are returned as raw byte slices; escape sequences are not
///   decoded. Boundary detection treats `\<any>` as a 2-byte advance, which
///   is sufficient for `\"` and `\\` — Anthropic transcripts do not use
///   `\uXXXX` for byte 0x22.
const SaxScanner = struct {
    input: []const u8,
    cursor: usize,

    fn init(input: []const u8) SaxScanner {
        return .{ .input = input, .cursor = 0 };
    }

    inline fn skipWs(self: *SaxScanner) void {
        while (self.cursor < self.input.len) : (self.cursor += 1) {
            const c = self.input[self.cursor];
            if (c != ' ' and c != '\t' and c != '\r' and c != '\n') return;
        }
    }

    /// Consumes `{` if next, else skips the entire value. Returns true when
    /// the caller should proceed to read keys.
    fn enterObject(self: *SaxScanner) !bool {
        self.skipWs();
        if (self.cursor >= self.input.len) return error.UnexpectedEndOfInput;
        if (self.input[self.cursor] != '{') {
            try self.skipValue();
            return false;
        }
        self.cursor += 1;
        return true;
    }

    /// Consumes `[` if next, else skips the entire value (covers `null` and
    /// any non-array). Returns true when the caller should walk elements.
    fn enterArray(self: *SaxScanner) !bool {
        self.skipWs();
        if (self.cursor >= self.input.len) return error.UnexpectedEndOfInput;
        if (self.input[self.cursor] != '[') {
            try self.skipValue();
            return false;
        }
        self.cursor += 1;
        return true;
    }

    /// Advances to the next array element, consuming any separating `,`.
    /// Returns false at `]` (consuming it), which also covers `[]`.
    fn nextElement(self: *SaxScanner) !bool {
        self.skipWs();
        if (self.cursor >= self.input.len) return error.UnexpectedEndOfInput;
        if (self.input[self.cursor] == ']') {
            self.cursor += 1;
            return false;
        }
        if (self.input[self.cursor] == ',') {
            self.cursor += 1;
            self.skipWs();
            if (self.cursor >= self.input.len) return error.UnexpectedEndOfInput;
            if (self.input[self.cursor] == ']') {
                self.cursor += 1;
                return false;
            }
        }
        return true;
    }

    /// Returns the next object key as an inner slice (no quotes), or null at
    /// `}`. Consumes the trailing `:`. Keys are ASCII-only by schema, so we
    /// scan for the closing `"` directly without escape tracking.
    fn nextKey(self: *SaxScanner) !?[]const u8 {
        self.skipWs();
        if (self.cursor >= self.input.len) return error.UnexpectedEndOfInput;
        const c = self.input[self.cursor];
        if (c == '}') {
            self.cursor += 1;
            return null;
        }
        if (c == ',') {
            self.cursor += 1;
            self.skipWs();
        }
        if (self.cursor >= self.input.len or self.input[self.cursor] != '"')
            return error.UnexpectedToken;
        self.cursor += 1;
        const end = mem.findScalarPos(u8, self.input, self.cursor, '"') orelse
            return error.UnexpectedEndOfInput;
        const key = self.input[self.cursor..end];
        self.cursor = end + 1;
        self.skipWs();
        if (self.cursor >= self.input.len or self.input[self.cursor] != ':')
            return error.UnexpectedToken;
        self.cursor += 1;
        return key;
    }

    /// Reads the next value as a raw byte slice (no unescaping). Skips and
    /// returns null for non-strings, matching the previous parser's contract.
    fn readString(self: *SaxScanner) !?[]const u8 {
        self.skipWs();
        if (self.cursor >= self.input.len) return error.UnexpectedEndOfInput;
        if (self.input[self.cursor] != '"') {
            try self.skipValue();
            return null;
        }
        self.cursor += 1;
        const start = self.cursor;
        const end = try self.scanStringEnd();
        return self.input[start..end];
    }

    /// Scans from the current cursor (positioned just after the opening `"`)
    /// to the closing `"`, treating `\<any>` as a 2-byte escape. Returns the
    /// index of the closing quote (exclusive of), and advances cursor one
    /// past it. Centralizes escape handling so `readString` and `skipValue`
    /// can share a single source of truth.
    inline fn scanStringEnd(self: *SaxScanner) !usize {
        while (self.cursor < self.input.len) {
            const c = self.input[self.cursor];
            if (c == '\\') {
                self.cursor += 2;
                continue;
            }
            if (c == '"') {
                const end = self.cursor;
                self.cursor += 1;
                return end;
            }
            self.cursor += 1;
        }
        return error.UnexpectedEndOfInput;
    }

    /// Reads the next value as an i64. Skips and returns 0 for non-numbers.
    /// Hot path: 1–18 digit unsigned integer parsed inline (token counts
    /// fit comfortably). Anything wider, signed, or with `.eE` falls through
    /// to `readI64Slow` which preserves the previous parseInt+parseFloat
    /// behavior.
    fn readI64(self: *SaxScanner) !i64 {
        self.skipWs();
        if (self.cursor >= self.input.len) return error.UnexpectedEndOfInput;
        const c = self.input[self.cursor];
        if (c < '0' or c > '9') {
            if (c != '-') {
                try self.skipValue();
                return 0;
            }
            return self.readI64Slow();
        }

        const start = self.cursor;
        var v: i64 = 0;
        // Cap at 18 digits so the running `v * 10 + d` cannot overflow i64
        // (max is 10^19 - 1 ≈ 9.22 × 10^18). 19+ digit numbers fall through
        // to the slow path for exact handling.
        while (self.cursor < self.input.len and self.cursor - start < 18) {
            const d = self.input[self.cursor];
            if (d < '0' or d > '9') break;
            v = v * 10 + @as(i64, d - '0');
            self.cursor += 1;
        }
        if (self.cursor < self.input.len) {
            const next = self.input[self.cursor];
            // 19th digit or float syntax — defer to slow path for full accuracy.
            if ((next >= '0' and next <= '9') or next == '.' or next == 'e' or next == 'E') {
                self.cursor = start;
                return self.readI64Slow();
            }
        }
        return v;
    }

    /// Slow path for negatives, floats, and 19+ digit numbers. Returns 0 on
    /// any parse failure rather than propagating an error: a wrong token
    /// count is preferable to silently dropping the entire transcript entry,
    /// and Anthropic transcripts never produce malformed numerics in practice.
    /// `inline` is load-bearing, not cosmetic. The range check below pushed
    /// this body over LLVM's inline threshold, so it was outlined and the
    /// executing fast loop in `readI64` was re-optimized into materially worse
    /// code (720 -> 392 bytes, different register allocation and branch
    /// structure), costing ~6-10% on `read+parse` even though nothing here runs
    /// for well-formed transcripts. Forcing the pre-existing inline decision
    /// keeps the hot loop's codegen.
    inline fn readI64Slow(self: *SaxScanner) i64 {
        const start = self.cursor;
        if (self.cursor < self.input.len and self.input[self.cursor] == '-')
            self.cursor += 1;
        while (self.cursor < self.input.len) : (self.cursor += 1) {
            const d = self.input[self.cursor];
            const is_digit = d >= '0' and d <= '9';
            if (!is_digit and d != '.' and d != 'e' and d != 'E' and d != '+' and d != '-') break;
        }
        const slice = self.input[start..self.cursor];
        if (std.fmt.parseInt(i64, slice, 10)) |v| return v else |_| {}
        if (std.fmt.parseFloat(f64, slice)) |f| {
            // parseInt already rejected anything that fits i64, and "1e400"
            // parses to inf here, so an unrepresentable value joins the 0
            // default below like any other number we cannot use.
            if (types.i64FromFloat(f)) |v| return v;
        } else |_| {}
        return 0;
    }

    /// Skips any JSON value (string, number, object, array, literal).
    /// Object/array depth is tracked with a brace counter that respects
    /// quoted strings; `\<any>` is a 2-byte advance, sufficient for `\"`.
    fn skipValue(self: *SaxScanner) !void {
        self.skipWs();
        if (self.cursor >= self.input.len) return error.UnexpectedEndOfInput;
        switch (self.input[self.cursor]) {
            '{', '[' => {
                // The first iteration matches `{`/`[` (per outer switch) and
                // raises depth to 1. The matching close drops depth back to 0
                // and returns immediately, so depth never underflows here.
                var depth: u32 = 0;
                var in_string = false;
                while (self.cursor < self.input.len) : (self.cursor += 1) {
                    const c = self.input[self.cursor];
                    if (in_string) {
                        if (c == '\\') {
                            self.cursor += 1;
                            continue;
                        }
                        if (c == '"') in_string = false;
                    } else switch (c) {
                        '"' => in_string = true,
                        '{', '[' => depth += 1,
                        '}', ']' => {
                            depth -= 1;
                            if (depth == 0) {
                                self.cursor += 1;
                                return;
                            }
                        },
                        else => {},
                    }
                }
                return error.UnexpectedEndOfInput;
            },
            '"' => {
                self.cursor += 1;
                _ = try self.scanStringEnd();
            },
            else => {
                // number, true, false, null — scan to delimiter.
                while (self.cursor < self.input.len) : (self.cursor += 1) {
                    const c = self.input[self.cursor];
                    if (c == ',' or c == '}' or c == ']' or
                        c == ' ' or c == '\t' or c == '\r' or c == '\n') return;
                }
            },
        }
    }
};

const Parser = struct {
    scanner: SaxScanner,
    timestamp_str: ?[]const u8 = null,
    msg_id: ?[]const u8 = null,
    req_id: ?[]const u8 = null,
    model: []const u8 = "unknown",
    have_usage: bool = false,
    input_tokens: i64 = 0,
    output_tokens: i64 = 0,
    cache_read: i64 = 0,
    cc_5m: i64 = 0,
    cc_1h: i64 = 0,
    /// True once a nested `cache_creation` object is entered. Nested values
    /// are authoritative, so the aggregate `cache_creation_input_tokens`
    /// fallback is ignored once this is set, regardless of key order.
    have_nested_cc: bool = false,
    is_fast: bool = false,
    /// Raw `cache_creation_input_tokens` as seen on the usage object, kept
    /// separate from `cc_5m` so the iterations reconciliation can compare
    /// against it regardless of key order.
    cc_outer_agg: ?i64 = null,
    /// Sum of `usage.iterations[]` entries tagged `advisor_message`, each
    /// priced at its own model's rates. Added to the main-model cost in
    /// `entryCost`.
    advisor_cost: f64 = 0,

    fn init(line: []const u8) Parser {
        return .{ .scanner = SaxScanner.init(line) };
    }

    fn parseTopLevel(self: *Parser) !void {
        while (try self.scanner.nextKey()) |key| {
            if (mem.eql(u8, key, "timestamp")) {
                self.timestamp_str = try self.scanner.readString();
            } else if (mem.eql(u8, key, "requestId")) {
                self.req_id = try self.scanner.readString();
            } else if (mem.eql(u8, key, "message")) {
                try self.parseMessage();
            } else {
                try self.scanner.skipValue();
            }
        }
    }

    fn parseMessage(self: *Parser) !void {
        if (!try self.scanner.enterObject()) return;
        while (try self.scanner.nextKey()) |key| {
            if (mem.eql(u8, key, "id")) {
                self.msg_id = try self.scanner.readString();
            } else if (mem.eql(u8, key, "model")) {
                if (try self.scanner.readString()) |m| self.model = m;
            } else if (mem.eql(u8, key, "usage")) {
                try self.parseUsage();
            } else {
                try self.scanner.skipValue();
            }
        }
    }

    fn parseUsage(self: *Parser) !void {
        if (!try self.scanner.enterObject()) return;
        self.have_usage = true;
        var iters: Iterations = .{};
        while (try self.scanner.nextKey()) |key| {
            if (mem.eql(u8, key, "input_tokens")) {
                self.input_tokens = try self.scanner.readI64();
            } else if (mem.eql(u8, key, "output_tokens")) {
                self.output_tokens = try self.scanner.readI64();
            } else if (mem.eql(u8, key, "cache_read_input_tokens")) {
                self.cache_read = try self.scanner.readI64();
            } else if (mem.eql(u8, key, "cache_creation_input_tokens")) {
                const v = try self.scanner.readI64();
                self.cc_outer_agg = v;
                if (!self.have_nested_cc) self.cc_5m = v;
            } else if (mem.eql(u8, key, "speed")) {
                const s = try self.scanner.readString();
                self.is_fast = if (s) |v| mem.eql(u8, v, "fast") else false;
            } else if (mem.eql(u8, key, "cache_creation")) {
                try self.parseCacheCreation();
            } else if (mem.eql(u8, key, "iterations")) {
                iters = try self.parseIterations();
            } else {
                try self.scanner.skipValue();
            }
        }

        // Applied after the loop: key order between `cache_creation`,
        // `cache_creation_input_tokens` and `iterations` is not guaranteed.
        //
        // With multiple iterations the outer `cache_creation` object holds
        // only the first iteration's 5m/1h breakdown while the aggregate
        // holds the true total. The per-iteration sum is the only source for
        // the full split, so adopt it — but only when it reconciles with the
        // aggregate and every element carried a recognised `type`, since an
        // unknown element could contribute tokens the outer usage never
        // counted while the arithmetic still balances.
        if (iters.msg_count > 0 and !iters.unknown_type) {
            if (self.cc_outer_agg) |agg| {
                if (iters.msg_cc_5m + iters.msg_cc_1h == agg) {
                    self.cc_5m = iters.msg_cc_5m;
                    self.cc_1h = iters.msg_cc_1h;
                }
            }
        }
    }

    /// Aggregate of one `usage.iterations` array.
    const Iterations = struct {
        /// Number of well-formed `type: "message"` elements.
        msg_count: u32 = 0,
        msg_cc_5m: i64 = 0,
        msg_cc_1h: i64 = 0,
        /// True once an element carried a `type` we do not recognise (or no
        /// `type` at all, or was not an object). Disables the iteration-derived
        /// cache_creation split.
        unknown_type: bool = false,
    };

    /// Walks `usage.iterations`, costing every `advisor_message` element into
    /// `advisor_cost` and summing the `message` elements' cache_creation split.
    ///
    /// `type` and `model` follow the token fields in the real schema, so each
    /// element's values are buffered and committed once the element closes.
    fn parseIterations(self: *Parser) !Iterations {
        var agg: Iterations = .{};
        if (!try self.scanner.enterArray()) return agg;
        while (try self.scanner.nextElement()) {
            // A stray delimiter (`[}`) leaves both `nextElement` and the
            // `skipValue` inside `enterObject` at a standstill, so bail out
            // instead of spinning: the cursor is corrupted either way and
            // `parseJsonlLine` drops the line like any other malformed one.
            const before = self.scanner.cursor;
            if (!try self.scanner.enterObject()) {
                agg.unknown_type = true;
                if (self.scanner.cursor == before) return error.UnexpectedToken;
                continue;
            }
            var kind: ?[]const u8 = null;
            var model: []const u8 = "unknown";
            var input_tokens: i64 = 0;
            var output_tokens: i64 = 0;
            var cache_read: i64 = 0;
            var cc_agg: i64 = 0;
            var cc_5m: i64 = 0;
            var cc_1h: i64 = 0;
            var nested_cc = false;
            while (try self.scanner.nextKey()) |key| {
                if (mem.eql(u8, key, "input_tokens")) {
                    input_tokens = try self.scanner.readI64();
                } else if (mem.eql(u8, key, "output_tokens")) {
                    output_tokens = try self.scanner.readI64();
                } else if (mem.eql(u8, key, "cache_read_input_tokens")) {
                    cache_read = try self.scanner.readI64();
                } else if (mem.eql(u8, key, "cache_creation_input_tokens")) {
                    cc_agg = try self.scanner.readI64();
                } else if (mem.eql(u8, key, "cache_creation")) {
                    // Authoritative only once the object is actually entered:
                    // a `null` (or any non-object) value must leave the
                    // aggregate fallback below in force, as the outer
                    // `parseCacheCreation` already does.
                    if (try self.scanner.enterObject()) {
                        nested_cc = true;
                        cc_5m = 0;
                        cc_1h = 0;
                        while (try self.scanner.nextKey()) |ck| {
                            if (mem.eql(u8, ck, "ephemeral_5m_input_tokens")) {
                                cc_5m = try self.scanner.readI64();
                            } else if (mem.eql(u8, ck, "ephemeral_1h_input_tokens")) {
                                cc_1h = try self.scanner.readI64();
                            } else {
                                try self.scanner.skipValue();
                            }
                        }
                    }
                } else if (mem.eql(u8, key, "type")) {
                    kind = try self.scanner.readString();
                } else if (mem.eql(u8, key, "model")) {
                    if (try self.scanner.readString()) |m| model = m;
                } else {
                    try self.scanner.skipValue();
                }
            }
            if (!nested_cc) cc_5m = cc_agg;

            const k = kind orelse {
                agg.unknown_type = true;
                continue;
            };
            if (mem.eql(u8, k, "message")) {
                agg.msg_count += 1;
                agg.msg_cc_5m += cc_5m;
                agg.msg_cc_1h += cc_1h;
            } else if (mem.eql(u8, k, "advisor_message")) {
                // Advisor entries carry no `speed`, so they never inherit the
                // outer usage's fast flag.
                if (pricing.findPricing(model)) |pr| {
                    self.advisor_cost += pricing.calculateEntryCost(pr, .{
                        .input_tokens = input_tokens,
                        .output_tokens = output_tokens,
                        .cache_creation_5m_input_tokens = cc_5m,
                        .cache_creation_1h_input_tokens = cc_1h,
                        .cache_read_input_tokens = cache_read,
                    });
                }
            } else {
                agg.unknown_type = true;
            }
        }
        return agg;
    }

    fn parseCacheCreation(self: *Parser) !void {
        if (!try self.scanner.enterObject()) return;
        self.have_nested_cc = true;
        // Nested values authoritatively replace any aggregate fallback already
        // captured in this usage object (key order between aggregate and nested
        // is not guaranteed by the schema).
        self.cc_5m = 0;
        self.cc_1h = 0;
        while (try self.scanner.nextKey()) |key| {
            if (mem.eql(u8, key, "ephemeral_5m_input_tokens")) {
                self.cc_5m = try self.scanner.readI64();
            } else if (mem.eql(u8, key, "ephemeral_1h_input_tokens")) {
                self.cc_1h = try self.scanner.readI64();
            } else {
                try self.scanner.skipValue();
            }
        }
    }
};

fn parseJsonlLine(line: []const u8) !?TranscriptEntry {
    var p = Parser.init(line);
    if (!try p.scanner.enterObject()) return null;
    try p.parseTopLevel();

    var dedup_hash: u64 = 0;
    if (p.msg_id) |mid| if (p.req_id) |rid| {
        var hasher = std.hash.Wyhash.init(mid.len);
        hasher.update(mid);
        hasher.update(rid);
        dedup_hash = @max(1, hasher.final());
    };

    if (!p.have_usage) return null;
    const ts_str = p.timestamp_str orelse return null;
    const timestamp_ms = time.parseIso8601ToMs(ts_str) orelse return null;
    return .{
        .timestamp_ms = timestamp_ms,
        .model = pricing.staticPrefixOf(p.model),
        .usage = .{
            .input_tokens = p.input_tokens,
            .output_tokens = p.output_tokens,
            .cache_creation_5m_input_tokens = p.cc_5m,
            .cache_creation_1h_input_tokens = p.cc_1h,
            .cache_read_input_tokens = p.cache_read,
            .is_fast = p.is_fast,
        },
        .dedup_hash = dedup_hash,
        .advisor_cost = p.advisor_cost,
    };
}

// ============================================================
// Block Detection & Cost Calculation
// ============================================================

fn entryCost(entry: TranscriptEntry) f64 {
    // An unpriced main model must not discard a known advisor cost, so the
    // main-model miss contributes 0 instead of returning early.
    const main_cost = if (pricing.findPricing(entry.model)) |p|
        pricing.calculateEntryCost(p, entry.usage)
    else
        0;
    return main_cost + entry.advisor_cost;
}

pub fn computeBurnRate(cost: f64, start_ms: i64, now_ms: i64) f64 {
    const elapsed_ms: i64 = @max(now_ms - start_ms, ms_per_min);
    const duration_min: f64 = @as(f64, @floatFromInt(elapsed_ms)) / @as(f64, @floatFromInt(ms_per_min));
    return cost / duration_min * 60.0;
}

fn identifyActiveBlock(entries: []Snapshot, now_ms: i64) ?BlockInfo {
    if (entries.len == 0) return null;

    // Sort entries in-place by timestamp (mutates the input slice)
    mem.sort(Snapshot, entries, {}, struct {
        fn f(_: void, a: Snapshot, b: Snapshot) bool {
            return a.timestamp_ms < b.timestamp_ms;
        }
    }.f);

    var block_start_ms = time.floorToHourMs(entries[0].timestamp_ms);
    var block_entry_start: usize = 0;

    for (entries, 0..) |entry, i| {
        if (i == 0) continue;
        const time_since_start = entry.timestamp_ms - block_start_ms;
        const time_since_prev = entry.timestamp_ms - entries[i - 1].timestamp_ms;
        if (time_since_start > block_duration_ms or time_since_prev > block_duration_ms) {
            block_start_ms = time.floorToHourMs(entry.timestamp_ms);
            block_entry_start = i;
        }
    }

    const block_end_ms = block_start_ms + block_duration_ms;
    if (now_ms >= block_end_ms) return null;

    var block_cost: f64 = 0;
    for (entries[block_entry_start..]) |entry| {
        block_cost += entry.cost;
    }

    return .{
        .start_ms = block_start_ms,
        .end_ms = block_end_ms,
        .cost = block_cost,
        .burn_rate_per_hr = computeBurnRate(block_cost, block_start_ms, now_ms),
    };
}

fn computeBlockFromWindow(entries: []const Snapshot, window_start_ms: i64, window_end_ms: i64, now_ms: i64) ?BlockInfo {
    var block_cost: f64 = 0;
    var count: usize = 0;
    for (entries) |entry| {
        if (entry.timestamp_ms >= window_start_ms and entry.timestamp_ms <= window_end_ms) {
            block_cost += entry.cost;
            count += 1;
        }
    }
    if (count == 0) return null;

    return .{
        .start_ms = window_start_ms,
        .end_ms = window_end_ms,
        .cost = block_cost,
        .burn_rate_per_hr = computeBurnRate(block_cost, window_start_ms, now_ms),
    };
}

fn computeBlock(entries: []Snapshot, now_ms: i64, resets_at_ms: ?i64) ?BlockInfo {
    return if (resets_at_ms) |reset_ms| computeBlockFromWindow(
        entries,
        reset_ms - block_duration_ms,
        reset_ms,
        now_ms,
    ) else identifyActiveBlock(entries, now_ms);
}

// ============================================================
// Cache
// ============================================================

const cache_header_size: usize =
    4 + // magic
    @sizeOf(u32) + // version
    @sizeOf(i64) + // write_time_s
    @sizeOf(i64) + // last_full_scan_s
    @sizeOf(f64) + // today_cost
    1 + // has_block
    @sizeOf(i64) + // block_start_ms
    @sizeOf(i64) + // block_end_ms
    @sizeOf(f64) + // block_cost
    @sizeOf(f64) + // block_burn_rate
    @sizeOf(i64) + // day_start_ms
    1 + // has_window
    @sizeOf(i64) + // window_end_ms
    @sizeOf(u32); // file_count

fn readVal(comptime T: type, data: []const u8, pos: *usize) T {
    const Int = @Int(.unsigned, @bitSizeOf(T));
    const result: T = @bitCast(mem.readInt(Int, data[pos.*..][0..@sizeOf(T)], .little));
    pos.* += @sizeOf(T);
    return result;
}

/// Parse on-disk cache bytes into a `CacheResult`. The returned
/// `files[i].path` slices borrow from `content`; callers must keep
/// `content` alive for as long as the result is used, and must not free
/// `entry.path`.
fn parseCacheBytes(allocator: std.mem.Allocator, content: []const u8) ?CacheResult {
    if (content.len < cache_header_size) return null;

    if (!mem.eql(u8, content[0..4], &cache_magic)) return null;
    var pos: usize = 4;
    if (readVal(u32, content, &pos) != cache_ver) return null;

    const write_time_s = readVal(i64, content, &pos);
    const last_full_scan_s = readVal(i64, content, &pos);
    const today_cost = readVal(f64, content, &pos);
    const has_block = content[pos];
    pos += 1;
    const block_start_ms = readVal(i64, content, &pos);
    const block_end_ms = readVal(i64, content, &pos);
    const block_cost = readVal(f64, content, &pos);
    const block_burn_rate = readVal(f64, content, &pos);
    const hdr_day_start_ms = readVal(i64, content, &pos);
    const has_window = content[pos];
    pos += 1;
    const window_end_ms = readVal(i64, content, &pos);
    const file_count = readVal(u32, content, &pos);

    var scan = ScanResult{
        .today_cost = today_cost,
        .block = null,
    };
    if (has_block != 0) {
        scan.block = .{
            .start_ms = block_start_ms,
            .end_ms = block_end_ms,
            .cost = block_cost,
            .burn_rate_per_hr = block_burn_rate,
        };
    }

    const min_file_size = 2 + cache_file_summary_size;
    if (file_count > (content.len - pos) / min_file_size) return null;
    const files = allocator.alloc(CachedFileEntry, file_count) catch return null;
    var parsed: usize = 0;
    var complete = false;
    defer if (!complete) {
        for (files[0..parsed]) |file| if (file.snapshots) |rows| allocator.free(rows);
        allocator.free(files);
    };
    for (files) |*file| {
        if (pos + 2 > content.len) return null;
        const path_len = readVal(u16, content, &pos);
        if (pos + path_len > content.len) return null;
        const path = content[pos..][0..path_len];
        pos += path_len;
        if (pos + cache_file_summary_size > content.len) return null;
        const file_size = readVal(i64, content, &pos);
        const ctime_ns = readVal(i64, content, &pos);
        const lifetime_cost = readVal(f64, content, &pos);
        const parsed_size = readVal(i64, content, &pos);
        const index_hash = readVal(u64, content, &pos);
        const checkpoint = CostCheckpoint{
            .startTime = readVal(i64, content, &pos),
            .totalCostUSD = readVal(f64, content, &pos),
            .totalDuration = readVal(i64, content, &pos),
        };
        const count = readVal(u32, content, &pos);
        const snapshots: ?[]const Snapshot = if (count == std.math.maxInt(u32)) null else blk: {
            if (count > (content.len - pos) / @sizeOf(Snapshot)) return null;
            const buf = allocator.alloc(Snapshot, count) catch return null;
            for (buf) |*snapshot| snapshot.* = .{
                .hash = readVal(u64, content, &pos),
                .timestamp_ms = readVal(i64, content, &pos),
                .cost = readVal(f64, content, &pos),
                .last_cost = readVal(f64, content, &pos),
            };
            break :blk buf;
        };
        file.* = .{
            .path = path,
            .file_size = file_size,
            .ctime_ns = ctime_ns,
            .lifetime_cost = lifetime_cost,
            .parsed_size = parsed_size,
            .index_hash = index_hash,
            .checkpoint = if (checkpoint.startTime > 0) checkpoint else null,
            .snapshots = snapshots,
        };
        parsed += 1;
    }
    complete = true;
    return .{
        .scan = scan,
        .files = files,
        .write_time_s = write_time_s,
        .last_full_scan_s = last_full_scan_s,
        .day_start_ms = hdr_day_start_ms,
        .window_end_ms = if (has_window != 0) window_end_ms else null,
    };
}

fn readCache(allocator: std.mem.Allocator, cp: []const u8) ?CacheResult {
    var f = Io.Dir.openFileAbsolute(g_io, cp, .{}) catch return null;
    defer f.close(g_io);
    var rbuf: [4096]u8 = undefined;
    var reader = f.readerStreaming(g_io, &rbuf);
    const content = reader.interface.allocRemaining(allocator, .limited(cache_max_bytes)) catch return null;
    return parseCacheBytes(allocator, content);
}

fn writeVal(w: anytype, value: anytype) !void {
    const T = @TypeOf(value);
    const Int = @Int(.unsigned, @bitSizeOf(T));
    var buf: [@sizeOf(T)]u8 = undefined;
    mem.writeInt(Int, &buf, @bitCast(value), .little);
    try w.writeAll(&buf);
}

fn serializeCacheBytes(w: anytype, result: ScanResult, files: []const CachedFileEntry, now_s: i64, last_full_scan_s: i64, day_start_ms: i64, window_end_ms: ?i64) !void {
    try w.writeAll(&cache_magic);
    try writeVal(w, cache_ver);
    try writeVal(w, now_s);
    try writeVal(w, last_full_scan_s);
    try writeVal(w, result.today_cost);
    try w.writeAll(&[_]u8{if (result.block != null) 1 else 0});
    try writeVal(w, if (result.block) |b| b.start_ms else @as(i64, 0));
    try writeVal(w, if (result.block) |b| b.end_ms else @as(i64, 0));
    try writeVal(w, if (result.block) |b| b.cost else @as(f64, 0));
    try writeVal(w, if (result.block) |b| b.burn_rate_per_hr else @as(f64, 0));
    try writeVal(w, day_start_ms);
    try w.writeAll(&[_]u8{if (window_end_ms != null) 1 else 0});
    try writeVal(w, window_end_ms orelse @as(i64, 0));
    try writeVal(w, @as(u32, @intCast(files.len)));

    var encoded_size = cache_header_size;
    for (files) |f| encoded_size += 2 + f.path.len + cache_file_summary_size;
    if (encoded_size > cache_max_bytes) return error.CacheTooLarge;
    var remaining_rows = (cache_max_bytes - encoded_size) / @sizeOf(Snapshot);
    for (files) |entry| {
        var len_buf: [2]u8 = undefined;
        mem.writeInt(u16, &len_buf, @intCast(entry.path.len), .little);
        try w.writeAll(&len_buf);
        try w.writeAll(entry.path);
        try writeVal(w, entry.file_size);
        try writeVal(w, entry.ctime_ns);
        try writeVal(w, entry.lifetime_cost);
        try writeVal(w, entry.parsed_size);
        try writeVal(w, entry.index_hash);
        const checkpoint = entry.checkpoint orelse CostCheckpoint{ .startTime = 0, .totalCostUSD = 0, .totalDuration = 0 };
        try writeVal(w, checkpoint.startTime);
        try writeVal(w, checkpoint.totalCostUSD);
        try writeVal(w, checkpoint.totalDuration);
        const snapshots = entry.snapshots orelse {
            try writeVal(w, @as(u32, std.math.maxInt(u32)));
            continue;
        };
        if (snapshots.len > remaining_rows) {
            try writeVal(w, @as(u32, std.math.maxInt(u32)));
            continue;
        }
        remaining_rows -= snapshots.len;
        try writeVal(w, @as(u32, @intCast(snapshots.len)));
        for (snapshots) |t| {
            try writeVal(w, t.hash);
            try writeVal(w, t.timestamp_ms);
            try writeVal(w, t.cost);
            try writeVal(w, t.last_cost);
        }
    }
}

fn logWriteCacheError(path: []const u8, err: anyerror) void {
    // A missing config dir is expected when Claude Code has never run — stay
    // silent. Permission / I/O errors mean caching is silently disabled (every
    // render pays a full scan), so surface them for debugging.
    if (err == error.FileNotFound) return;
    var buf: [512]u8 = undefined;
    if (mem.print(&buf, "cc-statusline: write cache {s} failed: {s}\n", .{ path, @errorName(err) })) |msg| {
        Io.File.stderr().writeStreamingAll(g_io, msg) catch {};
    } else |_| {}
}

/// Unique-per-call suffix for the cache temp file. Concurrent Claude Code
/// sessions each run their own cc-statusline, and a shared `.tmp` name let
/// two writers truncate and interleave into one inode before the rename.
/// There is no libc, so no portable getpid; the awake clock in nanoseconds
/// is as unique as two processes can be. `exclusive` then makes an actual
/// collision a skipped write rather than a corrupt one.
pub fn tmpPath(io: Io, buf: []u8, cp: []const u8) ?[]const u8 {
    const ns: u64 = @bitCast(@as(i64, @intCast(Io.Clock.awake.now(io).nanoseconds)));
    return mem.print(buf, "{s}.{x}.tmp", .{ cp, ns }) catch null;
}

fn writeCache(result: ScanResult, files: []const CachedFileEntry, now_s: i64, last_full_scan_s: i64, day_start_ms: i64, window_end_ms: ?i64, cp: []const u8) bool {
    var tmp_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_path = tmpPath(g_io, &tmp_buf, cp) orelse return false;
    var f = Io.Dir.createFileAbsolute(g_io, tmp_path, .{ .exclusive = true }) catch |err| {
        if (err != error.PathAlreadyExists) logWriteCacheError(tmp_path, err);
        return false;
    };
    defer f.close(g_io);
    var wbuf: [8192]u8 = undefined;
    var writer = f.writerStreaming(g_io, &wbuf);
    const written = blk: {
        serializeCacheBytes(&writer.interface, result, files, now_s, last_full_scan_s, day_start_ms, window_end_ms) catch break :blk false;
        writer.interface.flush() catch break :blk false;
        break :blk true;
    };
    if (!written) {
        Io.Dir.deleteFileAbsolute(g_io, tmp_path) catch {};
        return false;
    }
    Io.Dir.renameAbsolute(tmp_path, cp, g_io) catch |err| {
        logWriteCacheError(cp, err);
        Io.Dir.deleteFileAbsolute(g_io, tmp_path) catch {};
        return false;
    };
    return true;
}

// ============================================================
// Scan Orchestration
// ============================================================

/// Bench-only entry that bypasses the cache read and forces a full scan from
/// `projects_path`. Note it still writes the cache to `cp` — benches pass a
/// sandbox path. The CLI publishes its scan cache together with the cost view.
pub fn benchFullScan(io: Io, allocator: std.mem.Allocator, projects_path: []const u8, now_ms: i64, day_start_ms: i64, cp: []const u8) !ScanResult {
    g_io = io;
    const now_s = @divFloor(now_ms, @as(i64, 1000));
    return (try fullScan(allocator, projects_path, now_ms, now_s, day_start_ms, null, cp, null)).scan;
}

/// Phases of `benchFullScanProfiled`. Used as both a label source and an index
/// into `PhaseTimings`, so adding a phase requires touching only one place.
pub const Phase = enum {
    collect,
    open,
    read_parse,
    copy,
    cost,
    block,
    write_cache,
};

pub const phase_count = @typeInfo(Phase).@"enum".field_names.len;

/// Per-phase wall-clock budget for one fullScan invocation, indexed by `Phase`.
/// Sums to ~total fullScan ns (modulo Clock.awake.now overhead, ~10-100 ns per probe).
pub const PhaseTimings = [phase_count]u64;

pub fn benchFullScanProfiled(
    io: Io,
    allocator: mem.Allocator,
    projects_path: []const u8,
    now_ms: i64,
    day_start_ms: i64,
    timings: *PhaseTimings,
    cp: []const u8,
) !ScanResult {
    g_io = io;
    @memset(timings, 0);
    return (try fullScan(allocator, projects_path, now_ms, @divFloor(now_ms, 1000), day_start_ms, null, cp, timings)).scan;
}

pub const FileCost = struct {
    size: i64,
    cost: f64,
    rows: []const Snapshot,
    index_hash: u64,
};

pub fn parseFileCostSince(io: Io, allocator: std.mem.Allocator, path: []const u8, start_ms: i64) ?FileCost {
    var index = FileIndex{};
    const size = readCostFile(io, allocator, path, &index, null) orelse return null;
    return .{
        .size = size,
        .cost = if (start_ms == 0) index.lifetimeCost() else snapshotCostSince(index.rows.items, start_ms),
        .rows = index.rows.items,
        .index_hash = index.fingerprint(),
    };
}

pub fn recoverHistory(io: Io, a: mem.Allocator, saved: CostHistory, path: []const u8, size: i64, hash: u64, tracked: []const CachedFileEntry) !CostHistory {
    if (saved.keyed or size <= 0 or hash == 0) return saved;
    for (tracked) |f| {
        if (f.index_hash == hash and mem.eql(u8, f.path, path)) {
            if (f.snapshots) |rows| return try CostHistory.fromRows(a, rows);
        }
    }
    const index = indexAt(io, a, path, size) orelse return saved;
    if (index.fingerprint() != hash) return saved;
    return try CostHistory.fromRows(a, index.rows.items);
}

/// The history of a file's first `size` bytes. Without a fingerprint, a
/// rewrite of that prefix goes unnoticed.
pub fn historyAt(io: Io, a: mem.Allocator, path: []const u8, size: i64) !?CostHistory {
    if (size <= 0) return null;
    const index = indexAt(io, a, path, size) orelse return null;
    return try CostHistory.fromRows(a, index.rows.items);
}

fn indexAt(io: Io, a: mem.Allocator, path: []const u8, size: i64) ?FileIndex {
    var index: FileIndex = .{};
    _ = readCostFile(io, a, path, &index, @intCast(size)) orelse return null;
    return index;
}

fn readCostFile(io: Io, allocator: std.mem.Allocator, path: []const u8, entries: anytype, length: ?u64) ?i64 {
    g_io = io;
    var f = Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer f.close(io);
    const stat = f.stat(io) catch return null;
    if (stat.kind != .file) return null;
    var rbuf: [jsonl_buf_size]u8 = undefined;
    var reader = f.readerStreaming(io, &.{});
    const size = length orelse stat.size;
    if (size > stat.size) return null;
    var bounded = reader.interface.limited(.limited64(size), &rbuf);
    _ = parseJsonlReader(allocator, &bounded.interface, entries) catch return null;
    if (reader.err != null or bounded.remaining != .nothing) return null;
    return @intCast(size);
}

const CheckpointStarts = struct {
    id: []const u8,
    starts: std.AutoArrayHashMapUnmanaged(i64, void) = .empty,
};

pub fn checkpointStarts(io: Io, a: mem.Allocator, path: []const u8, id: []const u8, limit: u64) []const i64 {
    var history: CheckpointStarts = .{ .id = id };
    _ = readCostFile(io, a, path, &history, limit) orelse return &.{};
    const dates = history.starts.keys();
    mem.sort(i64, dates, {}, std.sort.asc(i64));
    return dates;
}

const OpeningSearch = struct {
    index: FileIndex = .{},
    // For a vanished file, only rows old enough to have been priced can
    // reconstruct its saved cost. The complete index still verifies this read.
    verification: ?struct { full: FileIndex = .{}, priced_by_ms: i64 } = null,
    start_ms: i64,
    opening: OpeningCost,
    scoped: ?f64 = null,
    running_cost: f64 = 0,
    running_scoped: f64 = 0,
    matches_scoped: bool = false,
    hasher: std.hash.Wyhash = .init(0),
    hashed_rows: usize = 0,

    // A v2 opening has only a length and total. Both must agree at a complete record.
    fn checkV2Boundary(self: *OpeningSearch, pos: i64) void {
        if (self.opening.index_hash == 0 and pos == self.opening.size and @abs(self.index.lifetimeCost() - self.opening.cost) < 1e-9)
            self.scoped = snapshotCostSince(self.index.rows.items, self.start_ms);
    }

    fn append(self: *OpeningSearch, allocator: mem.Allocator, entry: TranscriptEntry) !void {
        if (self.verification) |*v| {
            try v.full.append(allocator, entry);
            if (entry.timestamp_ms > v.priced_by_ms) return;
        }
        const amount_only = self.opening.size < 0 and self.opening.index_hash == 0;
        if (!amount_only and (self.scoped != null or self.opening.index_hash == 0))
            return self.index.append(allocator, entry);
        const i = self.index.ids.get(entry.dedup_hash) orelse self.index.rows.items.len;
        const previous = if (i < self.index.rows.items.len) self.index.rows.items[i] else null;
        try self.index.append(allocator, entry);
        const row = self.index.rows.items[i];
        if (previous) |old| {
            if (mem.eql(u8, mem.asBytes(&row), mem.asBytes(&old))) return;
            if (i < self.hashed_rows) {
                self.hasher = .init(0);
                self.hashed_rows = 0;
            }
        }
        self.running_cost += row.last_cost - if (previous) |old| old.last_cost else 0;
        if (amount_only) {
            // An absent file keeps the price of an earlier cutoff, which is either
            // its lifetime or its scoped total. The two can match different prefixes.
            self.running_scoped += row.costSince(self.start_ms) - if (previous) |old| old.costSince(self.start_ms) else 0;
            if (@abs(self.running_scoped - self.opening.cost) <= 1e-9) self.matches_scoped = true;
            if (@abs(self.running_cost - self.opening.cost) <= 1e-9)
                self.scoped = @max(self.scoped orelse 0, self.running_scoped);
            return;
        }
        if (@abs(self.running_cost - self.opening.cost) > 1e-9) return;
        self.hasher.update(mem.sliceAsBytes(self.index.rows.items[self.hashed_rows..]));
        self.hashed_rows = self.index.rows.items.len;
        if (self.hasher.final() == self.opening.index_hash) self.scoped = snapshotCostSince(self.index.rows.items, self.start_ms);
    }
};

pub const OpeningCost = struct {
    size: i64,
    cost: f64,
    index_hash: u64,
    history: CostHistory = .{},

    pub fn costFromRange(self: OpeningCost, start_ms: i64) ?f64 {
        return self.history.since(start_ms);
    }

    const Price = struct {
        basis: union(enum) { scoped: f64, rewritten: struct { before_period: f64, in_period: f64 } },
        matches_scoped: bool = false,
    };

    /// Appended records may replay an opening request at a different price.
    /// Match the priced index before applying those later replays.
    pub fn price(self: OpeningCost, io: Io, allocator: mem.Allocator, path: []const u8, start_ms: i64, current_hash: u64, priced_by_ms: ?i64) ?Price {
        var search = OpeningSearch{
            .start_ms = start_ms,
            .opening = self,
            .verification = if (priced_by_ms) |t| .{ .priced_by_ms = t } else null,
        };
        _ = readCostFile(io, allocator, path, &search, null) orelse return null;
        const full = if (search.verification) |*v| &v.full else &search.index;
        if (full.fingerprint() != current_hash) return null;
        if (search.scoped) |cost| return .{ .basis = .{ .scoped = cost }, .matches_scoped = search.matches_scoped };
        if (search.matches_scoped) return .{ .basis = .{ .scoped = self.cost } };
        var before_period: f64 = 0;
        var in_period: f64 = 0;
        for (search.index.rows.items) |row| {
            if (row.timestamp_ms < start_ms) before_period += row.last_cost else in_period += row.last_cost;
        }
        return .{ .basis = .{ .rewritten = .{ .before_period = before_period, .in_period = in_period } } };
    }
};

/// Which 5-hour window the next scan runs against, and whether the cached
/// result still belongs to that window.
const WindowPlan = struct {
    reset_ms: ?i64,
    reuse_cache: bool,
};

/// Only a call carrying a session JSON knows the real reset, so the one any
/// earlier call recorded is what a stdin-less caller scans by. Without it the
/// block falls back to the gap heuristic, which anchors on activity rather than
/// on Claude Code's reset hour and so reads as a sudden jump in the 5h cost.
fn planWindow(cached_window_ms: ?i64, resets_at_ms: ?i64, now_ms: i64) WindowPlan {
    const known = resets_at_ms orelse cached_window_ms;
    const current = if ((known orelse 0) > now_ms) known else null;
    return .{ .reset_ms = current, .reuse_cache = current == cached_window_ms };
}

pub const CacheOptions = struct {
    pending: ?*?CacheUpdate = null,
    reusable: bool = true,
};

/// Active session files can invalidate the cached result or file list before its TTL.
pub fn prepareTranscripts(io: Io, env: *const std.process.Environ.Map, allocator: std.mem.Allocator, now_ms: i64, day_start_ms: i64, resets_at_ms: ?i64, fresh: []const FileInfo, options: CacheOptions) ?ScanOutput {
    g_io = io;
    const config_dir = getConfigDir(allocator, env) catch return null;
    const projects_path = Io.Dir.path.join(allocator, &.{ config_dir, "projects" }) catch return null;
    const cp = allocator.print("{s}/{s}", .{ config_dir, cache_name }) catch return null;
    const target: CacheTarget = .{ .path = cp, .pending = options.pending };
    const now_s = @divFloor(now_ms, @as(i64, 1000));

    var reset_ms = planWindow(null, resets_at_ms, now_ms).reset_ms;

    const reusable = if (options.reusable) readCache(allocator, cp) else null;
    if (reusable) |cached| {
        const plan = planWindow(cached.window_end_ms, resets_at_ms, now_ms);
        reset_ms = plan.reset_ms;

        if (plan.reuse_cache and cached.day_start_ms == day_start_ms) {
            const change = sessionFileChange(cached.files, fresh, projects_path, now_ms);
            const reuse_totals = change == .unchanged and now_s - cached.write_time_s <= cache_ttl_s;
            const reuse_file_list = change != .new_file and now_s - cached.last_full_scan_s <= file_list_ttl_s and cached.files.len > 0;
            if ((reuse_totals or reuse_file_list) and cachedPathsReadable(allocator, projects_path, cached.files)) {
                if (reuse_totals) return .{ .scan = cached.scanAt(now_ms), .files = cached.files, .window_end_ms = reset_ms };
                if (prepareDiff(allocator, cached, now_ms, now_s, day_start_ms, target)) |result| {
                    return result;
                }
            }
        }
    }

    const known: []const CachedFileEntry = if (reusable) |cached| cached.files else &.{};
    return prepareFull(allocator, projects_path, now_ms, now_s, day_start_ms, reset_ms, target, null, known) catch null;
}

fn cachedPathsReadable(allocator: mem.Allocator, projects_path: []const u8, files: []const CachedFileEntry) bool {
    var checked_dirs: std.StringHashMapUnmanaged(void) = .empty;
    defer checked_dirs.deinit(allocator);
    for (files) |file| {
        Io.Dir.cwd().access(g_io, file.path, .{ .read = true }) catch return false;
        var parent = Io.Dir.path.dirname(file.path) orelse return false;
        // Search permission can allow opening a known file even when a full scan cannot list its directory.
        while (true) {
            const checked = checked_dirs.getOrPut(allocator, parent) catch return false;
            if (checked.found_existing) break;
            Io.Dir.cwd().access(g_io, parent, .{ .read = true }) catch return false;
            if (mem.eql(u8, parent, projects_path)) break;
            parent = Io.Dir.path.dirname(parent) orelse return false;
        }
    }
    return true;
}

const SessionFileChange = enum { unchanged, resized, new_file };

fn sessionFileChange(files: []const CachedFileEntry, current: []const FileInfo, projects_path: []const u8, now_ms: i64) SessionFileChange {
    var change: SessionFileChange = .unchanged;
    for (current) |c| {
        if (findCachedFile(files, c.path)) |f| {
            if (f.file_size != c.size) change = .resized;
        } else if (isDiscoverableTranscript(projects_path, c.path, now_ms)) {
            return .new_file;
        }
    }
    return change;
}

pub fn findCachedFile(files: []const CachedFileEntry, path: []const u8) ?CachedFileEntry {
    for (files) |f| {
        if (mem.eql(u8, f.path, path)) return f;
    }
    return null;
}

/// Mirror project discovery for one reported path. Old subagent logs still
/// contribute to session lifetime cost but must not trigger a full scan on every render.
fn isDiscoverableTranscript(projects_path: []const u8, path: []const u8, now_ms: i64) bool {
    const suffix = mem.cutPrefix(u8, path, projects_path) orelse return false;
    const relative = mem.cutPrefix(u8, suffix, "/") orelse return false;
    if (!mem.endsWith(u8, relative, ".jsonl") or mem.findScalar(u8, relative, '/') == null) return false;
    var dir = Io.Dir.openDirAbsolute(g_io, projects_path, .{}) catch return false;
    defer dir.close(g_io);
    var parts = mem.splitScalar(u8, relative, '/');
    var name = parts.next().?;
    while (parts.next()) |next| {
        if (name.len == 0 or mem.eql(u8, name, ".") or mem.eql(u8, name, "..")) return false;
        const child = dir.openDir(g_io, name, .{ .follow_symlinks = false }) catch return false;
        dir.close(g_io);
        dir = child;
        name = next;
    }
    const stat = dir.statFile(g_io, name, .{ .follow_symlinks = false }) catch return false;
    return isRecentLog(stat, now_ms - scan_window_ms);
}

pub const FileIndex = struct {
    rows: std.ArrayList(Snapshot) = .empty,
    ids: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    session_id: ?[]const u8 = null,
    checkpoint: ?CostCheckpoint = null,

    fn fromCache(allocator: mem.Allocator, previous: []const Snapshot) !FileIndex {
        var index = FileIndex{};
        try index.rows.appendSlice(allocator, previous);
        for (previous, 0..) |snap, i| {
            if (snap.hash != 0) try index.ids.put(allocator, snap.hash, i);
        }
        return index;
    }

    fn append(index: *FileIndex, allocator: mem.Allocator, entry: TranscriptEntry) !void {
        const snap = Snapshot.fromEntry(entry);
        if (snap.hash == 0) return index.rows.append(allocator, snap);
        const slot = try index.ids.getOrPut(allocator, snap.hash);
        if (slot.found_existing) {
            const old = &index.rows.items[slot.value_ptr.*];
            if (snap.newer(old.*)) old.* = snap;
            old.last_cost = snap.cost;
            return;
        }
        errdefer _ = index.ids.remove(snap.hash);
        try index.rows.append(allocator, snap);
        slot.value_ptr.* = index.rows.items.len - 1;
    }

    fn lifetimeCost(index: *const FileIndex) f64 {
        var cost: f64 = 0;
        for (index.rows.items) |row| cost += row.last_cost;
        return cost;
    }

    fn fingerprint(index: *const FileIndex) u64 {
        return std.hash.Wyhash.hash(0, mem.sliceAsBytes(index.rows.items));
    }
};

fn refreshFileIndex(allocator: mem.Allocator, file: *CachedFileEntry, size: i64) !void {
    const f = try Io.Dir.openFileAbsolute(g_io, file.path, .{});
    defer f.close(g_io);
    var buf: [jsonl_buf_size]u8 = undefined;
    var reader = f.reader(g_io, &buf);
    const offset = if (file.snapshots != null) file.parsed_size else 0;
    try reader.seekTo(@intCast(offset));
    var index = if (file.snapshots) |rows| try FileIndex.fromCache(allocator, rows) else FileIndex{};
    index.session_id = Io.Dir.path.stem(file.path);
    if (offset > 0) index.checkpoint = file.checkpoint;
    file.parsed_size = offset + try parseJsonlReader(allocator, &reader.interface, &index);
    file.file_size = size;
    file.ctime_ns = 0;
    file.snapshots = index.rows.items;
    file.index_hash = index.fingerprint();
    file.checkpoint = index.checkpoint;
    file.lifetime_cost = index.lifetimeCost();
}

/// Read only appended bytes, then apply the same accounting as a full scan.
fn prepareDiff(allocator: mem.Allocator, cached: CacheResult, now_ms: i64, now_s: i64, day_start_ms: i64, target: CacheTarget) ?ScanOutput {
    const files = allocator.dupe(CachedFileEntry, cached.files) catch return null;
    var changed = false;
    for (files) |*file| {
        const st = Io.Dir.cwd().statFile(g_io, file.path, .{}) catch return null;
        const size: i64 = @intCast(st.size);
        if (size < file.file_size) return null;
        if (size == file.file_size) continue;
        refreshFileIndex(allocator, file, size) catch return null;
        changed = true;
    }
    if (changed) for (files) |*file| {
        if (file.snapshots == null) refreshFileIndex(allocator, file, file.file_size) catch return null;
    };
    var timer = PhaseTimer{ .timings = null };
    const result = if (changed) aggregate(allocator, files, now_ms, day_start_ms, cached.window_end_ms, &timer) catch return null else cached.scanAt(now_ms);
    target.store(.{ .scan = result, .files = files, .write_time_s = now_s, .last_full_scan_s = cached.last_full_scan_s, .day_start_ms = day_start_ms, .window_end_ms = cached.window_end_ms });
    return .{ .scan = result, .files = files, .window_end_ms = cached.window_end_ms };
}

fn aggregate(allocator: mem.Allocator, files: []CachedFileEntry, now_ms: i64, day_start_ms: i64, resets_at_ms: ?i64, timer: *PhaseTimer) !ScanResult {
    var winners: std.AutoArrayHashMapUnmanaged(u64, Snapshot) = .empty;
    var unique: std.ArrayList(Snapshot) = .empty;
    var row_count: usize = 0;
    for (files) |file| row_count += (file.snapshots orelse return error.MissingIndex).len;
    try winners.ensureTotalCapacity(allocator, row_count);
    try unique.ensureTotalCapacity(allocator, row_count);
    // Keep floating-point summation independent of directory enumeration order.
    mem.sort(CachedFileEntry, files, {}, struct {
        fn byPath(_: void, a: CachedFileEntry, b: CachedFileEntry) bool {
            return mem.lessThan(u8, a.path, b.path);
        }
    }.byPath);
    for (files) |file| {
        for (file.snapshots orelse return error.MissingIndex) |snap| {
            if (snap.hash == 0) {
                try unique.append(allocator, snap);
                continue;
            }
            const slot = try winners.getOrPut(allocator, snap.hash);
            if (slot.found_existing and !snap.newer(slot.value_ptr.*)) continue;
            slot.value_ptr.* = snap;
        }
    }
    try unique.appendSlice(allocator, winners.values());
    var today: f64 = 0;
    for (unique.items) |snap| {
        if (snap.timestamp_ms >= day_start_ms) today += snap.cost;
    }
    timer.lap(.cost);
    const block = computeBlock(unique.items, now_ms, resets_at_ms);
    timer.lap(.block);
    return .{ .today_cost = today, .block = block };
}

const PhaseTimer = struct {
    timings: ?*PhaseTimings,
    start: Io.Timestamp = undefined,

    fn lap(timer: *PhaseTimer, phase: Phase) void {
        if (timer.timings) |times| {
            const end = Io.Clock.awake.now(g_io);
            times[@backingInt(phase)] += @intCast(timer.start.durationTo(end).nanoseconds);
            timer.start = end;
        }
    }
};

fn fullScan(allocator: mem.Allocator, projects_path: []const u8, now_ms: i64, now_s: i64, day_start_ms: i64, resets_at_ms: ?i64, cp: []const u8, timings: ?*PhaseTimings) !ScanOutput {
    return prepareFull(allocator, projects_path, now_ms, now_s, day_start_ms, resets_at_ms, .{ .path = cp }, timings, &.{});
}

/// The cached index of a file untouched since it was last read in full.
fn reuseIndex(known: []const CachedFileEntry, fi: FileInfo) ?CachedFileEntry {
    const file = findCachedFile(known, fi.path) orelse return null;
    if (file.snapshots == null or file.ctime_ns == 0) return null;
    if (fi.size != file.file_size or fi.ctime_ns != file.ctime_ns) return null;
    Io.Dir.cwd().access(g_io, fi.path, .{ .read = true }) catch return null;
    return file;
}

fn prepareFull(allocator: mem.Allocator, projects_path: []const u8, now_ms: i64, now_s: i64, day_start_ms: i64, resets_at_ms: ?i64, target: CacheTarget, timings: ?*PhaseTimings, known: []const CachedFileEntry) !ScanOutput {
    var timer = PhaseTimer{ .timings = timings };
    if (timings != null) timer.start = Io.Clock.awake.now(g_io);
    var complete = true;
    const infos = try collectTranscriptFiles(allocator, projects_path, now_ms, &complete);
    timer.lap(.collect);
    var files: std.ArrayList(CachedFileEntry) = .empty;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();

    for (infos) |fi| {
        if (reuseIndex(known, fi)) |file| {
            try files.append(allocator, file);
            continue;
        }
        _ = arena.reset(.retain_capacity);
        const tmp = arena.allocator();
        var f = Io.Dir.openFileAbsolute(g_io, fi.path, .{}) catch |err| {
            if (err != error.FileNotFound) complete = false;
            continue;
        };
        defer f.close(g_io);
        var buf: [jsonl_buf_size]u8 = undefined;
        var reader = f.readerStreaming(g_io, jsonlReadBuf(tmp, fi.size, &buf));
        timer.lap(.open);
        var index = FileIndex{ .session_id = Io.Dir.path.stem(fi.path) };
        const parsed = parseJsonlReader(tmp, &reader.interface, &index) catch |err| switch (err) {
            error.ReadFailed => {
                complete = false;
                continue;
            },
            else => return err,
        };
        timer.lap(.read_parse);

        const rows = try allocator.dupe(Snapshot, index.rows.items);
        try files.append(allocator, .{
            .path = fi.path,
            .file_size = fi.size,
            .ctime_ns = if (fi.ctime_ns < now_s * std.time.ns_per_s) fi.ctime_ns else 0,
            .parsed_size = parsed,
            .lifetime_cost = index.lifetimeCost(),
            .index_hash = index.fingerprint(),
            .checkpoint = index.checkpoint,
            .snapshots = rows,
        });
        timer.lap(.copy);
    }
    const result = try aggregate(allocator, files.items, now_ms, day_start_ms, resets_at_ms, &timer);
    if (complete) target.store(.{ .scan = result, .files = files.items, .write_time_s = now_s, .last_full_scan_s = now_s, .day_start_ms = day_start_ms, .window_end_ms = resets_at_ms });
    timer.lap(.write_cache);
    return .{ .scan = result, .files = files.items, .window_end_ms = resets_at_ms, .complete = complete };
}

// ============================================================
// Tests
// ============================================================

pub fn scanTranscripts(io: Io, env: *const std.process.Environ.Map, allocator: std.mem.Allocator, now_ms: i64, day_start_ms: i64, resets_at_ms: ?i64, fresh: []const FileInfo) ?ScanOutput {
    return prepareTranscripts(io, env, allocator, now_ms, day_start_ms, resets_at_ms, fresh, .{});
}

fn diffScan(allocator: mem.Allocator, cached: CacheResult, now_ms: i64, now_s: i64, day_start_ms: i64, cp: []const u8) ?ScanOutput {
    return prepareDiff(allocator, cached, now_ms, now_s, day_start_ms, .{ .path = cp });
}

test "identifyActiveBlock empty entries" {
    var entries = [_]Snapshot{};
    try std.testing.expectEqual(@as(?BlockInfo, null), identifyActiveBlock(&entries, 1000));
}

test "identifyActiveBlock single entry" {
    const now_ms: i64 = 1700000000 * 1000;
    var entries = [_]Snapshot{
        .{ .timestamp_ms = now_ms - 60000, .cost = 1 },
    };
    const block = identifyActiveBlock(&entries, now_ms);
    try std.testing.expect(block != null);
    try std.testing.expect(block.?.cost > 0);
    try std.testing.expect(block.?.start_ms <= entries[0].timestamp_ms);
}

test "identifyActiveBlock gap detection" {
    const base_ms: i64 = 1700000000 * 1000;
    const gap = block_duration_ms + 1000;
    var entries = [_]Snapshot{
        .{ .timestamp_ms = base_ms, .cost = 1 },
        .{ .timestamp_ms = base_ms + gap, .cost = 2 },
    };
    const now_ms = base_ms + gap + 60000;
    const block = identifyActiveBlock(&entries, now_ms);
    try std.testing.expect(block != null);
    try std.testing.expect(block.?.start_ms >= base_ms + gap - 3600 * 1000);
}

test "identical records count once within a file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const content =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"id":"msg_001","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":500}},"requestId":"req_001"}
        \\
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"id":"msg_001","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":500}},"requestId":"req_001"}
    ;

    var index = FileIndex{};
    try parseJsonlContent(alloc, content, &index);
    try std.testing.expectEqual(@as(usize, 1), index.rows.items.len);
}

test "same-file streaming updates keep the final usage" {
    // Streaming writes several lines per (msg_id, requestId); intermediate
    // lines carry a placeholder output_tokens and only the final line the
    // real count, so dedup must keep the last snapshot.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const content =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"id":"msg_001","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":6}},"requestId":"req_001"}
        \\{"timestamp":"2025-06-15T10:00:01Z","message":{"id":"msg_001","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":6}},"requestId":"req_001"}
        \\{"timestamp":"2025-06-15T10:00:02Z","message":{"id":"msg_001","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":751}},"requestId":"req_001"}
    ;

    var index = FileIndex{};
    try parseJsonlContent(alloc, content, &index);
    try std.testing.expectEqual(@as(usize, 1), index.rows.items.len);
    try std.testing.expectApproxEqAbs(0.003 + 751 * 0.000015, index.rows.items[0].cost, 1e-12);
}

test "parseJsonlContent same-file invalid duplicate does not clobber entry" {
    // A duplicate line missing usage/timestamp must keep the existing entry.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const content =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"id":"msg_001","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":500}},"requestId":"req_001"}
        \\{"message":{"id":"msg_001","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1,"output_tokens":1}},"requestId":"req_001"}
    ;

    var index = FileIndex{};
    try parseJsonlContent(alloc, content, &index);
    try std.testing.expectEqual(@as(usize, 1), index.rows.items.len);
    try std.testing.expectApproxEqAbs(0.0105, index.rows.items[0].cost, 1e-12);
}

test "parseJsonlContent no dedup without ids" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const content =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":500}}}
        \\
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":500}}}
    ;

    var index = FileIndex{};
    try parseJsonlContent(alloc, content, &index);
    try std.testing.expectEqual(@as(usize, 2), index.rows.items.len);
}

test "cache roundtrip with block" {
    const Writer = std.Io.Writer;
    var aw: Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    const scan = ScanResult{
        .today_cost = 12.345,
        .block = .{
            .start_ms = 1000000,
            .end_ms = 19000000,
            .cost = 5.67,
            .burn_rate_per_hr = 1.23,
        },
    };
    const snapshots = [_]Snapshot{
        .{ .hash = 0xDEADBEEF, .timestamp_ms = 1699990000000, .cost = 0.125, .last_cost = 0.10 },
        .{ .hash = 0xCAFEBABE, .timestamp_ms = 1699990005000, .cost = 2.5 },
    };
    const files = [_]CachedFileEntry{
        .{ .path = "/tmp/test/file1.jsonl", .file_size = 4096, .parsed_size = 4096, .snapshots = &snapshots },
        .{ .path = "/tmp/test/file2.jsonl", .file_size = 8192, .parsed_size = 8000 },
    };
    const now_s: i64 = 1700000000;
    const last_full_scan_s: i64 = 1699999900;
    const day_start_ms: i64 = 1699920000000;
    const window_end_ms: i64 = 19000000;

    try serializeCacheBytes(&aw.writer, scan, &files, now_s, last_full_scan_s, day_start_ms, window_end_ms);

    const result = parseCacheBytes(std.testing.allocator, aw.writer.buffered()) orelse
        return error.TestUnexpectedResult;
    defer std.testing.allocator.free(result.files);
    defer for (result.files) |f| std.testing.allocator.free(f.snapshots.?);

    try std.testing.expectEqual(now_s, result.write_time_s);
    try std.testing.expectEqual(last_full_scan_s, result.last_full_scan_s);
    try std.testing.expectEqual(day_start_ms, result.day_start_ms);
    try std.testing.expectEqual(@as(?i64, window_end_ms), result.window_end_ms);
    try std.testing.expectApproxEqAbs(@as(f64, 12.345), result.scan.today_cost, 1e-10);

    const block = result.scan.block orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i64, 1000000), block.start_ms);
    try std.testing.expectEqual(@as(i64, 19000000), block.end_ms);
    try std.testing.expectApproxEqAbs(@as(f64, 5.67), block.cost, 1e-10);
    try std.testing.expectApproxEqAbs(@as(f64, 1.23), block.burn_rate_per_hr, 1e-10);

    try std.testing.expectEqual(@as(usize, 2), result.files.len);
    try std.testing.expectEqualStrings("/tmp/test/file1.jsonl", result.files[0].path);
    try std.testing.expectEqual(@as(i64, 4096), result.files[0].file_size);
    try std.testing.expectEqual(@as(i64, 4096), result.files[0].parsed_size);
    try std.testing.expectEqualStrings("/tmp/test/file2.jsonl", result.files[1].path);
    try std.testing.expectEqual(@as(i64, 8192), result.files[1].file_size);
    try std.testing.expectEqual(@as(i64, 8000), result.files[1].parsed_size);

    try std.testing.expectEqual(@as(usize, 2), result.files[0].snapshots.?.len);
    try std.testing.expectEqual(@as(u64, 0xDEADBEEF), result.files[0].snapshots.?[0].hash);
    try std.testing.expectEqual(@as(i64, 1699990000000), result.files[0].snapshots.?[0].timestamp_ms);
    try std.testing.expectApproxEqAbs(@as(f64, 0.125), result.files[0].snapshots.?[0].cost, 1e-10);
    try std.testing.expectEqual(0.10, result.files[0].snapshots.?[0].last_cost);
    try std.testing.expectEqual(@as(u64, 0xCAFEBABE), result.files[0].snapshots.?[1].hash);
    try std.testing.expectApproxEqAbs(@as(f64, 2.5), result.files[0].snapshots.?[1].cost, 1e-10);
    try std.testing.expectEqual(@as(usize, 0), result.files[1].snapshots.?.len);
}

test "cache roundtrip without block" {
    const Writer = std.Io.Writer;
    var aw: Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    const scan = ScanResult{ .today_cost = 0.50 };
    const files = [_]CachedFileEntry{};
    const day_start_ms: i64 = 1699920000000;

    try serializeCacheBytes(&aw.writer, scan, &files, 100, 100, day_start_ms, null);

    const result = parseCacheBytes(std.testing.allocator, aw.writer.buffered()) orelse
        return error.TestUnexpectedResult;
    defer std.testing.allocator.free(result.files);

    try std.testing.expectApproxEqAbs(@as(f64, 0.50), result.scan.today_cost, 1e-10);
    try std.testing.expectEqual(@as(?BlockInfo, null), result.scan.block);
    try std.testing.expectEqual(@as(?i64, null), result.window_end_ms);
    try std.testing.expectEqual(@as(usize, 0), result.files.len);
}

test "cache keeps its day and window so a stale day still yields the window" {
    const Writer = std.Io.Writer;
    var aw: Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    const day_start_ms: i64 = 1699920000000;
    const window_end_ms: i64 = day_start_ms + 26 * 3600 * 1000;
    try serializeCacheBytes(&aw.writer, ScanResult{}, &.{}, 100, 100, day_start_ms, window_end_ms);

    const result = parseCacheBytes(std.testing.allocator, aw.writer.buffered()) orelse
        return error.TestUnexpectedResult;
    defer std.testing.allocator.free(result.files);

    try std.testing.expectEqual(day_start_ms, result.day_start_ms);
    try std.testing.expectEqual(@as(?i64, window_end_ms), result.window_end_ms);
}

test "tmpPath is unique per call and keeps the cache path as prefix" {
    g_io = std.testing.io;
    var a: [Io.Dir.max_path_bytes]u8 = undefined;
    var b: [Io.Dir.max_path_bytes]u8 = undefined;
    const pa = tmpPath(std.testing.io, &a, "/x/statusline-cache.bin").?;
    const pb = tmpPath(std.testing.io, &b, "/x/statusline-cache.bin").?;
    try std.testing.expect(mem.startsWith(u8, pa, "/x/statusline-cache.bin."));
    try std.testing.expect(mem.endsWith(u8, pa, ".tmp"));
    try std.testing.expect(!mem.eql(u8, pa, pb));
}

test "writeCache leaves only the renamed cache behind" {
    g_io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    const cp = try tree.path(cache_name);
    try std.testing.expect(writeCache(.{ .today_cost = 1.0 }, &.{}, 100, 100, 0, null, cp));

    var count: usize = 0;
    var it = tree.tmp.dir.iterate();
    while (try it.next(std.testing.io)) |entry| {
        try std.testing.expectEqualStrings(cache_name, entry.name);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), count);

    const cached = readCache(alloc, cp) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), cached.scan.today_cost, 1e-10);
}

test "cache invalid magic" {
    var data: [cache_header_size]u8 = @splat(0);
    @memcpy(data[0..4], "NOPE");
    try std.testing.expectEqual(@as(?CacheResult, null), parseCacheBytes(std.testing.allocator, &data));
}

test "cache too short" {
    const data = [_]u8{ 'C', 'C', 'S', 'L' };
    try std.testing.expectEqual(@as(?CacheResult, null), parseCacheBytes(std.testing.allocator, &data));
}

test "cache wrong version" {
    var data: [cache_header_size]u8 = @splat(0);
    @memcpy(data[0..4], &cache_magic);
    // Write a different version (cache_ver + 1)
    mem.writeInt(u32, data[4..8], cache_ver + 1, .little);
    try std.testing.expectEqual(@as(?CacheResult, null), parseCacheBytes(std.testing.allocator, &data));
}

test "computeBlockFromWindow entries within window" {
    const window_start: i64 = 1700000000 * 1000;
    const window_end: i64 = window_start + block_duration_ms;
    const now_ms: i64 = window_start + 2 * 3600 * 1000; // 2h into window

    const inside = Snapshot{ .timestamp_ms = window_start + 60000, .cost = 1 };
    const outside = Snapshot{ .timestamp_ms = window_start - 3600 * 1000, .cost = 5 };
    var entries = [_]Snapshot{ outside, inside };

    const block = computeBlockFromWindow(&entries, window_start, window_end, now_ms);
    try std.testing.expect(block != null);

    const expected_cost = inside.cost;
    try std.testing.expectApproxEqAbs(expected_cost, block.?.cost, 1e-10);
    try std.testing.expectEqual(window_start, block.?.start_ms);
    try std.testing.expectEqual(window_end, block.?.end_ms);
    try std.testing.expect(block.?.burn_rate_per_hr > 0);
}

test "computeBlockFromWindow empty window" {
    const window_start: i64 = 1700000000 * 1000;
    const window_end: i64 = window_start + block_duration_ms;
    const now_ms: i64 = window_start + 60000;

    var entries = [_]Snapshot{
        .{ .timestamp_ms = window_start - 3600 * 1000, .cost = 1 },
    };
    const block = computeBlockFromWindow(&entries, window_start, window_end, now_ms);
    try std.testing.expectEqual(@as(?BlockInfo, null), block);
}

test "computeBlock with resets_at_ms uses window" {
    const now_ms: i64 = (time.daysFromCivil(2025, 6, 15) * 86400 + 12 * 3600) * 1000;
    const resets_at_ms: i64 = now_ms + 3 * 3600 * 1000; // resets 3h from now
    const window_start = resets_at_ms - block_duration_ms; // started 2h ago

    const in_window = Snapshot{
        .timestamp_ms = now_ms - 1 * 3600 * 1000, // 1h ago, within window
        .cost = 1,
    };
    const outside_window = Snapshot{
        .timestamp_ms = window_start - 1 * 3600 * 1000, // before window
        .cost = 5,
    };

    var entries = [_]Snapshot{ outside_window, in_window };
    const block = computeBlock(&entries, now_ms, resets_at_ms) orelse return error.TestUnexpectedResult;

    try std.testing.expectEqual(window_start, block.start_ms);
    try std.testing.expectEqual(resets_at_ms, block.end_ms);

    const expected_cost = in_window.cost;
    try std.testing.expectApproxEqAbs(expected_cost, block.cost, 1e-10);
}

// --- resolveConfigDir ---

test "resolveConfigDir with CLAUDE_CONFIG_DIR" {
    const dir = try resolveConfigDir(std.testing.allocator, "/custom/dir", null);
    defer std.testing.allocator.free(dir);
    try std.testing.expectEqualStrings("/custom/dir", dir);
}

test "resolveConfigDir falls back to HOME/.claude" {
    const dir = try resolveConfigDir(std.testing.allocator, null, "/home/user");
    defer std.testing.allocator.free(dir);
    try std.testing.expectEqualStrings("/home/user/.claude", dir);
}

test "resolveConfigDir no HOME returns error" {
    try std.testing.expectError(error.NoHome, resolveConfigDir(std.testing.allocator, null, null));
}

test "resolveConfigDir rejects relative CLAUDE_CONFIG_DIR" {
    try std.testing.expectError(error.RelativeConfigDir, resolveConfigDir(std.testing.allocator, ".claude", null));
}

test "resolveConfigDir rejects relative HOME" {
    try std.testing.expectError(error.RelativeConfigDir, resolveConfigDir(std.testing.allocator, null, "relative/home"));
}

// --- parseJsonlContent (skip branches) ---

test "parseJsonlContent skips invalid json with input_tokens" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    // Contains "input_tokens" but is not valid JSON
    try parseJsonlContent(alloc, "{broken input_tokens}", &entries);
    try std.testing.expectEqual(@as(usize, 0), entries.items.len);
}

test "parseJsonlContent skips entry without timestamp" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"message":{"model":"claude-sonnet-4-5","usage":{"input_tokens":100,"output_tokens":50}}}
    ;
    try parseJsonlContent(alloc, line, &entries);
    try std.testing.expectEqual(@as(usize, 0), entries.items.len);
}

test "parseJsonlContent skips entry without usage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    // Has timestamp and message but no usage (and "input_tokens" in another field to pass the prefix filter)
    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-sonnet-4-5"},"note":"input_tokens"}
    ;
    try parseJsonlContent(alloc, line, &entries);
    try std.testing.expectEqual(@as(usize, 0), entries.items.len);
}

test "parseJsonlContent model fallback to unknown" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    // No model field in message
    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"usage":{"input_tokens":100,"output_tokens":50}}}
    ;
    try parseJsonlContent(alloc, line, &entries);
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);
    try std.testing.expectEqualStrings("unknown", entries.items[0].model);
}

test "parseJsonlReader recovers lines exceeding the reader buffer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    const path = try tree.path("long-line.jsonl");

    const padding = try alloc.alloc(u8, 4096);
    @memset(padding, 'x');
    const line = try alloc.print(
        "{{\"timestamp\":\"2025-06-15T10:00:00Z\",\"requestId\":\"r1\",\"message\":{{\"id\":\"m1\",\"model\":\"claude-sonnet-4-5\",\"usage\":{{\"input_tokens\":100,\"output_tokens\":50}}}},\"pad\":\"{s}\"}}\n",
        .{padding},
    );

    try createTmpFile(path, line);

    var f = try Io.Dir.openFileAbsolute(std.testing.io, path, .{});
    defer f.close(std.testing.io);
    // Keep the reader buffer smaller than the line to exercise the spill path.
    var rbuf: [1024]u8 = undefined;
    var reader = f.readerStreaming(std.testing.io, &rbuf);

    var entries: std.ArrayList(TranscriptEntry) = .empty;
    const parsed = try parseJsonlReader(alloc, &reader.interface, &entries);
    try std.testing.expectEqual(@as(i64, @intCast(line.len)), parsed);

    try std.testing.expectEqual(@as(usize, 1), entries.items.len);
    try std.testing.expectEqual(@as(i64, 100), entries.items[0].usage.input_tokens);
    try std.testing.expectEqual(@as(i64, 50), entries.items[0].usage.output_tokens);
}

// --- diffScan ---

fn createTmpFile(path: []const u8, content: []const u8) !void {
    g_io = std.testing.io;
    var f = try Io.Dir.createFileAbsolute(std.testing.io, path, .{});
    defer f.close(std.testing.io);
    try f.writeStreamingAll(std.testing.io, content);
}

fn statFileSize(path: []const u8) i64 {
    const stat = Io.Dir.cwd().statFile(std.testing.io, path, .{}) catch return 0;
    return @intCast(stat.size);
}

test "diffScan no files changed returns cached result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    const path = try tree.path("nochange.jsonl");
    const content =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-sonnet-4-5","usage":{"input_tokens":100,"output_tokens":50}}}
    ;
    try createTmpFile(path, content);

    const file_size = statFileSize(path);
    const day_start_ms: i64 = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const now_ms: i64 = day_start_ms + 12 * 3600 * 1000;
    const now_s = @divFloor(now_ms, @as(i64, 1000));

    const cached = CacheResult{
        .scan = .{ .today_cost = 5.0, .block = null },
        .files = &[_]CachedFileEntry{
            .{ .path = path, .file_size = file_size, .parsed_size = file_size },
        },
        .write_time_s = now_s - 10,
        .last_full_scan_s = now_s - 100,
        .day_start_ms = day_start_ms,
    };

    const result = diffScan(alloc, cached, now_ms, now_s, day_start_ms, try tree.path("cache.bin"));
    try std.testing.expect(result != null);
    try std.testing.expectApproxEqAbs(@as(f64, 5.0), result.?.scan.today_cost, 1e-10);
}

test "diffScan file shrank returns null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    const path = try tree.path("shrunk.jsonl");
    try createTmpFile(path, "small");

    const day_start_ms: i64 = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const now_ms: i64 = day_start_ms + 12 * 3600 * 1000;
    const now_s = @divFloor(now_ms, @as(i64, 1000));

    const cached = CacheResult{
        .scan = .{ .today_cost = 5.0 },
        .files = &[_]CachedFileEntry{
            .{ .path = path, .file_size = 99999, .parsed_size = 99999 },
        },
        .write_time_s = now_s - 10,
        .last_full_scan_s = now_s - 100,
        .day_start_ms = day_start_ms,
    };

    try std.testing.expectEqual(@as(?ScanOutput, null), diffScan(alloc, cached, now_ms, now_s, day_start_ms, try tree.path("cache.bin")));
}

test "diffScan file disappeared returns null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tree = try TestTree.init(alloc);
    defer tree.deinit();

    const day_start_ms: i64 = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const now_ms: i64 = day_start_ms + 12 * 3600 * 1000;
    const now_s = @divFloor(now_ms, @as(i64, 1000));

    const cached = CacheResult{
        .scan = .{ .today_cost = 5.0 },
        .files = &[_]CachedFileEntry{
            .{ .path = try tree.path("nonexistent.jsonl"), .file_size = 100, .parsed_size = 100 },
        },
        .write_time_s = now_s - 10,
        .last_full_scan_s = now_s - 100,
        .day_start_ms = day_start_ms,
    };

    try std.testing.expectEqual(@as(?ScanOutput, null), diffScan(alloc, cached, now_ms, now_s, day_start_ms, try tree.path("cache.bin")));
}

test "planWindow carries a live window to a caller without one" {
    const now_ms: i64 = 1_700_000_000_000;
    const window = now_ms + 3600 * 1000;
    const plan = planWindow(window, null, now_ms);
    try std.testing.expectEqual(@as(?i64, window), plan.reset_ms);
    try std.testing.expect(plan.reuse_cache);
}

test "planWindow keeps the cache when the caller's reset agrees" {
    const now_ms: i64 = 1_700_000_000_000;
    const window = now_ms + 3600 * 1000;
    const plan = planWindow(window, window, now_ms);
    try std.testing.expectEqual(@as(?i64, window), plan.reset_ms);
    try std.testing.expect(plan.reuse_cache);
}

test "planWindow drops the cache when the caller's reset disagrees" {
    const now_ms: i64 = 1_700_000_000_000;
    const window = now_ms + 3600 * 1000;
    const newer = window + block_duration_ms;
    const plan = planWindow(window, newer, now_ms);
    try std.testing.expectEqual(@as(?i64, newer), plan.reset_ms);
    try std.testing.expect(!plan.reuse_cache);
}

test "planWindow drops an expired window instead of scanning by it" {
    const now_ms: i64 = 1_700_000_000_000;
    const plan = planWindow(now_ms - 1000, null, now_ms);
    try std.testing.expectEqual(@as(?i64, null), plan.reset_ms);
    try std.testing.expect(!plan.reuse_cache);
}

test "planWindow treats a window ending exactly now as over" {
    const now_ms: i64 = 1_700_000_000_000;
    const plan = planWindow(now_ms, null, now_ms);
    try std.testing.expectEqual(@as(?i64, null), plan.reset_ms);
    try std.testing.expect(!plan.reuse_cache);
}

test "an expired authoritative window cannot resurrect an older cached end or repopulate an empty cache" {
    try std.testing.expectEqual(WindowPlan{ .reset_ms = null, .reuse_cache = false }, planWindow(200, 100, 100));
    try std.testing.expectEqual(WindowPlan{ .reset_ms = null, .reuse_cache = true }, planWindow(null, 99, 100));
}

test "planWindow keeps caching while no window is recorded" {
    const now_ms: i64 = 1_700_000_000_000;
    const plan = planWindow(null, null, now_ms);
    try std.testing.expectEqual(@as(?i64, null), plan.reset_ms);
    try std.testing.expect(plan.reuse_cache);
}

test "planWindow rescans when the first authoritative reset arrives" {
    const now_ms: i64 = 1_700_000_000_000;
    const window = now_ms + 3600 * 1000;
    const plan = planWindow(null, window, now_ms);
    try std.testing.expectEqual(@as(?i64, window), plan.reset_ms);
    try std.testing.expect(!plan.reuse_cache);
}

test "diffScan file grew recalculates cost" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    const path = try tree.path("grew.jsonl");
    const old_content = "old data padding\n";
    const new_line =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":500}}}
    ;
    var full_buf: [512]u8 = undefined;
    const full_content = mem.print(&full_buf, "{s}{s}\n", .{ old_content, new_line }) catch unreachable;
    try createTmpFile(path, full_content);

    const old_size: i64 = @intCast(old_content.len);
    const day_start_ms: i64 = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const now_ms: i64 = day_start_ms + 12 * 3600 * 1000;
    const now_s = @divFloor(now_ms, @as(i64, 1000));

    const cached = CacheResult{
        .scan = .{ .today_cost = 1.0 },
        .files = &[_]CachedFileEntry{
            .{ .path = path, .file_size = old_size, .lifetime_cost = 1.0, .parsed_size = old_size, .snapshots = &.{.{ .timestamp_ms = day_start_ms, .cost = 1.0, .last_cost = 1.0 }} },
        },
        .write_time_s = now_s - 10,
        .last_full_scan_s = now_s - 100,
        .day_start_ms = day_start_ms,
    };

    const result = diffScan(alloc, cached, now_ms, now_s, day_start_ms, try tree.path("cache.bin"));
    try std.testing.expect(result != null);
    try std.testing.expectApproxEqAbs(1.0105, result.?.scan.today_cost, 1e-12);
}

test "diffScan skips appended rows without usage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    const path = try tree.path("nodiff.jsonl");
    const old_content = "some old data\n";
    const full_content = old_content ++ "not a valid jsonl line with input_tokens\n";
    try createTmpFile(path, full_content);

    const old_size: i64 = @intCast(old_content.len);
    const day_start_ms: i64 = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const now_ms: i64 = day_start_ms + 12 * 3600 * 1000;
    const now_s = @divFloor(now_ms, @as(i64, 1000));

    const cached = CacheResult{
        .scan = .{},
        .files = &[_]CachedFileEntry{
            .{ .path = path, .file_size = old_size, .parsed_size = old_size },
        },
        .write_time_s = now_s - 10,
        .last_full_scan_s = now_s - 100,
        .day_start_ms = day_start_ms,
    };

    const result = diffScan(alloc, cached, now_ms, now_s, day_start_ms, try tree.path("cache.bin"));
    try std.testing.expect(result != null);
    try std.testing.expectEqual(@as(?BlockInfo, null), result.?.scan.block);
    try std.testing.expectEqual(0, result.?.scan.today_cost);
}

test "diffScan opens a previously empty window on its first entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    const path = try tree.path("nullblock-resets.jsonl");
    const old_content = "pre-window placeholder\n";
    const new_line =
        \\{"timestamp":"2025-06-15T11:30:00Z","message":{"model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":500}}}
    ;
    var full_buf: [512]u8 = undefined;
    const full_content = mem.print(&full_buf, "{s}{s}\n", .{ old_content, new_line }) catch unreachable;
    try createTmpFile(path, full_content);

    const old_size: i64 = @intCast(old_content.len);
    const day_start_ms: i64 = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const now_ms: i64 = day_start_ms + 12 * 3600 * 1000;
    const now_s = @divFloor(now_ms, @as(i64, 1000));
    // resets_at puts the [reset-5h, reset] window straddling now_ms.
    const resets_at_ms: i64 = now_ms + 3600 * 1000;

    const cached = CacheResult{
        // block=null simulates "window just reset, no in-window usage yet at last fullScan"
        .scan = .{ .today_cost = 0.0, .block = null },
        .files = &[_]CachedFileEntry{
            .{ .path = path, .file_size = old_size, .parsed_size = old_size },
        },
        .write_time_s = now_s - 60,
        .last_full_scan_s = now_s - 60,
        .day_start_ms = day_start_ms,
        .window_end_ms = resets_at_ms,
    };

    const updated = diffScan(alloc, cached, now_ms, now_s, day_start_ms, try tree.path("cache.bin")).?;
    try std.testing.expectEqual(resets_at_ms, updated.scan.block.?.end_ms);
    try std.testing.expectApproxEqAbs(0.0105, updated.scan.block.?.cost, 1e-12);
}

test "diffScan keeps cached null block when no files changed (no false fullScan)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    const path = try tree.path("nullblock-unchanged.jsonl");
    try createTmpFile(path, "placeholder\n");

    const file_size = statFileSize(path);
    const day_start_ms: i64 = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const now_ms: i64 = day_start_ms + 12 * 3600 * 1000;
    const now_s = @divFloor(now_ms, @as(i64, 1000));
    const resets_at_ms: i64 = now_ms + 3600 * 1000;

    const cached = CacheResult{
        .scan = .{ .today_cost = 0.0, .block = null },
        .files = &[_]CachedFileEntry{
            .{ .path = path, .file_size = file_size, .parsed_size = file_size },
        },
        .write_time_s = now_s - 60,
        .last_full_scan_s = now_s - 60,
        .day_start_ms = day_start_ms,
        .window_end_ms = resets_at_ms,
    };

    const result = diffScan(alloc, cached, now_ms, now_s, day_start_ms, try tree.path("cache.bin"));
    try std.testing.expect(result != null);
    try std.testing.expectEqual(@as(?BlockInfo, null), result.?.scan.block);
}

test "diffScan replaces cached streaming placeholder instead of double counting" {
    // A streaming message's intermediate line can be counted by one scan while
    // its finalized line is only appended afterwards. The next diff scan must
    // replace the old contribution instead of adding the finalized line on
    // top (a double count that would persist until the next fullScan).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    const projects = try tree.path("projects");
    const file_path = try tree.path("projects/proj/session.jsonl");
    const cp = try tree.path("cache.bin");
    try tree.tmp.dir.createDirPath(std.testing.io, "projects/proj");

    const placeholder =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"id":"msg_001","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":100000,"output_tokens":6}},"requestId":"req_001"}
    ;
    const final =
        \\{"timestamp":"2025-06-15T10:00:05Z","message":{"id":"msg_001","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":100000,"output_tokens":751}},"requestId":"req_001"}
    ;
    const final2 =
        \\{"timestamp":"2025-06-15T10:00:09Z","message":{"id":"msg_001","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":100000,"output_tokens":2000}},"requestId":"req_001"}
    ;

    const day_start_ms: i64 = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const now_ms: i64 = day_start_ms + 12 * 3600 * 1000;
    const now_s = @divFloor(now_ms, @as(i64, 1000));
    const p = pricing.findPricing("claude-sonnet-4-5-20250929").?;

    // Scan 1 (full): only the placeholder snapshot exists yet.
    try createTmpFile(file_path, placeholder ++ "\n");
    _ = try benchFullScan(std.testing.io, alloc, projects, now_ms, day_start_ms, cp);

    // The finalized line lands after the cache was written.
    try createTmpFile(file_path, placeholder ++ "\n" ++ final ++ "\n");
    const cached = readCache(alloc, cp) orelse return error.TestUnexpectedResult;
    const result = diffScan(alloc, cached, now_ms, now_s, day_start_ms, cp) orelse
        return error.TestUnexpectedResult;
    const expected = pricing.calculateEntryCost(p, .{ .input_tokens = 100_000, .output_tokens = 751 });
    try std.testing.expectApproxEqAbs(expected, result.scan.today_cost, 1e-9);
    // The active block contains both snapshots, so its cost is replaced too.
    try std.testing.expectApproxEqAbs(expected, result.scan.block.?.cost, 1e-9);

    // A yet-newer snapshot must replace the diff-counted one, not the
    // original placeholder.
    try createTmpFile(file_path, placeholder ++ "\n" ++ final ++ "\n" ++ final2 ++ "\n");
    const cached2 = readCache(alloc, cp) orelse return error.TestUnexpectedResult;
    const result2 = diffScan(alloc, cached2, now_ms, now_s, day_start_ms, cp) orelse
        return error.TestUnexpectedResult;
    const expected2 = pricing.calculateEntryCost(p, .{ .input_tokens = 100_000, .output_tokens = 2000 });
    try std.testing.expectApproxEqAbs(expected2, result2.scan.today_cost, 1e-9);
}

test "diffScan replaces snapshot even when many messages interleave before finalization" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    const projects = try tree.path("projects");
    const file_path = try tree.path("projects/proj/session.jsonl");
    const cp = try tree.path("cache.bin");
    try tree.tmp.dir.createDirPath(std.testing.io, "projects/proj");

    var content: std.Io.Writer.Allocating = .init(alloc);
    // Placeholder snapshot of msg_x, then 17 unique fillers, then
    // the finalized snapshot of msg_x — all within the first scan.
    try content.writer.writeAll(
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"id":"msg_x","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":100000,"output_tokens":6}},"requestId":"req_x"}
        \\
    );
    for (0..17) |i| {
        try content.writer.print(
            \\{{"timestamp":"2025-06-15T10:00:{d:0>2}Z","message":{{"id":"msg_a{d}","model":"claude-sonnet-4-5-20250929","usage":{{"input_tokens":1000,"output_tokens":100}}}},"requestId":"req_a{d}"}}
            \\
        , .{ i + 1, i, i });
    }
    try content.writer.writeAll(
        \\{"timestamp":"2025-06-15T10:00:30Z","message":{"id":"msg_x","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":100000,"output_tokens":751}},"requestId":"req_x"}
        \\
    );
    try createTmpFile(file_path, content.written());

    const day_start_ms: i64 = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const now_ms: i64 = day_start_ms + 12 * 3600 * 1000;
    const now_s = @divFloor(now_ms, @as(i64, 1000));
    _ = try benchFullScan(std.testing.io, alloc, projects, now_ms, day_start_ms, cp);

    // A newer snapshot of msg_x lands after the cache was written.
    try content.writer.writeAll(
        \\{"timestamp":"2025-06-15T10:00:35Z","message":{"id":"msg_x","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":100000,"output_tokens":2000}},"requestId":"req_x"}
        \\
    );
    try createTmpFile(file_path, content.written());

    const cached = readCache(alloc, cp) orelse return error.TestUnexpectedResult;
    const result = diffScan(alloc, cached, now_ms, now_s, day_start_ms, cp) orelse
        return error.TestUnexpectedResult;

    const p = pricing.findPricing("claude-sonnet-4-5-20250929").?;
    const filler = pricing.calculateEntryCost(p, .{ .input_tokens = 1000, .output_tokens = 100 });
    const x_final = pricing.calculateEntryCost(p, .{ .input_tokens = 100_000, .output_tokens = 2000 });
    const expected = @as(f64, @floatFromInt(17)) * filler + x_final;
    try std.testing.expectApproxEqAbs(expected, result.scan.today_cost, 1e-9);
}

test "diffScan counts a replay of old history once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    const projects = try tree.path("projects");
    const file_path = try tree.path("projects/proj/session.jsonl");
    const cp = try tree.path("cache.bin");
    try tree.tmp.dir.createDirPath(std.testing.io, "projects/proj");

    const m1 =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"id":"msg_001","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":100000,"output_tokens":500}},"requestId":"req_001"}
    ;
    const m2 =
        \\{"timestamp":"2025-06-15T10:05:00Z","message":{"id":"msg_002","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":2000,"output_tokens":300}},"requestId":"req_002"}
    ;

    const day_start_ms: i64 = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const now_ms: i64 = day_start_ms + 12 * 3600 * 1000;
    const now_s = @divFloor(now_ms, @as(i64, 1000));

    try createTmpFile(file_path, m1 ++ "\n" ++ m2 ++ "\n");
    _ = try benchFullScan(std.testing.io, alloc, projects, now_ms, day_start_ms, cp);

    // Replay of m1 appended verbatim: its timestamp regresses 5 minutes below
    // the file's last counted entry.
    try createTmpFile(file_path, m1 ++ "\n" ++ m2 ++ "\n" ++ m1 ++ "\n");
    const cached = readCache(alloc, cp) orelse return error.TestUnexpectedResult;
    const diff = diffScan(alloc, cached, now_ms, now_s, day_start_ms, cp).?;
    const p = pricing.findPricing("claude-sonnet-4-5-20250929").?;
    const expected = pricing.calculateEntryCost(p, .{ .input_tokens = 100_000, .output_tokens = 500 }) +
        pricing.calculateEntryCost(p, .{ .input_tokens = 2000, .output_tokens = 300 });
    const rescanned = try benchFullScan(std.testing.io, alloc, projects, now_ms, day_start_ms, cp);
    try std.testing.expectApproxEqAbs(expected, rescanned.today_cost, 1e-9);
    try std.testing.expectApproxEqAbs(expected, diff.scan.today_cost, 1e-9);
}

// --- parseJsonlContent fast mode ---

test "a cost checkpoint is recognized wherever its type key sits" {
    const rows = [_][]const u8{
        \\{"type":"cost-state","sessionId":"s","startTime":1000,"totalCostUSD":1,"totalDuration":100}
        ,
        \\{"sessionId":"s","type":"cost-state","startTime":1000,"totalCostUSD":1,"totalDuration":100}
    };
    for (rows) |row| {
        const c = CostCheckpoint.parse(std.testing.allocator, row, "s") orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(i64, 1000), c.startTime);
    }
}

test "parseJsonlContent parses speed fast" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-opus-4-6","usage":{"input_tokens":100,"output_tokens":50,"speed":"fast"}}}
    ;
    try parseJsonlContent(alloc, line, &entries);
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);
    try std.testing.expect(entries.items[0].usage.is_fast);
}

test "parseJsonlContent opus 4.8 fast flows through entryCost at fast rates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-opus-4-8","usage":{"input_tokens":100,"output_tokens":50,"speed":"fast"}}}
    ;
    try parseJsonlContent(alloc, line, &entries);
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);
    try std.testing.expect(entries.items[0].usage.is_fast);
    // 100 * 1e-5 (fast.input) + 50 * 5e-5 (fast.output) = 0.001 + 0.0025 = 0.0035
    const cost = entryCost(entries.items[0]);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0035), cost, 1e-10);
}

test "parseJsonlContent speed non-fast is false" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-opus-4-6","usage":{"input_tokens":100,"output_tokens":50,"speed":"standard"}}}
    ;
    try parseJsonlContent(alloc, line, &entries);
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);
    try std.testing.expect(!entries.items[0].usage.is_fast);
}

test "parseJsonlContent no speed field is false" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-opus-4-6","usage":{"input_tokens":100,"output_tokens":50}}}
    ;
    try parseJsonlContent(alloc, line, &entries);
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);
    try std.testing.expect(!entries.items[0].usage.is_fast);
}

// --- identifyActiveBlock boundary conditions ---

test "identifyActiveBlock identical timestamps" {
    const now_ms: i64 = 1700000000 * 1000;
    const ts = now_ms - 60000;
    var entries = [_]Snapshot{
        .{ .timestamp_ms = ts, .cost = 1 },
        .{ .timestamp_ms = ts, .cost = 2 },
    };
    const block = identifyActiveBlock(&entries, now_ms);
    try std.testing.expect(block != null);
    // Both entries in same block, costs should be combined
    const expected = entries[0].cost + entries[1].cost;
    try std.testing.expectApproxEqAbs(expected, block.?.cost, 1e-10);
}

test "an entry exactly at the inferred block end belongs to the preceding block" {
    const base_ms: i64 = 1700000000 * 1000;
    const end_ms = time.floorToHourMs(base_ms) + block_duration_ms;
    var entries = [_]Snapshot{
        .{ .timestamp_ms = base_ms, .cost = 1 },
        .{ .timestamp_ms = end_ms, .cost = 2 },
        .{ .timestamp_ms = end_ms + 1, .cost = 3 },
    };
    const next = identifyActiveBlock(&entries, end_ms + 1) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(end_ms, next.start_ms);
    try std.testing.expectEqual(3, next.cost);
}

test "inferred block expires on a full scan" {
    try expectInferredBlockExpiry(.full);
}

test "inferred block expires on a cache hit" {
    try expectInferredBlockExpiry(.hit);
}

test "inferred block expires on a diff scan without appends" {
    try expectInferredBlockExpiry(.diff);
}

fn expectInferredBlockExpiry(path: enum { full, hit, diff }) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    try tree.tmp.dir.createDirPath(io, "projects/p");
    try createTmpFile(try tree.path("projects/p/s.jsonl"),
        \\{"timestamp":"2025-06-15T10:15:00Z","message":{"model":"claude-sonnet-4-6","usage":{"input_tokens":100000}}}
        \\
    );
    var env: std.process.Environ.Map = .init(alloc);
    try env.put("CLAUDE_CONFIG_DIR", tree.root);
    const day = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const end = day + 15 * 3600 * 1000;
    const before = end - 1000;
    const primed = if (path == .diff) before - cache_ttl_s * 1000 else before;
    if (path == .diff) _ = scanTranscripts(io, &env, alloc, primed, day, null, &.{}).?;
    const live = scanTranscripts(io, &env, alloc, before, day, null, &.{}).?.scan;
    try std.testing.expectApproxEqAbs(0.30, live.today_cost, 1e-12);
    const block = live.block orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(end, block.end_ms);
    try std.testing.expectApproxEqAbs(0.30, block.cost, 1e-12);
    try std.testing.expect(block.burn_rate_per_hr > 0);

    if (path == .full) try tree.tmp.dir.deleteFile(io, cache_name);
    const expired = scanTranscripts(io, &env, alloc, end, day, null, &.{}).?.scan;
    try std.testing.expectEqual(live.today_cost, expired.today_cost);
    try std.testing.expectEqual(@as(?BlockInfo, null), expired.block);

    const cache = readCache(alloc, try tree.path(cache_name)).?;
    try std.testing.expectEqual(@divFloor(if (path == .hit) before else end, 1000), cache.write_time_s);
    try std.testing.expectEqual(@divFloor(if (path == .full) end else primed, 1000), cache.last_full_scan_s);
}

test "identifyActiveBlock reverse order input sorted correctly" {
    const now_ms: i64 = 1700000000 * 1000;
    var entries = [_]Snapshot{
        .{ .timestamp_ms = now_ms - 30000, .cost = 2 },
        .{ .timestamp_ms = now_ms - 60000, .cost = 1 },
    };
    const block = identifyActiveBlock(&entries, now_ms);
    try std.testing.expect(block != null);
    // After sort, first entry timestamp should be the earlier one
    try std.testing.expect(entries[0].timestamp_ms < entries[1].timestamp_ms);
}

test "identifyActiveBlock now_ms before entries clamps elapsed" {
    const entry_ms: i64 = 1700000000 * 1000;
    const now_ms: i64 = entry_ms - 120000; // now is before entries
    var entries = [_]Snapshot{
        .{ .timestamp_ms = entry_ms, .cost = 1 },
    };
    const block = identifyActiveBlock(&entries, now_ms);
    try std.testing.expect(block != null);
    // elapsed clamped to 60000 → burn_rate = cost / 1min * 60
    try std.testing.expect(block.?.burn_rate_per_hr > 0);
}

test "identifyActiveBlock multiple gaps picks last block" {
    const base_ms: i64 = 1700000000 * 1000;
    const gap = block_duration_ms + 1000;
    var entries = [_]Snapshot{
        .{ .timestamp_ms = base_ms, .cost = 1 },
        .{ .timestamp_ms = base_ms + gap, .cost = 2 },
        .{ .timestamp_ms = base_ms + 2 * gap, .cost = 3 },
    };
    const now_ms = base_ms + 2 * gap + 60000;
    const block = identifyActiveBlock(&entries, now_ms);
    try std.testing.expect(block != null);
    // Only the last entry should be in the block
    const expected = @as(f64, 3);
    try std.testing.expectApproxEqAbs(expected, block.?.cost, 1e-10);
}

// --- computeBlockFromWindow boundary conditions ---

test "computeBlockFromWindow entry exactly at window_start" {
    const window_start: i64 = 1700000000 * 1000;
    const window_end: i64 = window_start + block_duration_ms;
    const now_ms: i64 = window_start + 2 * 3600 * 1000;

    var entries = [_]Snapshot{
        .{ .timestamp_ms = window_start, .cost = 1 },
    };
    const block = computeBlockFromWindow(&entries, window_start, window_end, now_ms);
    try std.testing.expect(block != null);
    try std.testing.expect(block.?.cost > 0);
}

test "computeBlockFromWindow entry exactly at window_end" {
    const window_start: i64 = 1700000000 * 1000;
    const window_end: i64 = window_start + block_duration_ms;
    const now_ms: i64 = window_end + 60000;

    var entries = [_]Snapshot{
        .{ .timestamp_ms = window_end, .cost = 1 },
    };
    const block = computeBlockFromWindow(&entries, window_start, window_end, now_ms);
    try std.testing.expect(block != null);
    try std.testing.expect(block.?.cost > 0);
}

test "computeBlockFromWindow now_ms before window clamps elapsed" {
    const window_start: i64 = 1700000000 * 1000;
    const window_end: i64 = window_start + block_duration_ms;
    const now_ms: i64 = window_start - 60000; // before window

    var entries = [_]Snapshot{
        .{ .timestamp_ms = window_start + 1000, .cost = 1 },
    };
    const block = computeBlockFromWindow(&entries, window_start, window_end, now_ms);
    try std.testing.expect(block != null);
    // elapsed clamped to 60000 → burn_rate = cost / 1min * 60
    try std.testing.expect(block.?.burn_rate_per_hr > 0);
}

// --- computeBlock boundary conditions ---

test "computeBlock resets_at_ms with no entries in window" {
    const now_ms: i64 = (time.daysFromCivil(2025, 6, 15) * 86400 + 12 * 3600) * 1000;
    const resets_at_ms: i64 = now_ms + 3 * 3600 * 1000;
    // Entry is far before the window
    var entries = [_]Snapshot{
        .{ .timestamp_ms = resets_at_ms - 2 * block_duration_ms, .cost = 1 },
    };
    try std.testing.expectEqual(@as(?BlockInfo, null), computeBlock(&entries, now_ms, resets_at_ms));
}

test "fullScan today cost counts entries from the day start on and prices unknown models at zero" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    const projects = try tree.path("projects");
    try tree.tmp.dir.createDirPath(std.testing.io, "projects/proj");

    // Day starts 2025-06-15T00:00Z; now is noon. One entry 30h ago (yesterday),
    // one exactly at the day boundary, one 2h ago, one unpriced model.
    const day_start_ms: i64 = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const now_ms: i64 = day_start_ms + 12 * 3600 * 1000;
    const content =
        \\{"timestamp":"2025-06-14T06:00:00Z","message":{"model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":5000,"output_tokens":2000}}}
        \\{"timestamp":"2025-06-15T00:00:00Z","message":{"model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":500}}}
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":500}}}
        \\{"timestamp":"2025-06-15T11:00:00Z","message":{"model":"unknown-xyz","usage":{"input_tokens":1000,"output_tokens":500}}}
        \\
    ;
    try createTmpFile(try tree.path("projects/proj/session.jsonl"), content);

    const result = try benchFullScan(std.testing.io, alloc, projects, now_ms, day_start_ms, try tree.path("cache.bin"));
    const p = pricing.findPricing("claude-sonnet-4-5-20250929").?;
    const one = pricing.calculateEntryCost(p, .{ .input_tokens = 1000, .output_tokens = 500 });
    try std.testing.expectApproxEqAbs(2 * one, result.today_cost, 1e-10);
}

test "cost display keeps readable transcripts without caching an incomplete scan" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    for ([_]?i64{ null, 1, cache_ttl_s + 1 }) |cache_age_s| {
        try expectPartialScanWhenUnreadable(cache_age_s, false);
        try expectPartialScanWhenUnreadable(cache_age_s, true);
    }
}

fn expectPartialScanWhenUnreadable(cache_age_s: ?i64, hide_directory: bool) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tree = try TestTree.init(a);
    defer tree.deinit();
    try tree.tmp.dir.createDirPath(io, "projects/proj");
    try tree.tmp.dir.createDirPath(io, "projects/proj/hidden/nested");
    const usage =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":500}}}
        \\
    ;
    try createTmpFile(try tree.path("projects/proj/visible.jsonl"), usage);
    const hidden_log = "projects/proj/hidden/nested/log.jsonl";
    try createTmpFile(try tree.path(hidden_log), usage);

    const day = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const now = day + 12 * 3600 * 1000;
    var env: std.process.Environ.Map = .init(a);
    try env.put("CLAUDE_CONFIG_DIR", tree.root);
    const cached_bytes = if (cache_age_s) |age| blk: {
        const baseline = scanTranscripts(io, &env, a, now - age * 1000, day, null, &.{}) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 2), baseline.files.len);
        break :blk try tree.tmp.dir.readFileAlloc(io, cache_name, a, .limited(cache_max_bytes));
    } else null;

    const denied_path = if (hide_directory) "projects/proj/hidden" else hidden_log;
    const hidden = try tree.tmp.dir.openFile(io, denied_path, .{});
    defer hidden.close(io);
    const permissions = (try hidden.stat(io)).permissions;
    try hidden.setPermissions(io, .fromMode(if (hide_directory) 0o111 else 0));
    defer hidden.setPermissions(io, permissions) catch {};
    if (tree.tmp.dir.access(io, denied_path, .{ .read = true })) {
        return error.SkipZigTest;
    } else |err| try std.testing.expectEqual(error.AccessDenied, err);

    const result = scanTranscripts(io, &env, a, now, day, null, &.{}) orelse return error.TestUnexpectedResult;
    try std.testing.expect(!result.complete);
    const p = pricing.findPricing("claude-sonnet-4-5-20250929").?;
    const cost = pricing.calculateEntryCost(p, .{ .input_tokens = 1000, .output_tokens = 500 });
    try std.testing.expectApproxEqAbs(cost, result.scan.today_cost, 1e-12);
    try std.testing.expectApproxEqAbs(cost, result.scan.block.?.cost, 1e-12);
    if (cached_bytes) |before| {
        const after = try tree.tmp.dir.readFileAlloc(io, cache_name, a, .limited(cache_max_bytes));
        try std.testing.expectEqualSlices(u8, before, after);
    } else {
        try std.testing.expectError(error.FileNotFound, tree.tmp.dir.access(io, cache_name, .{}));
    }
}

test "fullScan lifetime_cost spans past days and dedups within the file only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    const projects = try tree.path("projects");
    const a_path = try tree.path("projects/proj/a.jsonl");
    const b_path = try tree.path("projects/proj/b.jsonl");
    const cp = try tree.path("cache.bin");
    try tree.tmp.dir.createDirPath(std.testing.io, "projects/proj");

    const yesterday =
        \\{"timestamp":"2025-06-14T10:00:00Z","message":{"id":"msg_1","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":100}},"requestId":"req_1"}
    ;
    const shared =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"id":"msg_2","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":2000,"output_tokens":200}},"requestId":"req_2"}
    ;
    const own_b =
        \\{"timestamp":"2025-06-15T11:00:00Z","message":{"id":"msg_3","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":3000,"output_tokens":300}},"requestId":"req_3"}
    ;
    try createTmpFile(a_path, yesterday ++ "\n" ++ shared ++ "\n");
    try createTmpFile(b_path, shared ++ "\n" ++ own_b ++ "\n");

    const day_start_ms: i64 = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const now_ms: i64 = day_start_ms + 12 * 3600 * 1000;
    const result = try benchFullScan(std.testing.io, alloc, projects, now_ms, day_start_ms, cp);

    const p = pricing.findPricing("claude-sonnet-4-5-20250929").?;
    const c1 = pricing.calculateEntryCost(p, .{ .input_tokens = 1000, .output_tokens = 100 });
    const c2 = pricing.calculateEntryCost(p, .{ .input_tokens = 2000, .output_tokens = 200 });
    const c3 = pricing.calculateEntryCost(p, .{ .input_tokens = 3000, .output_tokens = 300 });
    // today still dedups across files.
    try std.testing.expectApproxEqAbs(c2 + c3, result.today_cost, 1e-12);

    const cached = readCache(alloc, cp) orelse return error.TestUnexpectedResult;
    const a = findCachedFile(cached.files, a_path) orelse return error.TestUnexpectedResult;
    const b = findCachedFile(cached.files, b_path) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(c1 + c2, a.lifetime_cost, 1e-12);
    try std.testing.expectApproxEqAbs(c2 + c3, b.lifetime_cost, 1e-12);
    // Whichever file the scan reached first, the direct parse agrees.
    try std.testing.expectApproxEqAbs(a.lifetime_cost, parseFileCostSince(std.testing.io, alloc, a_path, 0).?.cost, 1e-12);
    try std.testing.expectApproxEqAbs(b.lifetime_cost, parseFileCostSince(std.testing.io, alloc, b_path, 0).?.cost, 1e-12);
}

test "diffScan lifetime_cost replaces a streaming snapshot and keeps past days" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    const projects = try tree.path("projects");
    const file_path = try tree.path("projects/proj/session.jsonl");
    const cp = try tree.path("cache.bin");
    try tree.tmp.dir.createDirPath(std.testing.io, "projects/proj");

    const yesterday =
        \\{"timestamp":"2025-06-14T10:00:00Z","message":{"id":"msg_0","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":100}},"requestId":"req_0"}
    ;
    const placeholder =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"id":"msg_1","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":100000,"output_tokens":6}},"requestId":"req_1"}
    ;
    const final =
        \\{"timestamp":"2025-06-15T10:00:05Z","message":{"id":"msg_1","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":100000,"output_tokens":751}},"requestId":"req_1"}
    ;

    const day_start_ms: i64 = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const now_ms: i64 = day_start_ms + 12 * 3600 * 1000;
    const now_s = @divFloor(now_ms, @as(i64, 1000));

    try createTmpFile(file_path, yesterday ++ "\n" ++ placeholder ++ "\n");
    _ = try benchFullScan(std.testing.io, alloc, projects, now_ms, day_start_ms, cp);
    try createTmpFile(file_path, yesterday ++ "\n" ++ placeholder ++ "\n" ++ final ++ "\n");
    const cached = readCache(alloc, cp) orelse return error.TestUnexpectedResult;
    const result = diffScan(alloc, cached, now_ms, now_s, day_start_ms, cp) orelse
        return error.TestUnexpectedResult;

    const p = pricing.findPricing("claude-sonnet-4-5-20250929").?;
    const expected = pricing.calculateEntryCost(p, .{ .input_tokens = 1000, .output_tokens = 100 }) +
        pricing.calculateEntryCost(p, .{ .input_tokens = 100_000, .output_tokens = 751 });
    const entry = findCachedFile(result.files, file_path) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(expected, entry.lifetime_cost, 1e-9);
    try std.testing.expectApproxEqAbs(expected, parseFileCostSince(std.testing.io, alloc, file_path, 0).?.cost, 1e-9);
}

test "an appended copy of another file's request counts once beyond the cached tail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    try tree.tmp.dir.createDirPath(io, "projects/p");
    const source = try tree.path("projects/p/source.jsonl");
    const target = try tree.path("projects/p/target.jsonl");
    const shared =
        \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"req","message":{"id":"shared","model":"claude-sonnet-4-6","usage":{"input_tokens":100000}}}
    ;
    var history: Io.Writer.Allocating = .init(alloc);
    try history.writer.writeAll(shared ++ "\n");
    for (0..16) |i| {
        try history.writer.print(
            \\{{"timestamp":"2025-06-15T10:00:01Z","requestId":"req","message":{{"id":"other{d}","model":"claude-sonnet-4-6","usage":{{"input_tokens":1000}}}}}}
            \\
        , .{i});
    }
    try createTmpFile(source, history.written());
    try createTmpFile(target, "");

    var env: std.process.Environ.Map = .init(alloc);
    try env.put("CLAUDE_CONFIG_DIR", tree.root);
    const day_start = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const now_ms = day_start + 12 * 3600 * 1000;
    const original = scanTranscripts(io, &env, alloc, now_ms, day_start, null, &.{}).?;
    try createTmpFile(target, shared ++ "\n");
    const fresh = [_]FileInfo{.{ .path = target, .size = statFileSize(target) }};
    const updated = scanTranscripts(io, &env, alloc, now_ms + 1000, day_start, null, &fresh).?;
    const full = try benchFullScan(io, alloc, try tree.path("projects"), now_ms + 1000, day_start, try tree.path("check.bin"));
    try std.testing.expectApproxEqAbs(original.scan.today_cost, full.today_cost, 1e-12);
    try std.testing.expectApproxEqAbs(full.today_cost, updated.scan.today_cost, 1e-12);
    try std.testing.expectApproxEqAbs(full.block.?.cost, updated.scan.block.?.cost, 1e-12);
    try std.testing.expectApproxEqAbs(0.30, findCachedFile(updated.files, target).?.lifetime_cost, 1e-12);
}

test "an older replay preserves the global snapshot across midnight and updates the session cost" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    try tree.tmp.dir.createDirPath(io, "projects/p");
    const a = try tree.path("projects/p/a.jsonl");
    const b = try tree.path("projects/p/b.jsonl");
    const projects = try tree.path("projects");
    const cp = try tree.path(cache_name);
    const before =
        \\{"timestamp":"2025-06-14T23:59:00Z","requestId":"r","message":{"id":"m","model":"claude-sonnet-4-6","usage":{"input_tokens":100000}}}
    ;
    const after =
        \\{"timestamp":"2025-06-15T00:00:00Z","requestId":"r","message":{"id":"m","model":"claude-sonnet-4-6","usage":{"input_tokens":10000}}}
    ;
    const day = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const now = day + 60000;
    const now_s = @divFloor(now, 1000);
    g_io = io;
    try createTmpFile(a, before ++ "\n");
    try createTmpFile(b, "");
    const first = try fullScan(alloc, projects, now, now_s, day, day + block_duration_ms, cp, null);
    try std.testing.expectEqual(0, first.scan.today_cost);
    try std.testing.expectEqual(null, first.scan.block);

    try createTmpFile(b, after ++ "\n");
    const first_diff = diffScan(alloc, readCache(alloc, cp).?, now, now_s, day, cp).?;
    try std.testing.expectApproxEqAbs(0.03, first_diff.scan.today_cost, 1e-12);
    try createTmpFile(b, after ++ "\n" ++ before ++ "\n");
    const diff = diffScan(alloc, readCache(alloc, cp).?, now, now_s, day, cp).?;
    const full = try fullScan(alloc, projects, now, now_s, day, day + block_duration_ms, cp, null);
    for ([_]ScanOutput{ diff, full }) |result| {
        try std.testing.expectApproxEqAbs(0.03, result.scan.today_cost, 1e-12);
        try std.testing.expectApproxEqAbs(0.03, result.scan.block.?.cost, 1e-12);
        try std.testing.expectApproxEqAbs(0.30, findCachedFile(result.files, b).?.lifetime_cost, 1e-12);
        try std.testing.expectApproxEqAbs(0.30, findCachedFile(result.files, b).?.costSince(day - 60000).?, 1e-12);
    }
    try std.testing.expectApproxEqAbs(0.30, parseFileCostSince(io, alloc, b, 0).?.cost, 1e-12);
    try std.testing.expectApproxEqAbs(0.30, parseFileCostSince(io, alloc, b, day - 60000).?.cost, 1e-12);
}

test "large indexes stay incremental and an omitted index is rebuilt without rediscovery" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    try tree.tmp.dir.createDirPath(io, "projects/p");
    const path = try tree.path("projects/p/log.jsonl");
    const cp = try tree.path(cache_name);
    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-sonnet-4-6","usage":{"input_tokens":1000}}}
    ++ "\n";
    const count = 32769;
    const data = try alloc.alloc(u8, count * line.len);
    for (0..count) |i| @memcpy(data[i * line.len ..][0..line.len], line);
    try createTmpFile(path, data);
    const day = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const now = day + 12 * 3600 * 1000;
    var env: std.process.Environ.Map = .init(alloc);
    try env.put("CLAUDE_CONFIG_DIR", tree.root);
    const initial = scanTranscripts(io, &env, alloc, now, day, null, &.{}).?;
    const cached = readCache(alloc, cp).?;
    try std.testing.expectEqual(count, cached.files[0].snapshots.?.len);
    try std.testing.expect(statFileSize(cp) < cache_max_bytes);
    const hit = scanTranscripts(io, &env, alloc, now + 1000, day, null, &.{}).?;
    try std.testing.expectEqual(initial.scan.today_cost, hit.scan.today_cost);
    try std.testing.expectEqual(cached.write_time_s, readCache(alloc, cp).?.write_time_s);

    const partial = try alloc.dupe(CachedFileEntry, cached.files);
    partial[0].snapshots = null;
    try std.testing.expect(writeCache(cached.scan, partial, cached.write_time_s, cached.last_full_scan_s, day, null, cp));

    var file = try Io.Dir.openFileAbsolute(io, path, .{ .mode = .write_only });
    defer file.close(io);
    try file.writePositionalAll(io, line, data.len);
    const fresh = [_]FileInfo{.{ .path = path, .size = statFileSize(path) }};
    const grown = scanTranscripts(io, &env, alloc, now + 2000, day, null, &fresh).?;
    try std.testing.expectApproxEqAbs(0.003 * @as(f64, @floatFromInt(count + 1)), grown.scan.today_cost, 1e-9);
    try std.testing.expectEqual(cached.last_full_scan_s, readCache(alloc, cp).?.last_full_scan_s);
}

test "an oversized file leaves cache space for smaller indexes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const too_many = try a.alloc(Snapshot, cache_max_bytes / @sizeOf(Snapshot));
    const files = [_]CachedFileEntry{
        .{ .path = "large", .file_size = 100, .parsed_size = 100, .snapshots = too_many },
        .{ .path = "small", .file_size = 10, .parsed_size = 10, .snapshots = &.{.{ .cost = 1, .timestamp_ms = 1 }} },
    };
    var w: Io.Writer.Allocating = .init(a);
    try serializeCacheBytes(&w.writer, .{}, &files, 5, 5, 1, null);
    const back = parseCacheBytes(a, w.written()).?;
    try std.testing.expect(back.files[0].snapshots == null);
    try std.testing.expectEqual(@as(usize, 1), back.files[1].snapshots.?.len);
}

test "cross-file snapshots prefer the latest timestamp then cost in either file order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    try tree.tmp.dir.createDirPath(io, "projects/p");
    const projects = try tree.path("projects");
    const a = try tree.path("projects/p/a.jsonl");
    const b = try tree.path("projects/p/b.jsonl");
    const cp = try tree.path(cache_name);
    const day = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const now = day + 12 * 3600 * 1000;
    const expensive =
        \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"r","message":{"id":"m","model":"claude-sonnet-4-6","usage":{"input_tokens":100000}}}
    ;
    const later =
        \\{"timestamp":"2025-06-15T10:01:00Z","requestId":"r","message":{"id":"m","model":"claude-sonnet-4-6","usage":{"input_tokens":10000}}}
    ;
    const tied =
        \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"r","message":{"id":"m","model":"claude-sonnet-4-6","usage":{"input_tokens":10000}}}
    ;
    for ([_][]const u8{ later, tied }, [_]f64{ 0.03, 0.30 }) |cheap, expected| {
        for ([_]bool{ false, true }) |swap| {
            try createTmpFile(if (swap) b else a, expensive ++ "\n");
            try createTmpFile(if (swap) a else b, cheap);
            const result = try benchFullScan(io, alloc, projects, now, day, cp);
            try std.testing.expectApproxEqAbs(expected, result.today_cost, 1e-12);
            try std.testing.expectApproxEqAbs(expected, result.block.?.cost, 1e-12);
            const files = readCache(alloc, cp).?.files;
            try std.testing.expectApproxEqAbs(0.30, findCachedFile(files, if (swap) b else a).?.lifetime_cost, 1e-12);
            try std.testing.expectApproxEqAbs(0.03, findCachedFile(files, if (swap) a else b).?.lifetime_cost, 1e-12);
        }
    }
}

test "diffScan replaces a streaming snapshot first counted as a cross-file duplicate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    const projects = try tree.path("projects");
    const a_path = try tree.path("projects/proj/a.jsonl");
    const b_path = try tree.path("projects/proj/b.jsonl");
    const cp = try tree.path("cache.bin");
    try tree.tmp.dir.createDirPath(std.testing.io, "projects/proj");

    const placeholder =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"id":"msg_1","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":100000,"output_tokens":6}},"requestId":"req_1"}
    ;
    const final =
        \\{"timestamp":"2025-06-15T10:00:05Z","message":{"id":"msg_1","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":100000,"output_tokens":751}},"requestId":"req_1"}
    ;
    try createTmpFile(a_path, placeholder ++ "\n");
    try createTmpFile(b_path, placeholder ++ "\n");

    const day_start_ms: i64 = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const now_ms: i64 = day_start_ms + 12 * 3600 * 1000;
    const now_s = @divFloor(now_ms, @as(i64, 1000));
    _ = try benchFullScan(std.testing.io, alloc, projects, now_ms, day_start_ms, cp);

    const cached = readCache(alloc, cp) orelse return error.TestUnexpectedResult;
    try createTmpFile(b_path, placeholder ++ "\n" ++ final ++ "\n");

    const result = diffScan(alloc, cached, now_ms, now_s, day_start_ms, cp) orelse
        return error.TestUnexpectedResult;
    const p = pricing.findPricing("claude-sonnet-4-5-20250929").?;
    const expected = pricing.calculateEntryCost(p, .{ .input_tokens = 100_000, .output_tokens = 751 });
    const entry = findCachedFile(result.files, b_path) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(expected, entry.lifetime_cost, 1e-9);
    try std.testing.expectApproxEqAbs(parseFileCostSince(std.testing.io, alloc, b_path, 0).?.cost, entry.lifetime_cost, 1e-9);
    const full = try benchFullScan(std.testing.io, alloc, projects, now_ms, day_start_ms, cp);
    try std.testing.expectApproxEqAbs(full.today_cost, result.scan.today_cost, 1e-9);
    try std.testing.expectApproxEqAbs(full.block.?.cost, result.scan.block.?.cost, 1e-9);
    try std.testing.expectApproxEqAbs(expected, result.scan.today_cost, 1e-9);
}

test "scanTranscripts rescans within the TTL when a fresh file grew" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    const file_path = try tree.path("projects/proj/session.jsonl");
    try tree.tmp.dir.createDirPath(std.testing.io, "projects/proj");

    const first =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"id":"msg_1","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":100}},"requestId":"req_1"}
    ;
    const second =
        \\{"timestamp":"2025-06-15T10:01:00Z","message":{"id":"msg_2","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":100}},"requestId":"req_2"}
    ;
    try createTmpFile(file_path, first ++ "\n");

    var env: std.process.Environ.Map = .init(alloc);
    try env.put("CLAUDE_CONFIG_DIR", tree.root);
    const day_start_ms: i64 = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const now_ms: i64 = day_start_ms + 12 * 3600 * 1000;
    const one = (scanTranscripts(std.testing.io, &env, alloc, now_ms, day_start_ms, null, &.{}) orelse
        return error.TestUnexpectedResult).scan.today_cost;

    try createTmpFile(file_path, first ++ "\n" ++ second ++ "\n");
    const fresh = [_]FileInfo{.{ .path = file_path, .size = statFileSize(file_path) }};
    // Same second: the TTL alone would return the cached single entry.
    const stale = scanTranscripts(std.testing.io, &env, alloc, now_ms, day_start_ms, null, &.{}) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(one, stale.scan.today_cost, 1e-12);
    const rescanned = scanTranscripts(std.testing.io, &env, alloc, now_ms, day_start_ms, null, &fresh) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(2 * one, rescanned.scan.today_cost, 1e-12);
}

const reuse_row =
    \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-sonnet-4-6","usage":{"input_tokens":100000}}}
++ "\n";
const repriced_row =
    \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-sonnet-4-6","usage":{"input_tokens":120000}}}
++ "\n";

/// A full scan that counts every day's rows and may reuse `known`.
fn scanKnown(alloc: mem.Allocator, tree: TestTree, now_ms: i64, known: []const CachedFileEntry) !ScanOutput {
    return prepareFull(alloc, try tree.path("projects"), now_ms, @divFloor(now_ms, 1000), 0, null, .{ .path = try tree.path(cache_name) }, null, known);
}

test "a full scan rereads a same-size rewrite that kept its modification time" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    try tree.tmp.dir.createDirPath(io, "projects/p");
    const path = try tree.path("projects/p/s.jsonl");

    try createTmpFile(path, reuse_row);
    const written = try Io.Dir.cwd().statFile(io, path, .{});
    const now = written.ctime.toMilliseconds() + 1000;
    const first = try scanKnown(alloc, tree, now, &.{});
    try std.testing.expectApproxEqAbs(0.30, first.scan.today_cost, 1e-12);

    var rewritten = written;
    // A coarse clock shows the rewrite only from its next tick on.
    while (rewritten.ctime.nanoseconds == written.ctime.nanoseconds) {
        try createTmpFile(path, repriced_row);
        const f = try Io.Dir.openFileAbsolute(io, path, .{});
        defer f.close(io);
        try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = written.mtime } });
        rewritten = try f.stat(io);
    }
    try std.testing.expectEqual(written.size, rewritten.size);
    try std.testing.expectEqual(written.mtime, rewritten.mtime);
    const second = try scanKnown(alloc, tree, now, first.files);
    try std.testing.expectApproxEqAbs(0.36, second.scan.today_cost, 1e-12);
}

test "a full scan rereads a file that a diff read only the tail of" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    try tree.tmp.dir.createDirPath(io, "projects/p");
    const path = try tree.path("projects/p/s.jsonl");

    try createTmpFile(path, repriced_row ++ reuse_row);
    const ctime = (try Io.Dir.cwd().statFile(io, path, .{})).ctime;
    const now = ctime.toMilliseconds() + 1000;
    const now_s = @divFloor(now, 1000);
    // The cached row predates a rewrite that left the same change time.
    const cached = CacheResult{
        .scan = .{ .today_cost = 0.30 },
        .files = &.{.{ .path = path, .file_size = reuse_row.len, .ctime_ns = @intCast(ctime.nanoseconds), .lifetime_cost = 0.30, .parsed_size = reuse_row.len, .snapshots = &.{.{ .timestamp_ms = 1, .cost = 0.30, .last_cost = 0.30 }} }},
        .write_time_s = now_s,
        .last_full_scan_s = now_s,
        .day_start_ms = 0,
    };
    const diffed = diffScan(alloc, cached, now, now_s, 0, try tree.path(cache_name)) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(0.60, diffed.scan.today_cost, 1e-12);
    const full = try scanKnown(alloc, tree, now, diffed.files);
    try std.testing.expectApproxEqAbs(0.66, full.scan.today_cost, 1e-12);
    // A filesystem without change times reports zero, which must not match either.
    try std.testing.expectEqual(null, reuseIndex(diffed.files, .{ .path = path, .size = diffed.files[0].file_size }));
}

test "a full scan keeps only an index that settled before the previous scan's second" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    try tree.tmp.dir.createDirPath(io, "projects/p");
    const path = try tree.path("projects/p/s.jsonl");

    try createTmpFile(path, reuse_row);
    const changed = (try Io.Dir.cwd().statFile(io, path, .{})).ctime.toMilliseconds();
    for ([_]i64{ 0, 1000 }, [_]f64{ 0.30, 5 }) |elapsed, expected| {
        const first = try scanKnown(alloc, tree, changed + elapsed, &.{});
        // A cost the log cannot produce shows whether its cached rows were used.
        const known = try alloc.dupe(CachedFileEntry, first.files);
        known[0].snapshots = &.{.{ .timestamp_ms = 1, .cost = 5, .last_cost = 5 }};
        const next = try scanKnown(alloc, tree, changed + 2000, known);
        try std.testing.expectApproxEqAbs(expected, next.scan.today_cost, 1e-12);
    }
}

test "a full scan drops the index of a file it can no longer read" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    try tree.tmp.dir.createDirPath(io, "projects/p");
    const path = try tree.path("projects/p/s.jsonl");

    try createTmpFile(path, reuse_row);
    const f = try Io.Dir.openFileAbsolute(io, path, .{});
    defer f.close(io);
    const permissions = (try f.stat(io)).permissions;
    try f.setPermissions(io, .fromMode(0));
    defer f.setPermissions(io, permissions) catch {};
    if (Io.Dir.cwd().access(io, path, .{ .read = true })) {
        return error.SkipZigTest;
    } else |err| try std.testing.expectEqual(error.AccessDenied, err);

    // Taken after `chmod` so that the change time alone cannot reveal it.
    const ctime = (try f.stat(io)).ctime;
    const known = [_]CachedFileEntry{.{ .path = path, .file_size = reuse_row.len, .ctime_ns = @intCast(ctime.nanoseconds), .parsed_size = reuse_row.len, .snapshots = &.{.{ .timestamp_ms = 1, .cost = 5, .last_cost = 5 }} }};
    const result = try scanKnown(alloc, tree, ctime.toMilliseconds() + 1000, &known);
    try std.testing.expect(!result.complete);
    try std.testing.expectEqual(0, result.files.len);
}

test "scanTranscripts picks up a new session file before either cache TTL expires" {
    try expectNewFileDiscovered(1);
}

test "scanTranscripts picks up a new session file after the result TTL expires" {
    try expectNewFileDiscovered(cache_ttl_s + 1);
}

test "session files outside scan scope do not invalidate an empty cache" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    try tree.tmp.dir.createDirPath(io, "projects/p");
    try tree.tmp.dir.createDirPath(io, "projects-other/p");
    const old = try tree.path("projects/p/old.jsonl");
    const outside = try tree.path("projects-other/p/log.jsonl");
    try createTmpFile(outside, "");
    var f = try Io.Dir.createFileAbsolute(io, old, .{});
    defer f.close(io);
    try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = .zero } });
    try tree.tmp.dir.symLink(io, outside, "projects/p/link.jsonl", .{});
    try tree.tmp.dir.symLink(io, "../projects-other/p", "projects/link", .{ .is_directory = true });
    const fresh = [_]FileInfo{
        .{ .path = old, .size = 0 },
        .{ .path = outside, .size = 0 },
        .{ .path = try tree.path("projects/p/link.jsonl"), .size = 0 },
        .{ .path = try tree.path("projects/link/log.jsonl"), .size = 0 },
    };
    var env: std.process.Environ.Map = .init(alloc);
    try env.put("CLAUDE_CONFIG_DIR", tree.root);
    const now = Io.Clock.real.now(io).toMilliseconds();
    const initial = scanTranscripts(io, &env, alloc, now, 0, null, &.{}).?;
    try std.testing.expectEqual(0, initial.files.len);
    const hit = scanTranscripts(io, &env, alloc, now + 1000, 0, null, &fresh).?;
    try std.testing.expectEqual(0, hit.files.len);
    try std.testing.expectEqual(@divFloor(now, 1000), readCache(alloc, try tree.path(cache_name)).?.write_time_s);
}

fn expectNewFileDiscovered(elapsed_s: i64) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    try tree.tmp.dir.createDirPath(io, "projects/p");
    const session = try tree.path("projects/p/s.jsonl");
    const agent = try tree.path("projects/p/s/subagents/a.jsonl");
    const cp = try tree.path(cache_name);
    var env: std.process.Environ.Map = .init(alloc);
    try env.put("CLAUDE_CONFIG_DIR", tree.root);
    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-sonnet-4-6","usage":{"input_tokens":100000}}}
    ++ "\n";
    const day = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const start = day + 12 * 3600 * 1000;
    const now = start + elapsed_s * 1000;
    try createTmpFile(session, line);
    const first = scanTranscripts(io, &env, alloc, start, day, null, &.{}).?;
    try std.testing.expectApproxEqAbs(0.30, first.scan.today_cost, 1e-12);

    const session_grew = elapsed_s > cache_ttl_s;
    if (session_grew) try createTmpFile(session, line ++ line);
    try tree.tmp.dir.createDirPath(io, "projects/p/s/subagents");
    try createTmpFile(agent, line);
    const fresh = [_]FileInfo{
        .{ .path = session, .size = statFileSize(session) },
        .{ .path = agent, .size = statFileSize(agent) },
    };
    const updated = scanTranscripts(io, &env, alloc, now, day, null, &fresh).?;
    const expected: f64 = if (session_grew) 0.90 else 0.60;
    try std.testing.expectApproxEqAbs(expected, updated.scan.today_cost, 1e-12);
    try std.testing.expectApproxEqAbs(expected, updated.scan.block.?.cost, 1e-12);
    try std.testing.expectApproxEqAbs(0.30, findCachedFile(updated.files, agent).?.lifetime_cost, 1e-12);

    _ = scanTranscripts(io, &env, alloc, now + 1000, day, null, &fresh).?;
    try std.testing.expectEqual(@divFloor(now, 1000), readCache(alloc, cp).?.write_time_s);
}

test "resume a partial JSONL line first seen by fullScan" {
    try expectPartialLineResumed(.full);
}

test "resume a partial JSONL line first seen by diffScan" {
    try expectPartialLineResumed(.diff);
}

fn expectPartialLineResumed(first_scan: enum { full, diff }) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    try tree.tmp.dir.createDirPath(io, "projects/proj");
    const projects = try tree.path("projects");
    const path = try tree.path("projects/proj/session.jsonl");
    const cp = try tree.path(cache_name);
    var f = try Io.Dir.createFileAbsolute(io, path, .{});
    defer f.close(io);

    const day_start_ms = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const now_ms = day_start_ms + 12 * 3600 * 1000;
    const full_scan_ms = if (first_scan == .diff) now_ms - 1000 else now_ms;
    var env: std.process.Environ.Map = .init(alloc);
    try env.put("CLAUDE_CONFIG_DIR", tree.root);
    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-sonnet-4-6","usage":{"input_tokens":100000}}}
    ;
    try f.writeStreamingAll(io, line ++ "\n");
    if (first_scan == .diff) {
        _ = try benchFullScan(io, alloc, projects, full_scan_ms, day_start_ms, cp);
    }
    const cut = line.len / 2;
    try f.writeStreamingAll(io, line[0..cut]);
    var fresh = [_]FileInfo{.{ .path = path, .size = statFileSize(path) }};
    const partial = scanTranscripts(io, &env, alloc, now_ms, day_start_ms, null, &fresh).?;
    try std.testing.expectApproxEqAbs(0.30, partial.scan.today_cost, 1e-12);
    _ = scanTranscripts(io, &env, alloc, now_ms + 1000, day_start_ms, null, &fresh).?;
    const idle = readCache(alloc, cp).?;
    try std.testing.expectEqual(@divFloor(now_ms, 1000), idle.write_time_s);
    const expected_full_s = @divFloor(full_scan_ms, 1000);
    try std.testing.expectEqual(expected_full_s, idle.last_full_scan_s);

    try f.writeStreamingAll(io, line[cut..] ++ "\n");
    fresh[0].size = statFileSize(path);
    const resumed = scanTranscripts(io, &env, alloc, now_ms + 2000, day_start_ms, null, &fresh).?;
    try std.testing.expectEqual(expected_full_s, readCache(alloc, cp).?.last_full_scan_s);
    const full = try benchFullScan(io, alloc, projects, now_ms + 2000, day_start_ms, cp);
    try std.testing.expectApproxEqAbs(0.60, full.today_cost, 1e-12);
    try std.testing.expectApproxEqAbs(full.today_cost, resumed.scan.today_cost, 1e-12);
}

test "truncated caches cannot serve partial file indexes" {
    const Writer = std.Io.Writer;
    var aw: Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    const scan = ScanResult{ .today_cost = 1.0 };
    const files = [_]CachedFileEntry{
        .{ .path = "/tmp/f1.jsonl", .file_size = 100, .parsed_size = 100 },
        .{ .path = "/tmp/f2.jsonl", .file_size = 200, .parsed_size = 200 },
    };
    const day_start_ms: i64 = 1699920000000;
    try serializeCacheBytes(&aw.writer, scan, &files, 100, 100, day_start_ms, null);

    const full_data = aw.writer.buffered();
    for (0..full_data.len) |cut| {
        try std.testing.expectEqual(@as(?CacheResult, null), parseCacheBytes(std.testing.allocator, full_data[0..cut]));
    }
}

test "cache path length zero roundtrip" {
    const Writer = std.Io.Writer;
    var aw: Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    const scan = ScanResult{ .today_cost = 0.5 };
    const files = [_]CachedFileEntry{
        .{ .path = "", .file_size = 0, .parsed_size = 0 },
    };
    const day_start_ms: i64 = 1699920000000;
    try serializeCacheBytes(&aw.writer, scan, &files, 100, 100, day_start_ms, null);

    const result = parseCacheBytes(std.testing.allocator, aw.writer.buffered()) orelse
        return error.TestUnexpectedResult;
    defer std.testing.allocator.free(result.files);
    try std.testing.expectEqual(@as(usize, 1), result.files.len);
    try std.testing.expectEqualStrings("", result.files[0].path);
}

// --- SaxScanner direct tests ---

fn skipAtKey(scanner: *SaxScanner, key: []const u8) !void {
    if (!try scanner.enterObject()) return error.TestUnexpectedResult;
    const k = (try scanner.nextKey()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(key, k);
    try scanner.skipValue();
}

test "SaxScanner skipValue skips nested object" {
    const input = "{\"k\":{\"a\":{\"b\":1}},\"next\":2}";
    var scanner = SaxScanner.init(input);
    try skipAtKey(&scanner, "k");
    const k = (try scanner.nextKey()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("next", k);
}

test "SaxScanner skipValue skips array containing braces inside strings" {
    // `}` and `]` inside the strings must NOT count toward depth — a naive
    // byte counter regresses here.
    const input = "{\"k\":[\"a}b\",\"c]d\",\"e\\\"f\"],\"next\":1}";
    var scanner = SaxScanner.init(input);
    try skipAtKey(&scanner, "k");
    const k = (try scanner.nextKey()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("next", k);
}

test "SaxScanner skipValue skips string with escaped quote" {
    const input = "{\"k\":\"a\\\"b\\\\\",\"next\":1}";
    var scanner = SaxScanner.init(input);
    try skipAtKey(&scanner, "k");
    const k = (try scanner.nextKey()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("next", k);
}

test "SaxScanner skipValue skips number, true, false, null" {
    const cases = [_][]const u8{
        "{\"k\":-1.5e10,\"next\":1}",
        "{\"k\":true,\"next\":1}",
        "{\"k\":false,\"next\":1}",
        "{\"k\":null,\"next\":1}",
    };
    for (cases) |input| {
        var scanner = SaxScanner.init(input);
        try skipAtKey(&scanner, "k");
        const k = (try scanner.nextKey()) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("next", k);
    }
}

test "SaxScanner skipValue unterminated object returns error" {
    var scanner = SaxScanner.init("{\"k\":[1,2,3");
    try std.testing.expectError(error.UnexpectedEndOfInput, skipAtKey(&scanner, "k"));
}

test "SaxScanner readI64 fast path for unsigned integers" {
    const cases = [_]struct { input: []const u8, want: i64 }{
        .{ .input = "{\"k\":0}", .want = 0 },
        .{ .input = "{\"k\":1234}", .want = 1234 },
        .{ .input = "{\"k\":99999999}", .want = 99999999 },
        // 18 digits — fast path upper bound.
        .{ .input = "{\"k\":123456789012345678}", .want = 123456789012345678 },
    };
    for (cases) |c| {
        var scanner = SaxScanner.init(c.input);
        _ = try scanner.enterObject();
        _ = try scanner.nextKey();
        try std.testing.expectEqual(c.want, try scanner.readI64());
    }
}

test "SaxScanner readI64 slow path for negatives, floats, 19+ digits" {
    const cases = [_]struct { input: []const u8, want: i64 }{
        .{ .input = "{\"k\":-1234}", .want = -1234 },
        // Truncated, matching the previous parser's parseFloat fallback.
        .{ .input = "{\"k\":12.5}", .want = 12 },
        .{ .input = "{\"k\":1e3}", .want = 1000 },
        // 19-digit i64 max.
        .{ .input = "{\"k\":9223372036854775807}", .want = std.math.maxInt(i64) },
        // Out of i64 range: parseInt rejects it and the float is unusable, so
        // it joins the 0 default rather than trapping in @intFromFloat.
        .{ .input = "{\"k\":1e20}", .want = 0 },
        // parseFloat yields inf here, which is likewise out of range.
        .{ .input = "{\"k\":1e400}", .want = 0 },
    };
    for (cases) |c| {
        var scanner = SaxScanner.init(c.input);
        _ = try scanner.enterObject();
        _ = try scanner.nextKey();
        try std.testing.expectEqual(c.want, try scanner.readI64());
    }
}

test "SaxScanner readString returns raw escaped bytes" {
    var scanner = SaxScanner.init("{\"k\":\"a\\\"b\"}");
    _ = try scanner.enterObject();
    _ = try scanner.nextKey();
    const s = (try scanner.readString()) orelse return error.TestUnexpectedResult;
    // Escapes are preserved verbatim — no decoding.
    try std.testing.expectEqualStrings("a\\\"b", s);
}

// --- realistic transcript schema integration ---

test "parseJsonlContent realistic Claude schema with content array" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"parentUuid":"par-1","isSidechain":false,"userType":"external","cwd":"/tmp","sessionId":"ses-1","version":"2.0.0","type":"assistant","uuid":"uid-1","timestamp":"2025-06-15T10:00:00Z","requestId":"req-1","message":{"id":"msg-1","type":"message","role":"assistant","model":"claude-sonnet-4-5-20250929","content":[{"type":"text","text":"hello with } and ] and \"quoted\""},{"type":"tool_use","id":"toolu-1","name":"Edit","input":{"path":"/x","old":"a","new":"b"}}],"stop_reason":"end_turn","stop_sequence":null,"usage":{"input_tokens":1234,"output_tokens":567,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}
    ;
    try parseJsonlContent(alloc, line, &entries);
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);
    try std.testing.expectEqual(@as(i64, 1234), entries.items[0].usage.input_tokens);
    try std.testing.expectEqual(@as(i64, 567), entries.items[0].usage.output_tokens);
}

// --- golden table: regression gate for the SaxScanner replacement ---

test "parseJsonlContent golden table" {
    const Want = struct {
        input_tokens: i64,
        output_tokens: i64,
        cache_read: i64,
        cc_5m: i64,
        cc_1h: i64,
        is_fast: bool,
        model: []const u8,
    };
    const Case = struct { line: []const u8, want: Want };

    const cases = [_]Case{
        // Standard usage with aggregate cache_creation only.
        .{
            .line =
            \\{"timestamp":"2025-05-08T12:00:00Z","requestId":"r1","message":{"id":"m1","model":"claude-sonnet-4-5","usage":{"input_tokens":150,"output_tokens":80,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}
            ,
            .want = .{ .input_tokens = 150, .output_tokens = 80, .cache_read = 0, .cc_5m = 0, .cc_1h = 0, .is_fast = false, .model = "claude-sonnet-4-5" },
        },
        // Premium usage with non-zero cache_read and aggregate cc_5m.
        .{
            .line =
            \\{"timestamp":"2025-05-08T12:00:00Z","requestId":"r2","message":{"id":"m2","model":"claude-opus-4","usage":{"input_tokens":180000,"output_tokens":1200,"cache_creation_input_tokens":30000,"cache_read_input_tokens":10000}}}
            ,
            .want = .{ .input_tokens = 180000, .output_tokens = 1200, .cache_read = 10000, .cc_5m = 30000, .cc_1h = 0, .is_fast = false, .model = "claude-opus-4" },
        },
        // Speed=fast flag.
        .{
            .line =
            \\{"timestamp":"2025-05-08T12:00:00Z","requestId":"r3","message":{"id":"m3","model":"claude-haiku-4-5-20250929","usage":{"input_tokens":10,"output_tokens":5,"speed":"fast","cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}
            ,
            .want = .{ .input_tokens = 10, .output_tokens = 5, .cache_read = 0, .cc_5m = 0, .cc_1h = 0, .is_fast = true, .model = "claude-haiku-4-5" },
        },
        // Nested cache_creation overrides aggregate fallback regardless of order.
        .{
            .line =
            \\{"timestamp":"2025-05-08T12:00:00Z","requestId":"r4","message":{"id":"m4","model":"claude-sonnet-4-5","usage":{"cache_creation_input_tokens":99999,"input_tokens":50,"cache_creation":{"ephemeral_5m_input_tokens":700,"ephemeral_1h_input_tokens":300},"output_tokens":40}}}
            ,
            .want = .{ .input_tokens = 50, .output_tokens = 40, .cache_read = 0, .cc_5m = 700, .cc_1h = 300, .is_fast = false, .model = "claude-sonnet-4-5" },
        },
        // Nested cache_creation appears before aggregate — nested still wins.
        .{
            .line =
            \\{"timestamp":"2025-05-08T12:00:00Z","requestId":"r5","message":{"id":"m5","model":"claude-sonnet-4-5","usage":{"cache_creation":{"ephemeral_5m_input_tokens":111,"ephemeral_1h_input_tokens":222},"cache_creation_input_tokens":99999,"input_tokens":1,"output_tokens":2}}}
            ,
            .want = .{ .input_tokens = 1, .output_tokens = 2, .cache_read = 0, .cc_5m = 111, .cc_1h = 222, .is_fast = false, .model = "claude-sonnet-4-5" },
        },
        // Top-level keys in an unusual order — message comes before timestamp.
        .{
            .line =
            \\{"message":{"id":"m6","model":"claude-sonnet-4-5","usage":{"input_tokens":7,"output_tokens":3,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}},"timestamp":"2025-05-08T12:00:00Z","requestId":"r6"}
            ,
            .want = .{ .input_tokens = 7, .output_tokens = 3, .cache_read = 0, .cc_5m = 0, .cc_1h = 0, .is_fast = false, .model = "claude-sonnet-4-5" },
        },
    };

    for (cases) |c| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var entries: std.ArrayList(TranscriptEntry) = .empty;
        try parseJsonlContent(alloc, c.line, &entries);

        try std.testing.expectEqual(@as(usize, 1), entries.items.len);
        const e = entries.items[0];
        try std.testing.expectEqual(c.want.input_tokens, e.usage.input_tokens);
        try std.testing.expectEqual(c.want.output_tokens, e.usage.output_tokens);
        try std.testing.expectEqual(c.want.cache_read, e.usage.cache_read_input_tokens);
        try std.testing.expectEqual(c.want.cc_5m, e.usage.cache_creation_5m_input_tokens);
        try std.testing.expectEqual(c.want.cc_1h, e.usage.cache_creation_1h_input_tokens);
        try std.testing.expectEqual(c.want.is_fast, e.usage.is_fast);
        try std.testing.expectEqualStrings(c.want.model, e.model);
    }
}

// --- usage.iterations (advisor calls) ---

test "parseJsonlContent counts advisor_message iteration on top of the main model" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5","usage":{"input_tokens":4,"output_tokens":1198,"cache_read_input_tokens":171260,"cache_creation_input_tokens":5628,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":5628},"iterations":[{"input_tokens":2,"output_tokens":561,"cache_read_input_tokens":82816,"cache_creation_input_tokens":5628,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":5628},"type":"message"},{"input_tokens":90249,"output_tokens":15417,"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":0},"type":"advisor_message","model":"claude-fable-5"}],"speed":"standard"}}}
    ;
    try parseJsonlContent(alloc, line, &entries);
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);

    const opus = pricing.findPricing("claude-opus-5").?;
    const fable = pricing.findPricing("claude-fable-5").?;
    const main_cost = pricing.calculateEntryCost(opus, .{
        .input_tokens = 4,
        .output_tokens = 1198,
        .cache_creation_1h_input_tokens = 5628,
        .cache_read_input_tokens = 171_260,
    });
    const advisor_cost = pricing.calculateEntryCost(fable, .{ .input_tokens = 90_249, .output_tokens = 15_417 });
    try std.testing.expectApproxEqAbs(advisor_cost, entries.items[0].advisor_cost, 1e-12);
    try std.testing.expectApproxEqAbs(main_cost + advisor_cost, entryCost(entries.items[0]), 1e-12);
}

test "parseJsonlContent message-only iterations do not double count the main model" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":20,"cache_read_input_tokens":100,"cache_creation_input_tokens":0,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":0},"iterations":[{"input_tokens":10,"output_tokens":20,"cache_read_input_tokens":100,"cache_creation_input_tokens":0,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":0},"type":"message"}]}}}
    ;
    try parseJsonlContent(alloc, line, &entries);
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);

    const opus = pricing.findPricing("claude-opus-5").?;
    const expected = pricing.calculateEntryCost(opus, .{
        .input_tokens = 10,
        .output_tokens = 20,
        .cache_read_input_tokens = 100,
    });
    try std.testing.expectApproxEqAbs(0, entries.items[0].advisor_cost, 1e-12);
    try std.testing.expectApproxEqAbs(expected, entryCost(entries.items[0]), 1e-12);
}

test "parseJsonlContent takes the cache_creation split from summed message iterations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    // Outer nested cache_creation holds only the first iteration's breakdown
    // (5628) while the aggregate holds the true total (7819).
    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5","usage":{"input_tokens":4,"output_tokens":1198,"cache_read_input_tokens":0,"cache_creation_input_tokens":7819,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":5628},"iterations":[{"input_tokens":2,"output_tokens":561,"cache_creation_input_tokens":5628,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":5628},"type":"message"},{"input_tokens":2,"output_tokens":637,"cache_creation_input_tokens":2191,"cache_creation":{"ephemeral_5m_input_tokens":2191,"ephemeral_1h_input_tokens":0},"type":"message"}]}}}
    ;
    try parseJsonlContent(alloc, line, &entries);
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);
    try std.testing.expectEqual(@as(i64, 2191), entries.items[0].usage.cache_creation_5m_input_tokens);
    try std.testing.expectEqual(@as(i64, 5628), entries.items[0].usage.cache_creation_1h_input_tokens);
}

test "parseJsonlContent keeps the outer cache_creation when iterations do not reconcile" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const cases = [_]struct { line: []const u8 }{
        // Summed message iterations (100) disagree with the aggregate (7819).
        .{
            .line =
            \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5","usage":{"input_tokens":4,"output_tokens":10,"cache_creation_input_tokens":7819,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":5628},"iterations":[{"input_tokens":2,"output_tokens":5,"cache_creation_input_tokens":100,"cache_creation":{"ephemeral_5m_input_tokens":100,"ephemeral_1h_input_tokens":0},"type":"message"}]}}}
            ,
        },
        // iterations is null.
        .{
            .line =
            \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"r2","message":{"id":"m2","model":"claude-opus-5","usage":{"input_tokens":4,"output_tokens":10,"cache_creation_input_tokens":7819,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":5628},"iterations":null}}}
            ,
        },
        // iterations is an empty array.
        .{
            .line =
            \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"r3","message":{"id":"m3","model":"claude-opus-5","usage":{"input_tokens":4,"output_tokens":10,"cache_creation_input_tokens":7819,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":5628},"iterations":[]}}}
            ,
        },
    };

    for (cases) |c| {
        var entries: std.ArrayList(TranscriptEntry) = .empty;
        try parseJsonlContent(alloc, c.line, &entries);
        try std.testing.expectEqual(@as(usize, 1), entries.items.len);
        try std.testing.expectEqual(@as(i64, 0), entries.items[0].usage.cache_creation_5m_input_tokens);
        try std.testing.expectEqual(@as(i64, 5628), entries.items[0].usage.cache_creation_1h_input_tokens);
        try std.testing.expectApproxEqAbs(0, entries.items[0].advisor_cost, 1e-12);
    }
}

test "parseJsonlContent counts two advisor_message iterations at their own rates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5","usage":{"input_tokens":4,"output_tokens":10,"iterations":[{"input_tokens":1000,"output_tokens":200,"type":"advisor_message","model":"claude-fable-5"},{"input_tokens":3000,"output_tokens":400,"type":"advisor_message","model":"claude-opus-5"}]}}}
    ;
    try parseJsonlContent(alloc, line, &entries);
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);

    const fable = pricing.findPricing("claude-fable-5").?;
    const opus = pricing.findPricing("claude-opus-5").?;
    const expected = pricing.calculateEntryCost(fable, .{ .input_tokens = 1000, .output_tokens = 200 }) +
        pricing.calculateEntryCost(opus, .{ .input_tokens = 3000, .output_tokens = 400 });
    try std.testing.expectApproxEqAbs(expected, entries.items[0].advisor_cost, 1e-12);
}

test "parseJsonlContent unknown iteration type is ignored and disables the split" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    // The unknown element carries no tokens, so the message sum still equals
    // the aggregate — the fallback must come from the unknown `type` itself.
    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5","usage":{"input_tokens":4,"output_tokens":10,"cache_creation_input_tokens":7819,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":5628},"iterations":[{"input_tokens":2,"output_tokens":5,"cache_creation_input_tokens":7819,"cache_creation":{"ephemeral_5m_input_tokens":2191,"ephemeral_1h_input_tokens":5628},"type":"message"},{"input_tokens":0,"output_tokens":0,"type":"future_message","model":"claude-fable-5"}]}}}
    ;
    try parseJsonlContent(alloc, line, &entries);
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);
    const e = entries.items[0];
    try std.testing.expectApproxEqAbs(0, e.advisor_cost, 1e-12);
    try std.testing.expectEqual(@as(i64, 0), e.usage.cache_creation_5m_input_tokens);
    try std.testing.expectEqual(@as(i64, 5628), e.usage.cache_creation_1h_input_tokens);

    const opus = pricing.findPricing("claude-opus-5").?;
    try std.testing.expectApproxEqAbs(pricing.calculateEntryCost(opus, e.usage), entryCost(e), 1e-12);
}

test "entryCost returns the advisor cost when the main model is unpriced" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"r1","message":{"id":"m1","model":"some-future-model","usage":{"input_tokens":4,"output_tokens":10,"iterations":[{"input_tokens":1000,"output_tokens":200,"type":"advisor_message","model":"claude-fable-5"}]}}}
    ;
    try parseJsonlContent(alloc, line, &entries);
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);

    const fable = pricing.findPricing("claude-fable-5").?;
    const expected = pricing.calculateEntryCost(fable, .{ .input_tokens = 1000, .output_tokens = 200 });
    try std.testing.expectEqualStrings("unknown", entries.items[0].model);
    try std.testing.expectApproxEqAbs(expected, entryCost(entries.items[0]), 1e-12);
}

test "parseJsonlContent streaming placeholder is replaced by the advisor-carrying final line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var index = FileIndex{};

    const content =
        \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5","usage":{"input_tokens":4,"output_tokens":6}}}
    ++ "\n" ++
        \\{"timestamp":"2025-06-15T10:00:05Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5","usage":{"input_tokens":4,"output_tokens":1198,"iterations":[{"input_tokens":4,"output_tokens":1198,"type":"message"},{"input_tokens":1000,"output_tokens":200,"type":"advisor_message","model":"claude-fable-5"}]}}}
    ++ "\n";
    try parseJsonlContent(alloc, content, &index);
    try std.testing.expectEqual(@as(usize, 1), index.rows.items.len);

    const opus = pricing.findPricing("claude-opus-5").?;
    const fable = pricing.findPricing("claude-fable-5").?;
    const expected = pricing.calculateEntryCost(opus, .{ .input_tokens = 4, .output_tokens = 1198 }) +
        pricing.calculateEntryCost(fable, .{ .input_tokens = 1000, .output_tokens = 200 });
    try std.testing.expectApproxEqAbs(expected, index.rows.items[0].cost, 1e-12);
}

test "diffScan replaces the placeholder with the advisor-inclusive final line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tree = try TestTree.init(alloc);
    defer tree.deinit();
    const projects = try tree.path("projects");
    const file_path = try tree.path("projects/proj/session.jsonl");
    const cp = try tree.path("cache.bin");
    try tree.tmp.dir.createDirPath(std.testing.io, "projects/proj");

    const placeholder =
        \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"req_001","message":{"id":"msg_001","model":"claude-opus-5","usage":{"input_tokens":100,"output_tokens":6}}}
    ;
    const final =
        \\{"timestamp":"2025-06-15T10:00:05Z","requestId":"req_001","message":{"id":"msg_001","model":"claude-opus-5","usage":{"input_tokens":100,"output_tokens":751,"iterations":[{"input_tokens":100,"output_tokens":751,"type":"message"},{"input_tokens":90249,"output_tokens":15417,"type":"advisor_message","model":"claude-fable-5"}]}}}
    ;

    const day_start_ms: i64 = time.daysFromCivil(2025, 6, 15) * 86400 * 1000;
    const now_ms: i64 = day_start_ms + 12 * 3600 * 1000;
    const now_s = @divFloor(now_ms, @as(i64, 1000));

    try createTmpFile(file_path, placeholder ++ "\n");
    _ = try benchFullScan(std.testing.io, alloc, projects, now_ms, day_start_ms, cp);

    try createTmpFile(file_path, placeholder ++ "\n" ++ final ++ "\n");
    const cached = readCache(alloc, cp) orelse return error.TestUnexpectedResult;
    const result = diffScan(alloc, cached, now_ms, now_s, day_start_ms, cp) orelse
        return error.TestUnexpectedResult;

    const opus = pricing.findPricing("claude-opus-5").?;
    const fable = pricing.findPricing("claude-fable-5").?;
    const expected = pricing.calculateEntryCost(opus, .{ .input_tokens = 100, .output_tokens = 751 }) +
        pricing.calculateEntryCost(fable, .{ .input_tokens = 90_249, .output_tokens = 15_417 });
    try std.testing.expectApproxEqAbs(expected, result.scan.today_cost, 1e-9);
}

test "parseJsonlContent malformed iterations array drops the line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5","usage":{"input_tokens":4,"output_tokens":10,"iterations":[}]}}}
    ;
    try parseJsonlContent(alloc, line, &entries);
    try std.testing.expectEqual(@as(usize, 0), entries.items.len);
}

test "parseJsonlContent iteration with null cache_creation keeps the aggregate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5","usage":{"input_tokens":4,"output_tokens":10,"cache_creation_input_tokens":300,"cache_creation":{"ephemeral_5m_input_tokens":300,"ephemeral_1h_input_tokens":0},"iterations":[{"input_tokens":4,"output_tokens":10,"cache_creation_input_tokens":300,"cache_creation":null,"type":"message"},{"input_tokens":1000,"output_tokens":200,"cache_creation_input_tokens":500,"cache_creation":null,"type":"advisor_message","model":"claude-fable-5"}]}}}
    ;
    try parseJsonlContent(alloc, line, &entries);
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);

    // The advisor element's 500 aggregate cache-creation tokens are priced.
    const fable = pricing.findPricing("claude-fable-5").?;
    const expected = pricing.calculateEntryCost(fable, .{
        .input_tokens = 1000,
        .output_tokens = 200,
        .cache_creation_5m_input_tokens = 500,
    });
    try std.testing.expectApproxEqAbs(expected, entries.items[0].advisor_cost, 1e-12);
    // The message element's aggregate still reconciles, so the split holds.
    try std.testing.expectEqual(@as(i64, 300), entries.items[0].usage.cache_creation_5m_input_tokens);
    try std.testing.expectEqual(@as(i64, 0), entries.items[0].usage.cache_creation_1h_input_tokens);
}

test "an allocation failure in a full scan leaves the last successful cache intact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tree = try TestTree.init(a);
    defer tree.deinit();
    try tree.tmp.dir.createDirPath(io, "projects/p");
    try createTmpFile(try tree.path("projects/p/s.jsonl"),
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-sonnet-4-6","usage":{"input_tokens":1000}}}
    );
    const day = time.daysFromCivil(2025, 6, 15) * 86400000;
    const projects = try tree.path("projects");
    const cp = try tree.path(cache_name);
    const good = try benchFullScan(io, a, projects, day + 1000, day, cp);
    try std.testing.expect(good.today_cost > 0);
    try std.testing.expectError(error.OutOfMemory, benchFullScan(io, std.testing.failing_allocator, projects, day + 2000, day, cp));
    try std.testing.expectEqual(good.today_cost, readCache(a, cp).?.scan.today_cost);
}
