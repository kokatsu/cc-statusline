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

/// Per-scan dedup map keyed by Wyhash(msg_id ":" req_id). Collisions are
/// negligible at observed scan sizes (~10^5 UUID-pair entries).
///
/// Streaming writes several transcript lines per (msg_id, req_id) where the
/// intermediate lines carry a placeholder output_tokens and only the final
/// line the real count, so each slot remembers where the message's entry
/// landed and a later duplicate from the same entries list overwrites it
/// (keep-last). `gen` identifies the caller's entries list — bumped once per
/// `parseJsonlReader` call — so a slot's index is never dereferenced into a
/// different list; a cross-list duplicate (copied session file) keeps the
/// existing entry instead.
pub const DedupSet = struct {
    const Slot = struct { gen: u32, index: u32 };
    /// Sentinel index for a key claimed by a line that produced no entry
    /// (missing usage or timestamp).
    const no_entry = std.math.maxInt(u32);

    map: std.AutoHashMapUnmanaged(u64, Slot) = .empty,
    gen: u32 = 0,
    /// Keep-last snapshot of each message the current list's file shares
    /// with an earlier list. Those lines stay out of `entries`, but they
    /// still belong to the file's own `lifetime_cost`, and to its tail so a
    /// later finalized line in this file replaces them. Cleared at every gen
    /// bump.
    cross: std.AutoHashMapUnmanaged(u64, TailEntry) = .empty,

    pub const empty: DedupSet = .{};

    pub fn crossCostSum(self: *const DedupSet) f64 {
        var sum: f64 = 0;
        var it = self.cross.valueIterator();
        while (it.next()) |t| sum += t.cost;
        return sum;
    }
};

pub const cache_name = "statusline-cache.bin";
const cache_ttl_s: i64 = 30;
const block_duration_ms: i64 = 5 * 60 * 60 * 1000;
const scan_window_ms: i64 = 25 * 60 * 60 * 1000; // 25h: 24h + 1h margin for timezone offsets

const cache_magic = [4]u8{ 'C', 'C', 'S', 'L' };
// Bump on a rate or prefix-matching change too, not only a layout change: the
// cache holds computed costs, which would otherwise keep the old rates.
const cache_ver: u32 = 12;
const file_list_ttl_s: i64 = 300;
// Actual caches are ~tens of KB; cap at 1 MiB to fail fast on corruption.
const cache_max_bytes: usize = 1 * 1024 * 1024;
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
    /// Wyhash(msg_id ":" req_id), or 0 when the line carried no id pair.
    /// Lets scans that consume the entries later (tail bookkeeping in
    /// diffScan) refer back to the message without re-parsing the line.
    dedup_hash: u64 = 0,
    /// Cost of the `usage.iterations[]` advisor calls attached to this
    /// message, already priced per element at its own model's rates. Kept as
    /// a cost rather than a model+usage pair so a line mixing advisor models
    /// is not collapsed onto a single rate.
    advisor_cost: f64 = 0,
};

/// Snapshot of a recently parsed entry, persisted in the cache per file so a
/// later diff scan can *replace* a streaming message whose finalized usage
/// line lands after the cache was written, instead of double-counting it.
const TailEntry = struct {
    hash: u64,
    timestamp_ms: i64,
    cost: f64,
};

/// Trailing unique messages remembered per file. Streaming duplicates only
/// ever target the currently active message(s) — the newest by timestamp;
/// 16 leaves ample slack for interleaved sidechain writes.
const tail_max = 16;

/// Maximum tolerated timestamp regression in a file's appended lines before
/// diffScan falls back to a full scan. A regression beyond this means history
/// was replayed into the file (session rewind/branch re-appends old messages
/// verbatim, keeping their original timestamps) — those duplicates reach
/// arbitrarily far back, beyond any bounded tail, so only a full scan dedups
/// them correctly. Sub-minute jitter from interleaved writers is tolerated.
const replay_slack_ms: i64 = 60 * 1000;

pub const CachedFileEntry = struct {
    path: []const u8,
    file_size: i64,
    per_file_cost: f64,
    /// Cost of every entry in the file, deduplicated within the file only.
    /// A cross-file dedup would make the value depend on which other files
    /// the scan saw first, so a session's transcript cost would move without
    /// any spend.
    lifetime_cost: f64 = 0,
    /// Where the next diff resumes. A partial final record starts before file_size.
    parsed_size: i64,
    /// Newest entry timestamp counted for this file; 0 when no entry yet.
    last_entry_ts: i64 = 0,
    tail: []const TailEntry = &.{},
};

pub const ScanOutput = struct {
    scan: ScanResult,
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

fn collectTranscriptFiles(allocator: std.mem.Allocator, projects_path: []const u8, now_ms: i64) []FileInfo {
    var files: std.ArrayList(FileInfo) = .empty;
    const cutoff_ms = now_ms - scan_window_ms;

    var projects_dir = Io.Dir.openDirAbsolute(g_io, projects_path, .{ .iterate = true }) catch |err| {
        logOpendirError(projects_path, err);
        return files.toOwnedSlice(allocator) catch &.{};
    };
    defer projects_dir.close(g_io);

    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var proj_it = projects_dir.iterate();
    while (proj_it.next(g_io) catch null) |proj_entry| {
        if (proj_entry.kind != .directory) continue;
        const proj_path = mem.print(&path_buf, "{s}/{s}", .{ projects_path, proj_entry.name }) catch continue;
        scanDirRecursive(allocator, proj_path, &files, cutoff_ms);
    }

    return files.toOwnedSlice(allocator) catch &.{};
}

fn scanDirRecursive(allocator: std.mem.Allocator, dir_path: []const u8, files: *std.ArrayList(FileInfo), cutoff_ms: i64) void {
    var dir = Io.Dir.openDirAbsolute(g_io, dir_path, .{ .iterate = true }) catch |err| {
        logOpendirError(dir_path, err);
        return;
    };
    defer dir.close(g_io);

    // Reused for child paths each iteration. Safe across the recursive call
    // because the callee finishes before we touch the buffer again.
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var it = dir.iterate();
    while (it.next(g_io) catch null) |entry| {
        if (entry.kind == .directory) {
            const sub_path = mem.print(&path_buf, "{s}/{s}", .{ dir_path, entry.name }) catch continue;
            scanDirRecursive(allocator, sub_path, files, cutoff_ms);
        } else if (entry.kind == .file and mem.endsWith(u8, entry.name, ".jsonl")) {
            const stat = dir.statFile(g_io, entry.name, .{}) catch continue;

            const mtime_ms: i64 = @intCast(@divFloor(stat.mtime.nanoseconds, std.time.ns_per_ms));
            if (mtime_ms < cutoff_ms) continue;

            const abs_path = allocator.print("{s}/{s}", .{ dir_path, entry.name }) catch continue;
            files.append(allocator, .{ .path = abs_path, .size = @intCast(stat.size) }) catch continue;
        }
    }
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

pub fn parseJsonlContent(allocator: std.mem.Allocator, dedup_alloc: std.mem.Allocator, content: []const u8, entries: *std.ArrayList(TranscriptEntry), seen: *DedupSet) void {
    var reader = std.Io.Reader.fixed(content);
    _ = parseJsonlReader(allocator, dedup_alloc, &reader, entries, seen);
}

/// Returns the number of bytes through the last complete record in this read.
pub fn parseJsonlReader(
    allocator: std.mem.Allocator,
    dedup_alloc: std.mem.Allocator,
    reader: *std.Io.Reader,
    entries: *std.ArrayList(TranscriptEntry),
    seen: *DedupSet,
) i64 {
    // Each reader call parses into a fresh entries list; the bump lets dedup
    // slots tell same-list duplicates (overwrite) from cross-list ones (skip).
    seen.gen +%= 1;
    seen.cross.clearRetainingCapacity();
    var parsed: i64 = 0;
    var spill: Io.Writer.Allocating = .init(allocator);
    defer spill.deinit();
    while (true) {
        const line = reader.takeDelimiterExclusive('\n') catch |err| switch (err) {
            error.EndOfStream, error.ReadFailed => return parsed,
            error.StreamTooLong => blk: {
                spill.clearRetainingCapacity();
                _ = reader.streamDelimiterEnding(&spill.writer, '\n') catch return parsed;
                break :blk spill.written();
            },
        };
        // Both reader paths leave the newline buffered, or an empty buffer at EOF.
        const has_newline = reader.bufferedLen() != 0;
        if (!has_newline and !(std.json.validate(allocator, line) catch false)) return parsed;
        if (mem.find(u8, line, usage_marker) != null) {
            parseJsonlLine(allocator, dedup_alloc, line, entries, seen) catch {};
        }
        parsed += @intCast(line.len);
        if (!has_newline) return parsed;
        reader.toss(1);
        parsed += 1;
    }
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

fn parseJsonlLine(
    allocator: std.mem.Allocator,
    dedup_alloc: std.mem.Allocator,
    line: []const u8,
    entries: *std.ArrayList(TranscriptEntry),
    seen: *DedupSet,
) !void {
    var p = Parser.init(line);
    if (!try p.scanner.enterObject()) return;
    try p.parseTopLevel();

    // Dedup runs before timestamp/usage validation: a line missing timestamp
    // still claims its dedup key. Preserves the previous DOM parser's ordering
    // so out-of-band scans see the same set of unique entries.
    // No map mutation happens after getOrPut, so the slot pointer stays valid.
    var slot: ?*DedupSet.Slot = null;
    var dedup_hash: u64 = 0;
    if (p.msg_id) |mid| if (p.req_id) |rid| {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(mid);
        hasher.update(":");
        hasher.update(rid);
        dedup_hash = hasher.final();
        const gop = try seen.map.getOrPut(dedup_alloc, dedup_hash);
        if (gop.found_existing) {
            // Duplicate from a different entries list (copied session file):
            // keep the existing entry; the slot's index points elsewhere.
            if (gop.value_ptr.gen != seen.gen) return recordCrossDuplicate(&p, dedup_alloc, dedup_hash, seen);
        } else {
            gop.value_ptr.* = .{ .gen = seen.gen, .index = DedupSet.no_entry };
        }
        slot = gop.value_ptr;
    };

    const entry = entryFromParser(&p, dedup_hash) orelse return;

    // A same-list duplicate carries a fresher usage snapshot — the final
    // streaming line has the finalized output_tokens — so replace in place.
    if (slot) |s| {
        if (s.index != DedupSet.no_entry) {
            entries.items[s.index] = entry;
            return;
        }
    }
    try entries.append(allocator, entry);
    if (slot) |s| s.index = @intCast(entries.items.len - 1);
}

fn entryFromParser(p: *const Parser, dedup_hash: u64) ?TranscriptEntry {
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

/// Kept out of line: cross-file duplicates are rare, so their extra work
/// stays out of the per-line path.
noinline fn recordCrossDuplicate(p: *const Parser, dedup_alloc: std.mem.Allocator, dedup_hash: u64, seen: *DedupSet) !void {
    const entry = entryFromParser(p, dedup_hash) orelse return;
    try seen.cross.put(dedup_alloc, dedup_hash, .{
        .hash = dedup_hash,
        .timestamp_ms = entry.timestamp_ms,
        .cost = entryCost(entry),
    });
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

/// Build the cache tail for one file: the `tail_max` unique messages with the
/// newest timestamps among `old_tail` (a previous scan's tail), `cross` (this
/// scan's cross-file duplicates in the file) and `entries` (this scan's parse
/// of the same file). A hash appearing in more than one — the finalized
/// snapshot of a message counted earlier — keeps the newest value.
///
/// Selection is by timestamp, not slot position: keep-last dedup overwrites a
/// streaming message's original slot in place, so by position it could sit
/// arbitrarily early in `entries` while still being the most recently active
/// message. Its overwritten timestamp is the latest snapshot's, which keeps
/// it in the tail regardless of where it landed.
///
/// Returns an allocator-owned slice, oldest-first; degrades to an empty tail
/// on alloc failure (only cost: a later duplicate double-counts, which is the
/// pre-tail behavior).
fn buildTail(
    allocator: std.mem.Allocator,
    old_tail: []const TailEntry,
    cross: *const std.AutoHashMapUnmanaged(u64, TailEntry),
    entries: []const TranscriptEntry,
) []const TailEntry {
    const Cand = struct { t: TailEntry, seq: u32 };
    const S = struct {
        fn older(a: Cand, b: Cand) bool {
            if (a.t.timestamp_ms != b.t.timestamp_ms) return a.t.timestamp_ms < b.t.timestamp_ms;
            return a.seq < b.seq;
        }
        fn lessThan(_: void, a: Cand, b: Cand) bool {
            return older(a, b);
        }
    };

    // Newest value per hash: this scan's values overwrite `old_tail` values.
    var map: std.AutoHashMapUnmanaged(u64, Cand) = .empty;
    defer map.deinit(allocator);
    var seq: u32 = 0;
    for (old_tail) |t| {
        map.put(allocator, t.hash, .{ .t = t, .seq = seq }) catch return &.{};
        seq += 1;
    }
    var cross_it = cross.valueIterator();
    while (cross_it.next()) |t| {
        map.put(allocator, t.hash, .{ .t = t.*, .seq = seq }) catch return &.{};
        seq += 1;
    }
    for (entries) |e| {
        if (e.dedup_hash == 0) continue;
        map.put(allocator, e.dedup_hash, .{
            .t = .{ .hash = e.dedup_hash, .timestamp_ms = e.timestamp_ms, .cost = entryCost(e) },
            .seq = seq,
        }) catch return &.{};
        seq += 1;
    }

    // Keep the tail_max newest by (timestamp, insertion order).
    var buf: [tail_max]Cand = undefined;
    var n: usize = 0;
    var it = map.valueIterator();
    while (it.next()) |c| {
        if (n < tail_max) {
            buf[n] = c.*;
            n += 1;
            continue;
        }
        var min_i: usize = 0;
        for (buf[0..n], 0..) |b, i| {
            if (S.older(b, buf[min_i])) min_i = i;
        }
        if (S.older(buf[min_i], c.*)) buf[min_i] = c.*;
    }
    if (n == 0) return &.{};

    std.mem.sort(Cand, buf[0..n], {}, S.lessThan);
    const out = allocator.alloc(TailEntry, n) catch return &.{};
    for (out, 0..) |*t, j| t.* = buf[j].t;
    return out;
}

pub fn computeBurnRate(cost: f64, start_ms: i64, now_ms: i64) f64 {
    const elapsed_ms: i64 = @max(now_ms - start_ms, ms_per_min);
    const duration_min: f64 = @as(f64, @floatFromInt(elapsed_ms)) / @as(f64, @floatFromInt(ms_per_min));
    return cost / duration_min * 60.0;
}

fn identifyActiveBlock(entries: []TranscriptEntry, now_ms: i64) ?BlockInfo {
    if (entries.len == 0) return null;

    // Sort entries in-place by timestamp (mutates the input slice)
    mem.sort(TranscriptEntry, entries, {}, struct {
        fn f(_: void, a: TranscriptEntry, b: TranscriptEntry) bool {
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

    var block_cost: f64 = 0;
    for (entries[block_entry_start..]) |entry| {
        block_cost += entryCost(entry);
    }

    const block_end_ms = block_start_ms + block_duration_ms;
    return .{
        .start_ms = block_start_ms,
        .end_ms = block_end_ms,
        .cost = block_cost,
        .burn_rate_per_hr = computeBurnRate(block_cost, block_start_ms, now_ms),
    };
}

fn computeBlockFromWindow(entries: []const TranscriptEntry, window_start_ms: i64, window_end_ms: i64, now_ms: i64) ?BlockInfo {
    var block_cost: f64 = 0;
    var count: usize = 0;
    for (entries) |entry| {
        if (entry.timestamp_ms >= window_start_ms and entry.timestamp_ms <= window_end_ms) {
            block_cost += entryCost(entry);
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

fn computeBlock(entries: []TranscriptEntry, now_ms: i64, resets_at_ms: ?i64) ?BlockInfo {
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

    var files: std.ArrayList(CachedFileEntry) = .empty;
    files.ensureTotalCapacityPrecise(allocator, file_count) catch {};
    var i: u32 = 0;
    while (i < file_count) : (i += 1) {
        if (pos + 2 > content.len) break;
        const path_len = readVal(u16, content, &pos);
        if (pos + path_len > content.len) break;
        const path = content[pos..][0..path_len];
        pos += path_len;
        if (pos + 40 > content.len) break;
        const file_size = readVal(i64, content, &pos);
        const per_file_cost = readVal(f64, content, &pos);
        const lifetime_cost = readVal(f64, content, &pos);
        const parsed_size = readVal(i64, content, &pos);
        const last_entry_ts = readVal(i64, content, &pos);
        if (pos + 2 > content.len) break;
        const tail_len = readVal(u16, content, &pos);
        if (pos + @as(usize, tail_len) * 24 > content.len) break;
        var tail: []const TailEntry = &.{};
        if (tail_len > 0) {
            const buf = allocator.alloc(TailEntry, tail_len) catch break;
            for (buf) |*t| {
                t.hash = readVal(u64, content, &pos);
                t.timestamp_ms = readVal(i64, content, &pos);
                t.cost = readVal(f64, content, &pos);
            }
            tail = buf;
        }
        files.append(allocator, .{
            .path = path,
            .file_size = file_size,
            .per_file_cost = per_file_cost,
            .lifetime_cost = lifetime_cost,
            .parsed_size = parsed_size,
            .last_entry_ts = last_entry_ts,
            .tail = tail,
        }) catch break;
    }

    return .{
        .scan = scan,
        .files = files.toOwnedSlice(allocator) catch &.{},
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

    for (files) |entry| {
        var len_buf: [2]u8 = undefined;
        mem.writeInt(u16, &len_buf, @intCast(entry.path.len), .little);
        try w.writeAll(&len_buf);
        try w.writeAll(entry.path);
        try writeVal(w, entry.file_size);
        try writeVal(w, entry.per_file_cost);
        try writeVal(w, entry.lifetime_cost);
        try writeVal(w, entry.parsed_size);
        try writeVal(w, entry.last_entry_ts);
        try writeVal(w, @as(u16, @intCast(entry.tail.len)));
        for (entry.tail) |t| {
            try writeVal(w, t.hash);
            try writeVal(w, t.timestamp_ms);
            try writeVal(w, t.cost);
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

fn writeCache(result: ScanResult, files: []const CachedFileEntry, now_s: i64, last_full_scan_s: i64, day_start_ms: i64, window_end_ms: ?i64, cp: []const u8) void {
    var tmp_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_path = tmpPath(g_io, &tmp_buf, cp) orelse return;
    var f = Io.Dir.createFileAbsolute(g_io, tmp_path, .{ .exclusive = true }) catch |err| {
        if (err != error.PathAlreadyExists) logWriteCacheError(tmp_path, err);
        return;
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
        return;
    }
    Io.Dir.renameAbsolute(tmp_path, cp, g_io) catch |err| {
        logWriteCacheError(cp, err);
        Io.Dir.deleteFileAbsolute(g_io, tmp_path) catch {};
    };
}

// ============================================================
// Scan Orchestration
// ============================================================

/// Bench-only entry that bypasses the cache read and forces a full scan from
/// `projects_path`. Note it still writes the cache to `cp` — benches pass a
/// sandbox path. `cc-statusline` itself goes through `scanTranscripts`.
pub fn benchFullScan(io: Io, allocator: std.mem.Allocator, projects_path: []const u8, now_ms: i64, day_start_ms: i64, cp: []const u8) ScanResult {
    g_io = io;
    const now_s = @divFloor(now_ms, @as(i64, 1000));
    return fullScan(allocator, projects_path, now_ms, now_s, day_start_ms, null, cp).scan;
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

/// Bench-only profiled fullScan. Kept as a deliberate duplicate of `fullScan`
/// rather than parametrising it with a comptime flag, to keep bench scaffolding
/// out of the production hot path.
pub fn benchFullScanProfiled(
    io: Io,
    allocator: std.mem.Allocator,
    projects_path: []const u8,
    now_ms: i64,
    day_start_ms: i64,
    timings: *PhaseTimings,
    cp: []const u8,
) ScanResult {
    g_io = io;
    const now_s = @divFloor(now_ms, @as(i64, 1000));
    @memset(timings, 0);

    var ts = Io.Clock.awake.now(io);
    const file_infos = collectTranscriptFiles(allocator, projects_path, now_ms);
    timings[@backingInt(Phase.collect)] = @intCast(ts.untilNow(io, .awake).nanoseconds);

    var all_entries: std.ArrayList(TranscriptEntry) = .empty;
    var cache_files: std.ArrayList(CachedFileEntry) = .empty;
    cache_files.ensureTotalCapacityPrecise(allocator, file_infos.len) catch {};
    var total_today_cost: f64 = 0;

    var tmp_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer tmp_arena.deinit();
    var global_seen: DedupSet = .empty;

    for (file_infos) |fi| {
        _ = tmp_arena.reset(.retain_capacity);
        const tmp = tmp_arena.allocator();

        ts = Io.Clock.awake.now(io);
        var f = Io.Dir.openFileAbsolute(io, fi.path, .{}) catch continue;
        defer f.close(io);
        var stack_buf: [jsonl_buf_size]u8 = undefined;
        const rbuf = jsonlReadBuf(tmp, fi.size, &stack_buf);
        var reader = f.readerStreaming(io, rbuf);
        timings[@backingInt(Phase.open)] += @intCast(ts.untilNow(io, .awake).nanoseconds);

        ts = Io.Clock.awake.now(io);
        var file_entries: std.ArrayList(TranscriptEntry) = .empty;
        const parsed_size = parseJsonlReader(tmp, allocator, &reader.interface, &file_entries, &global_seen);
        timings[@backingInt(Phase.read_parse)] += @intCast(ts.untilNow(io, .awake).nanoseconds);

        ts = Io.Clock.awake.now(io);
        const start_idx = all_entries.items.len;
        for (file_entries.items) |entry| {
            all_entries.append(allocator, entry) catch continue;
        }
        timings[@backingInt(Phase.copy)] += @intCast(ts.untilNow(io, .awake).nanoseconds);

        ts = Io.Clock.awake.now(io);
        const new_items = all_entries.items[start_idx..];
        var per_cost: f64 = 0;
        var lifetime_cost = global_seen.crossCostSum();
        var last_ts: i64 = 0;
        for (new_items) |entry| {
            const cost = entryCost(entry);
            lifetime_cost += cost;
            if (entry.timestamp_ms >= day_start_ms) per_cost += cost;
            if (entry.timestamp_ms > last_ts) last_ts = entry.timestamp_ms;
        }
        total_today_cost += per_cost;
        // Bookkeeping inside `cost` so the seven phase counters cleanly
        // sum to total fullScan ns.
        cache_files.append(allocator, .{
            .path = fi.path,
            .file_size = fi.size,
            .per_file_cost = per_cost,
            .lifetime_cost = lifetime_cost,
            .parsed_size = parsed_size,
            .last_entry_ts = last_ts,
            .tail = buildTail(allocator, &.{}, &global_seen.cross, new_items),
        }) catch {};
        timings[@backingInt(Phase.cost)] += @intCast(ts.untilNow(io, .awake).nanoseconds);
    }

    ts = Io.Clock.awake.now(io);
    const result = ScanResult{
        .today_cost = total_today_cost,
        .block = computeBlock(all_entries.items, now_ms, null),
    };
    timings[@backingInt(Phase.block)] = @intCast(ts.untilNow(io, .awake).nanoseconds);

    ts = Io.Clock.awake.now(io);
    const cf = cache_files.toOwnedSlice(allocator) catch &.{};
    writeCache(result, cf, now_s, now_s, day_start_ms, null, cp);
    timings[@backingInt(Phase.write_cache)] = @intCast(ts.untilNow(io, .awake).nanoseconds);

    return result;
}

pub const FileCost = struct {
    size: i64,
    cost: f64,
};

/// Lifetime cost of one transcript parsed from scratch, deduplicated within
/// the file: the same count `CachedFileEntry.lifetime_cost` keeps, for files
/// the shared cache does not track. `size` is the size stat reported before
/// the read, so an append racing the parse makes it lag the cost and the
/// next caller re-parses.
pub fn parseFileLifetimeCost(io: Io, allocator: std.mem.Allocator, path: []const u8) ?FileCost {
    g_io = io;
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    var f = Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer f.close(io);
    var rbuf: [jsonl_buf_size]u8 = undefined;
    var reader = f.readerStreaming(io, &rbuf);
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    var seen: DedupSet = .empty;
    _ = parseJsonlReader(allocator, allocator, &reader.interface, &entries, &seen);
    // The parser ends quietly on a read error; a partial sum must not pass
    // for the file's cost.
    if (reader.err != null) return null;
    var cost: f64 = 0;
    for (entries.items) |e| cost += entryCost(e);
    return .{ .size = @intCast(stat.size), .cost = cost };
}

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
    const cached_window = cached_window_ms orelse return .{
        .reset_ms = resets_at_ms,
        .reuse_cache = resets_at_ms == null,
    };
    const live = cached_window > now_ms;
    return .{
        .reset_ms = resets_at_ms orelse if (live) cached_window else null,
        .reuse_cache = live and (resets_at_ms orelse cached_window) == cached_window,
    };
}

/// `fresh` lists files whose cached entries must match their current size,
/// even within the cache TTL; any that differ force a rescan.
pub fn scanTranscripts(io: Io, env: *const std.process.Environ.Map, allocator: std.mem.Allocator, now_ms: i64, day_start_ms: i64, resets_at_ms: ?i64, fresh: []const FileInfo) ?ScanOutput {
    g_io = io;
    const config_dir = getConfigDir(allocator, env) catch return null;
    const projects_path = allocator.print("{s}/projects", .{config_dir}) catch return null;
    const cp = allocator.print("{s}/{s}", .{ config_dir, cache_name }) catch return null;
    const now_s = @divFloor(now_ms, @as(i64, 1000));

    var reset_ms = resets_at_ms;

    // Try cache — TTL check before any I/O
    if (readCache(allocator, cp)) |cached| {
        const plan = planWindow(cached.window_end_ms, resets_at_ms, now_ms);
        reset_ms = plan.reset_ms;

        if (plan.reuse_cache and cached.day_start_ms == day_start_ms) {
            if (now_s - cached.write_time_s <= cache_ttl_s and !anyTrackedSizeDiffers(cached.files, fresh)) {
                return .{ .scan = cached.scan, .files = cached.files };
            }
            // TTL expired, but file list is still fresh — try stat-only diff
            if (now_s - cached.last_full_scan_s <= file_list_ttl_s and cached.files.len > 0) {
                if (diffScan(allocator, cached, now_ms, now_s, day_start_ms, cp)) |result| {
                    return result;
                }
            }
        }
    }

    return fullScan(allocator, projects_path, now_ms, now_s, day_start_ms, reset_ms, cp);
}

/// Files absent from `files` are not compared: a scan cannot pick them up
/// before the next full scan anyway.
fn anyTrackedSizeDiffers(files: []const CachedFileEntry, current: []const FileInfo) bool {
    for (current) |c| {
        for (files) |f| {
            if (mem.eql(u8, f.path, c.path)) {
                if (f.file_size != c.size) return true;
                break;
            }
        }
    }
    return false;
}

/// Stat-only diff scan: check cached files for size changes, parse only new bytes.
/// Returns null if any file shrank/disappeared (caller should fall back to full scan).
fn diffScan(allocator: std.mem.Allocator, cached: CacheResult, now_ms: i64, now_s: i64, day_start_ms: i64, cp: []const u8) ?ScanOutput {
    var changed: std.StringHashMapUnmanaged(CachedFileEntry) = .empty;
    var any_shrunk = false;

    for (cached.files) |entry| {
        const stat = Io.Dir.cwd().statFile(g_io, entry.path, .{}) catch {
            any_shrunk = true;
            break;
        };
        const current_size: i64 = @intCast(stat.size);
        if (current_size < entry.file_size) {
            any_shrunk = true;
            break;
        } else if (current_size > entry.file_size) {
            changed.put(allocator, entry.path, .{
                .path = entry.path,
                .file_size = current_size,
                .per_file_cost = entry.per_file_cost,
                .lifetime_cost = entry.lifetime_cost,
                .parsed_size = entry.parsed_size,
            }) catch return null;
        }
    }

    if (any_shrunk) return null;

    if (changed.count() == 0) {
        writeCache(cached.scan, cached.files, now_s, cached.last_full_scan_s, day_start_ms, cached.window_end_ms, cp);
        return .{ .scan = cached.scan, .files = cached.files };
    }

    // If the cached block is null but a window is active, diffScan cannot
    // synthesize a fresh block from per-file diffs alone — fall through to fullScan
    // so the new entries can re-establish it. Without this, block stays null until
    // file_list_ttl_s (5 min) elapses, manifesting as "5h cost shows up late."
    if (cached.window_end_ms != null and cached.scan.block == null) return null;

    var block_diff_cost: f64 = 0;
    var new_files: std.ArrayList(CachedFileEntry) = .empty;
    new_files.ensureTotalCapacityPrecise(allocator, cached.files.len) catch {};
    var global_seen: DedupSet = .empty;

    for (cached.files) |entry| {
        if (changed.get(entry.path)) |ch| {
            var entries: std.ArrayList(TranscriptEntry) = .empty;

            const parsed_bytes = blk: {
                var f = Io.Dir.openFileAbsolute(g_io, ch.path, .{}) catch return null;
                defer f.close(g_io);
                var rbuf: [jsonl_buf_size]u8 = undefined;
                var reader = f.reader(g_io, &rbuf);
                if (ch.parsed_size > 0) {
                    reader.seekTo(@intCast(ch.parsed_size)) catch return null;
                }
                break :blk parseJsonlReader(allocator, allocator, &reader.interface, &entries, &global_seen);
            };

            // Appended lines regressing behind the file's newest counted entry
            // mean history was replayed (session rewind/branch) — duplicates
            // the bounded tail cannot cover. Fall back to a full scan, whose
            // dedup collapses them correctly.
            for (entries.items) |e| {
                if (e.timestamp_ms < entry.last_entry_ts - replay_slack_ms) return null;
            }

            // Streaming messages straddle scan boundaries: the cached cost may
            // include an intermediate snapshot whose finalized line only lands
            // in these appended bytes. The cached tail lets that old
            // contribution be subtracted — a replacement, not a double count.
            // A failed put only degrades to the pre-tail double count.
            var tail_map: std.AutoHashMapUnmanaged(u64, TailEntry) = .empty;
            for (entry.tail) |t| tail_map.put(allocator, t.hash, t) catch {};

            var today_file_diff_cost: f64 = 0;
            var lifetime_diff_cost: f64 = 0;
            var cross_it = global_seen.cross.valueIterator();
            while (cross_it.next()) |c| {
                lifetime_diff_cost += c.cost;
                if (tail_map.get(c.hash)) |o| lifetime_diff_cost -= o.cost;
            }
            var last_ts = entry.last_entry_ts;
            for (entries.items) |e| {
                const cost = entryCost(e);
                const old: ?TailEntry = if (e.dedup_hash != 0) tail_map.get(e.dedup_hash) else null;
                lifetime_diff_cost += cost;
                if (old) |o| {
                    lifetime_diff_cost -= o.cost;
                    if (o.timestamp_ms >= day_start_ms) {
                        today_file_diff_cost -= o.cost;
                    }
                }
                if (e.timestamp_ms >= day_start_ms) {
                    today_file_diff_cost += cost;
                }
                if (e.timestamp_ms > last_ts) last_ts = e.timestamp_ms;
                if (cached.scan.block) |existing_block| {
                    if (old) |o| {
                        if (o.timestamp_ms >= existing_block.start_ms and o.timestamp_ms <= existing_block.end_ms) {
                            block_diff_cost -= o.cost;
                        }
                    }
                    if (e.timestamp_ms >= existing_block.start_ms and e.timestamp_ms <= existing_block.end_ms) {
                        block_diff_cost += cost;
                    }
                }
            }

            new_files.append(allocator, .{
                .path = ch.path,
                .file_size = ch.file_size,
                .per_file_cost = entry.per_file_cost + today_file_diff_cost,
                .lifetime_cost = entry.lifetime_cost + lifetime_diff_cost,
                .parsed_size = ch.parsed_size + parsed_bytes,
                .last_entry_ts = last_ts,
                .tail = buildTail(allocator, entry.tail, &global_seen.cross, entries.items),
            }) catch continue;
        } else {
            new_files.append(allocator, entry) catch continue;
        }
    }

    var new_today_cost: f64 = 0;
    for (new_files.items) |entry| {
        new_today_cost += entry.per_file_cost;
    }

    const block = blk: {
        if (block_diff_cost == 0) break :blk cached.scan.block;
        if (cached.scan.block) |existing_block| {
            const new_block_cost = existing_block.cost + block_diff_cost;
            break :blk BlockInfo{
                .start_ms = existing_block.start_ms,
                .end_ms = existing_block.end_ms,
                .cost = new_block_cost,
                .burn_rate_per_hr = computeBurnRate(new_block_cost, existing_block.start_ms, now_ms),
            };
        }
        break :blk @as(?BlockInfo, null);
    };

    const result = ScanResult{
        .today_cost = new_today_cost,
        .block = block,
    };
    const new_file_entries = new_files.toOwnedSlice(allocator) catch cached.files;
    writeCache(result, new_file_entries, now_s, cached.last_full_scan_s, day_start_ms, cached.window_end_ms, cp);
    return .{ .scan = result, .files = new_file_entries };
}

fn fullScan(allocator: std.mem.Allocator, projects_path: []const u8, now_ms: i64, now_s: i64, day_start_ms: i64, resets_at_ms: ?i64, cp: []const u8) ScanOutput {
    const file_infos = collectTranscriptFiles(allocator, projects_path, now_ms);
    var all_entries: std.ArrayList(TranscriptEntry) = .empty;
    var cache_files: std.ArrayList(CachedFileEntry) = .empty;
    cache_files.ensureTotalCapacityPrecise(allocator, file_infos.len) catch {};
    var total_today_cost: f64 = 0;

    var tmp_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer tmp_arena.deinit();
    var global_seen: DedupSet = .empty;

    for (file_infos) |fi| {
        _ = tmp_arena.reset(.retain_capacity);
        const tmp = tmp_arena.allocator();

        var f = Io.Dir.openFileAbsolute(g_io, fi.path, .{}) catch continue;
        defer f.close(g_io);
        var stack_buf: [jsonl_buf_size]u8 = undefined;
        const rbuf = jsonlReadBuf(tmp, fi.size, &stack_buf);
        var reader = f.readerStreaming(g_io, rbuf);

        var file_entries: std.ArrayList(TranscriptEntry) = .empty;
        const parsed_size = parseJsonlReader(tmp, allocator, &reader.interface, &file_entries, &global_seen);

        const start_idx = all_entries.items.len;
        for (file_entries.items) |entry| {
            all_entries.append(allocator, entry) catch continue;
        }

        const new_items = all_entries.items[start_idx..];
        var per_cost: f64 = 0;
        var lifetime_cost = global_seen.crossCostSum();
        var last_ts: i64 = 0;
        for (new_items) |entry| {
            const cost = entryCost(entry);
            lifetime_cost += cost;
            if (entry.timestamp_ms >= day_start_ms) per_cost += cost;
            if (entry.timestamp_ms > last_ts) last_ts = entry.timestamp_ms;
        }
        total_today_cost += per_cost;
        cache_files.append(allocator, .{
            .path = fi.path,
            .file_size = fi.size,
            .per_file_cost = per_cost,
            .lifetime_cost = lifetime_cost,
            .parsed_size = parsed_size,
            .last_entry_ts = last_ts,
            .tail = buildTail(allocator, &.{}, &global_seen.cross, new_items),
        }) catch continue;
    }

    const result = ScanResult{
        .today_cost = total_today_cost,
        .block = computeBlock(all_entries.items, now_ms, resets_at_ms),
    };
    const cf = cache_files.toOwnedSlice(allocator) catch &.{};
    writeCache(result, cf, now_s, now_s, day_start_ms, resets_at_ms, cp);
    return .{ .scan = result, .files = cf };
}

// ============================================================
// Tests
// ============================================================

test "identifyActiveBlock empty entries" {
    var entries = [_]TranscriptEntry{};
    try std.testing.expectEqual(@as(?BlockInfo, null), identifyActiveBlock(&entries, 1000));
}

test "identifyActiveBlock single entry" {
    const now_ms: i64 = 1700000000 * 1000;
    var entries = [_]TranscriptEntry{
        .{ .timestamp_ms = now_ms - 60000, .model = "claude-sonnet-4-5-20250929", .usage = .{ .input_tokens = 1000, .output_tokens = 500 } },
    };
    const block = identifyActiveBlock(&entries, now_ms);
    try std.testing.expect(block != null);
    try std.testing.expect(block.?.cost > 0);
    try std.testing.expect(block.?.start_ms <= entries[0].timestamp_ms);
}

test "identifyActiveBlock gap detection" {
    const base_ms: i64 = 1700000000 * 1000;
    const gap = block_duration_ms + 1000;
    var entries = [_]TranscriptEntry{
        .{ .timestamp_ms = base_ms, .model = "claude-sonnet-4-5-20250929", .usage = .{ .input_tokens = 1000, .output_tokens = 500 } },
        .{ .timestamp_ms = base_ms + gap, .model = "claude-sonnet-4-5-20250929", .usage = .{ .input_tokens = 2000, .output_tokens = 1000 } },
    };
    const now_ms = base_ms + gap + 60000;
    const block = identifyActiveBlock(&entries, now_ms);
    try std.testing.expect(block != null);
    try std.testing.expect(block.?.start_ms >= base_ms + gap - 3600 * 1000);
}

test "parseJsonlContent global dedup across files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var global_seen = DedupSet.empty;

    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"id":"msg_001","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":500}},"requestId":"req_001"}
    ;

    var entries1: std.ArrayList(TranscriptEntry) = .empty;
    parseJsonlContent(alloc, alloc, line, &entries1, &global_seen);
    try std.testing.expectEqual(@as(usize, 1), entries1.items.len);

    var entries2: std.ArrayList(TranscriptEntry) = .empty;
    parseJsonlContent(alloc, alloc, line, &entries2, &global_seen);
    try std.testing.expectEqual(@as(usize, 0), entries2.items.len);
}

test "parseJsonlContent per-file dedup still works" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var seen = DedupSet.empty;

    const content =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"id":"msg_001","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":500}},"requestId":"req_001"}
        \\
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"id":"msg_001","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":500}},"requestId":"req_001"}
    ;

    var entries: std.ArrayList(TranscriptEntry) = .empty;
    parseJsonlContent(alloc, alloc, content, &entries, &seen);
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);
}

test "parseJsonlContent same-file duplicate keeps the last usage snapshot" {
    // Streaming writes several lines per (msg_id, requestId); intermediate
    // lines carry a placeholder output_tokens and only the final line the
    // real count, so dedup must keep the last snapshot.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var seen = DedupSet.empty;

    const content =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"id":"msg_001","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":6}},"requestId":"req_001"}
        \\{"timestamp":"2025-06-15T10:00:01Z","message":{"id":"msg_001","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":6}},"requestId":"req_001"}
        \\{"timestamp":"2025-06-15T10:00:02Z","message":{"id":"msg_001","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":751}},"requestId":"req_001"}
    ;

    var entries: std.ArrayList(TranscriptEntry) = .empty;
    parseJsonlContent(alloc, alloc, content, &entries, &seen);
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);
    try std.testing.expectEqual(@as(i64, 751), entries.items[0].usage.output_tokens);
}

test "parseJsonlContent same-file invalid duplicate does not clobber entry" {
    // A duplicate line missing usage/timestamp must keep the existing entry.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var seen = DedupSet.empty;

    const content =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"id":"msg_001","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":500}},"requestId":"req_001"}
        \\{"message":{"id":"msg_001","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1,"output_tokens":1}},"requestId":"req_001"}
    ;

    var entries: std.ArrayList(TranscriptEntry) = .empty;
    parseJsonlContent(alloc, alloc, content, &entries, &seen);
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);
    try std.testing.expectEqual(@as(i64, 500), entries.items[0].usage.output_tokens);
}

test "parseJsonlContent cross-file duplicate keeps the first file's entry" {
    // A duplicate key in a different entries list (copied session file) must
    // not touch the first list's entry, even with differing usage.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var global_seen = DedupSet.empty;

    const line1 =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"id":"msg_001","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":500}},"requestId":"req_001"}
    ;
    const line2 =
        \\{"timestamp":"2025-06-15T10:00:01Z","message":{"id":"msg_001","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":999}},"requestId":"req_001"}
    ;

    var entries1: std.ArrayList(TranscriptEntry) = .empty;
    parseJsonlContent(alloc, alloc, line1, &entries1, &global_seen);
    try std.testing.expectEqual(@as(usize, 1), entries1.items.len);

    var entries2: std.ArrayList(TranscriptEntry) = .empty;
    parseJsonlContent(alloc, alloc, line2, &entries2, &global_seen);
    try std.testing.expectEqual(@as(usize, 0), entries2.items.len);
    try std.testing.expectEqual(@as(i64, 500), entries1.items[0].usage.output_tokens);
}

test "parseJsonlContent no dedup without ids" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var seen = DedupSet.empty;

    const content =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":500}}}
        \\
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":500}}}
    ;

    var entries: std.ArrayList(TranscriptEntry) = .empty;
    parseJsonlContent(alloc, alloc, content, &entries, &seen);
    try std.testing.expectEqual(@as(usize, 2), entries.items.len);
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
    const tail = [_]TailEntry{
        .{ .hash = 0xDEADBEEF, .timestamp_ms = 1699990000000, .cost = 0.125 },
        .{ .hash = 0xCAFEBABE, .timestamp_ms = 1699990005000, .cost = 2.5 },
    };
    const files = [_]CachedFileEntry{
        .{ .path = "/tmp/test/file1.jsonl", .file_size = 4096, .per_file_cost = 3.21, .parsed_size = 4096, .last_entry_ts = 1699990005000, .tail = &tail },
        .{ .path = "/tmp/test/file2.jsonl", .file_size = 8192, .per_file_cost = 9.12, .parsed_size = 8000 },
    };
    const now_s: i64 = 1700000000;
    const last_full_scan_s: i64 = 1699999900;
    const day_start_ms: i64 = 1699920000000;
    const window_end_ms: i64 = 19000000;

    try serializeCacheBytes(&aw.writer, scan, &files, now_s, last_full_scan_s, day_start_ms, window_end_ms);

    const result = parseCacheBytes(std.testing.allocator, aw.writer.buffered()) orelse
        return error.TestUnexpectedResult;
    defer std.testing.allocator.free(result.files);
    defer for (result.files) |f| std.testing.allocator.free(f.tail);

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
    try std.testing.expectApproxEqAbs(@as(f64, 3.21), result.files[0].per_file_cost, 1e-10);
    try std.testing.expectEqual(@as(i64, 4096), result.files[0].parsed_size);
    try std.testing.expectEqualStrings("/tmp/test/file2.jsonl", result.files[1].path);
    try std.testing.expectEqual(@as(i64, 8192), result.files[1].file_size);
    try std.testing.expectEqual(@as(i64, 8000), result.files[1].parsed_size);

    try std.testing.expectEqual(@as(i64, 1699990005000), result.files[0].last_entry_ts);
    try std.testing.expectEqual(@as(i64, 0), result.files[1].last_entry_ts);
    try std.testing.expectEqual(@as(usize, 2), result.files[0].tail.len);
    try std.testing.expectEqual(@as(u64, 0xDEADBEEF), result.files[0].tail[0].hash);
    try std.testing.expectEqual(@as(i64, 1699990000000), result.files[0].tail[0].timestamp_ms);
    try std.testing.expectApproxEqAbs(@as(f64, 0.125), result.files[0].tail[0].cost, 1e-10);
    try std.testing.expectEqual(@as(u64, 0xCAFEBABE), result.files[0].tail[1].hash);
    try std.testing.expectApproxEqAbs(@as(f64, 2.5), result.files[0].tail[1].cost, 1e-10);
    try std.testing.expectEqual(@as(usize, 0), result.files[1].tail.len);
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
    writeCache(.{ .today_cost = 1.0 }, &.{}, 100, 100, 0, null, cp);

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

    const inside = TranscriptEntry{ .timestamp_ms = window_start + 60000, .model = "claude-sonnet-4-5-20250929", .usage = .{ .input_tokens = 1000, .output_tokens = 500 } };
    const outside = TranscriptEntry{ .timestamp_ms = window_start - 3600 * 1000, .model = "claude-sonnet-4-5-20250929", .usage = .{ .input_tokens = 5000, .output_tokens = 2000 } };
    var entries = [_]TranscriptEntry{ outside, inside };

    const block = computeBlockFromWindow(&entries, window_start, window_end, now_ms);
    try std.testing.expect(block != null);

    const p = pricing.findPricing("claude-sonnet-4-5-20250929").?;
    const expected_cost = pricing.calculateEntryCost(p, inside.usage);
    try std.testing.expectApproxEqAbs(expected_cost, block.?.cost, 1e-10);
    try std.testing.expectEqual(window_start, block.?.start_ms);
    try std.testing.expectEqual(window_end, block.?.end_ms);
    try std.testing.expect(block.?.burn_rate_per_hr > 0);
}

test "computeBlockFromWindow empty window" {
    const window_start: i64 = 1700000000 * 1000;
    const window_end: i64 = window_start + block_duration_ms;
    const now_ms: i64 = window_start + 60000;

    var entries = [_]TranscriptEntry{
        .{ .timestamp_ms = window_start - 3600 * 1000, .model = "claude-sonnet-4-5-20250929", .usage = .{ .input_tokens = 1000, .output_tokens = 500 } },
    };
    const block = computeBlockFromWindow(&entries, window_start, window_end, now_ms);
    try std.testing.expectEqual(@as(?BlockInfo, null), block);
}

test "computeBlock with resets_at_ms uses window" {
    const now_ms: i64 = (time.daysFromCivil(2025, 6, 15) * 86400 + 12 * 3600) * 1000;
    const resets_at_ms: i64 = now_ms + 3 * 3600 * 1000; // resets 3h from now
    const window_start = resets_at_ms - block_duration_ms; // started 2h ago

    const in_window = TranscriptEntry{
        .timestamp_ms = now_ms - 1 * 3600 * 1000, // 1h ago, within window
        .model = "claude-sonnet-4-5-20250929",
        .usage = .{ .input_tokens = 1000, .output_tokens = 500 },
    };
    const outside_window = TranscriptEntry{
        .timestamp_ms = window_start - 1 * 3600 * 1000, // before window
        .model = "claude-sonnet-4-5-20250929",
        .usage = .{ .input_tokens = 5000, .output_tokens = 2000 },
    };

    var entries = [_]TranscriptEntry{ outside_window, in_window };
    const block = computeBlock(&entries, now_ms, resets_at_ms) orelse return error.TestUnexpectedResult;

    try std.testing.expectEqual(window_start, block.start_ms);
    try std.testing.expectEqual(resets_at_ms, block.end_ms);

    const p = pricing.findPricing("claude-sonnet-4-5-20250929").?;
    const expected_cost = pricing.calculateEntryCost(p, in_window.usage);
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
    var seen = DedupSet.empty;
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    // Contains "input_tokens" but is not valid JSON
    parseJsonlContent(alloc, alloc, "{broken input_tokens}", &entries, &seen);
    try std.testing.expectEqual(@as(usize, 0), entries.items.len);
}

test "parseJsonlContent skips entry without timestamp" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var seen = DedupSet.empty;
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"message":{"model":"claude-sonnet-4-5","usage":{"input_tokens":100,"output_tokens":50}}}
    ;
    parseJsonlContent(alloc, alloc, line, &entries, &seen);
    try std.testing.expectEqual(@as(usize, 0), entries.items.len);
}

test "parseJsonlContent skips entry without usage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var seen = DedupSet.empty;
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    // Has timestamp and message but no usage (and "input_tokens" in another field to pass the prefix filter)
    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-sonnet-4-5"},"note":"input_tokens"}
    ;
    parseJsonlContent(alloc, alloc, line, &entries, &seen);
    try std.testing.expectEqual(@as(usize, 0), entries.items.len);
}

test "parseJsonlContent model fallback to unknown" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var seen = DedupSet.empty;
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    // No model field in message
    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"usage":{"input_tokens":100,"output_tokens":50}}}
    ;
    parseJsonlContent(alloc, alloc, line, &entries, &seen);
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

    var seen = DedupSet.empty;
    var entries: std.ArrayList(TranscriptEntry) = .empty;
    const parsed = parseJsonlReader(alloc, alloc, &reader.interface, &entries, &seen);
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
            .{ .path = path, .file_size = file_size, .per_file_cost = 5.0, .parsed_size = file_size },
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
            .{ .path = path, .file_size = 99999, .per_file_cost = 5.0, .parsed_size = 99999 },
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
            .{ .path = try tree.path("nonexistent.jsonl"), .file_size = 100, .per_file_cost = 5.0, .parsed_size = 100 },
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
            .{ .path = path, .file_size = old_size, .per_file_cost = 1.0, .parsed_size = old_size },
        },
        .write_time_s = now_s - 10,
        .last_full_scan_s = now_s - 100,
        .day_start_ms = day_start_ms,
    };

    const result = diffScan(alloc, cached, now_ms, now_s, day_start_ms, try tree.path("cache.bin"));
    try std.testing.expect(result != null);
    try std.testing.expect(result.?.scan.today_cost > 1.0);
}

test "diffScan total_diff_cost zero preserves cached block" {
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

    const cached_block = BlockInfo{ .start_ms = now_ms - 3600 * 1000, .end_ms = now_ms + 4 * 3600 * 1000, .cost = 2.5, .burn_rate_per_hr = 1.0 };
    const cached = CacheResult{
        .scan = .{ .today_cost = 3.0, .block = cached_block },
        .files = &[_]CachedFileEntry{
            .{ .path = path, .file_size = old_size, .per_file_cost = 3.0, .parsed_size = old_size },
        },
        .write_time_s = now_s - 10,
        .last_full_scan_s = now_s - 100,
        .day_start_ms = day_start_ms,
    };

    const result = diffScan(alloc, cached, now_ms, now_s, day_start_ms, try tree.path("cache.bin"));
    try std.testing.expect(result != null);
    try std.testing.expect(result.?.scan.block != null);
    try std.testing.expectApproxEqAbs(@as(f64, 2.5), result.?.scan.block.?.cost, 1e-10);
}

test "diffScan falls through to fullScan when cached block is null and new entries arrive inside a known window" {
    // Reproduces the "5h block displayed late after window reset" bug:
    // When a fresh 5h window begins with no in-window entries, computeBlockFromWindow
    // caches block=null. Once a new entry is appended to the transcript, diffScan
    // must not silently keep block=null — return null so the caller re-runs fullScan
    // and can re-establish the block from the new entry.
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
            .{ .path = path, .file_size = old_size, .per_file_cost = 0.0, .parsed_size = old_size },
        },
        .write_time_s = now_s - 60,
        .last_full_scan_s = now_s - 60,
        .day_start_ms = day_start_ms,
        .window_end_ms = resets_at_ms,
    };

    try std.testing.expectEqual(
        @as(?ScanOutput, null),
        diffScan(alloc, cached, now_ms, now_s, day_start_ms, try tree.path("cache.bin")),
    );
}

test "diffScan keeps cached null block when no files changed (no false fullScan)" {
    // Guard against over-eager fallback: when the window is empty AND nothing changed,
    // diffScan should still return the cached result (block=null) rather than triggering
    // a useless fullScan. Only new entries warrant falling through.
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
            .{ .path = path, .file_size = file_size, .per_file_cost = 0.0, .parsed_size = file_size },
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
    _ = benchFullScan(std.testing.io, alloc, projects, now_ms, day_start_ms, cp);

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
    // original placeholder — the tail is updated by the diff scan too.
    try createTmpFile(file_path, placeholder ++ "\n" ++ final ++ "\n" ++ final2 ++ "\n");
    const cached2 = readCache(alloc, cp) orelse return error.TestUnexpectedResult;
    const result2 = diffScan(alloc, cached2, now_ms, now_s, day_start_ms, cp) orelse
        return error.TestUnexpectedResult;
    const expected2 = pricing.calculateEntryCost(p, .{ .input_tokens = 100_000, .output_tokens = 2000 });
    try std.testing.expectApproxEqAbs(expected2, result2.scan.today_cost, 1e-9);
}

test "diffScan replaces snapshot even when many messages interleave before finalization" {
    // The finalized streaming line can land after more than tail_max other
    // unique messages within one scan. Keep-last overwrites the placeholder's
    // slot in place, so the tail must select by recency (timestamp), not by
    // slot position — otherwise the message drops out of the tail and the
    // next diff scan double-counts its following snapshot.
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
    // Placeholder snapshot of msg_x, then tail_max + 1 unique fillers, then
    // the finalized snapshot of msg_x — all within the first scan.
    try content.writer.writeAll(
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"id":"msg_x","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":100000,"output_tokens":6}},"requestId":"req_x"}
        \\
    );
    for (0..tail_max + 1) |i| {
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
    _ = benchFullScan(std.testing.io, alloc, projects, now_ms, day_start_ms, cp);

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
    const expected = @as(f64, @floatFromInt(tail_max + 1)) * filler + x_final;
    try std.testing.expectApproxEqAbs(expected, result.scan.today_cost, 1e-9);
}

test "diffScan falls back to fullScan when appended lines replay old history" {
    // A session rewind/branch re-appends already-counted messages verbatim,
    // with their original (old) timestamps — arbitrarily far beyond any
    // bounded tail. diffScan must detect the timestamp regression and return
    // null so the caller re-runs fullScan, whose dedup collapses the replay.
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
    _ = benchFullScan(std.testing.io, alloc, projects, now_ms, day_start_ms, cp);

    // Replay of m1 appended verbatim: its timestamp regresses 5 minutes below
    // the file's last counted entry.
    try createTmpFile(file_path, m1 ++ "\n" ++ m2 ++ "\n" ++ m1 ++ "\n");
    const cached = readCache(alloc, cp) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(
        @as(?ScanOutput, null),
        diffScan(alloc, cached, now_ms, now_s, day_start_ms, cp),
    );

    // The fullScan fallback collapses the replayed line via dedup.
    const p = pricing.findPricing("claude-sonnet-4-5-20250929").?;
    const expected = pricing.calculateEntryCost(p, .{ .input_tokens = 100_000, .output_tokens = 500 }) +
        pricing.calculateEntryCost(p, .{ .input_tokens = 2000, .output_tokens = 300 });
    const rescanned = benchFullScan(std.testing.io, alloc, projects, now_ms, day_start_ms, cp);
    try std.testing.expectApproxEqAbs(expected, rescanned.today_cost, 1e-9);
}

// --- parseJsonlContent fast mode ---

test "parseJsonlContent parses speed fast" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var seen = DedupSet.empty;
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-opus-4-6","usage":{"input_tokens":100,"output_tokens":50,"speed":"fast"}}}
    ;
    parseJsonlContent(alloc, alloc, line, &entries, &seen);
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);
    try std.testing.expect(entries.items[0].usage.is_fast);
}

test "parseJsonlContent opus 4.8 fast flows through entryCost at fast rates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var seen = DedupSet.empty;
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-opus-4-8","usage":{"input_tokens":100,"output_tokens":50,"speed":"fast"}}}
    ;
    parseJsonlContent(alloc, alloc, line, &entries, &seen);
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
    var seen = DedupSet.empty;
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-opus-4-6","usage":{"input_tokens":100,"output_tokens":50,"speed":"standard"}}}
    ;
    parseJsonlContent(alloc, alloc, line, &entries, &seen);
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);
    try std.testing.expect(!entries.items[0].usage.is_fast);
}

test "parseJsonlContent no speed field is false" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var seen = DedupSet.empty;
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"model":"claude-opus-4-6","usage":{"input_tokens":100,"output_tokens":50}}}
    ;
    parseJsonlContent(alloc, alloc, line, &entries, &seen);
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);
    try std.testing.expect(!entries.items[0].usage.is_fast);
}

// --- identifyActiveBlock boundary conditions ---

test "identifyActiveBlock identical timestamps" {
    const now_ms: i64 = 1700000000 * 1000;
    const ts = now_ms - 60000;
    var entries = [_]TranscriptEntry{
        .{ .timestamp_ms = ts, .model = "claude-sonnet-4-5-20250929", .usage = .{ .input_tokens = 1000, .output_tokens = 500 } },
        .{ .timestamp_ms = ts, .model = "claude-sonnet-4-5-20250929", .usage = .{ .input_tokens = 2000, .output_tokens = 1000 } },
    };
    const block = identifyActiveBlock(&entries, now_ms);
    try std.testing.expect(block != null);
    // Both entries in same block, costs should be combined
    const p = pricing.findPricing("claude-sonnet-4-5-20250929").?;
    const expected = pricing.calculateEntryCost(p, entries[0].usage) + pricing.calculateEntryCost(p, entries[1].usage);
    try std.testing.expectApproxEqAbs(expected, block.?.cost, 1e-10);
}

test "identifyActiveBlock exactly at block duration stays in block" {
    const base_ms: i64 = 1700000000 * 1000;
    const floored_base = time.floorToHourMs(base_ms);
    // Entry at exactly block_duration_ms from floored start → still in block (> not >=)
    var entries = [_]TranscriptEntry{
        .{ .timestamp_ms = base_ms, .model = "claude-sonnet-4-5-20250929", .usage = .{ .input_tokens = 1000, .output_tokens = 500 } },
        .{ .timestamp_ms = floored_base + block_duration_ms, .model = "claude-sonnet-4-5-20250929", .usage = .{ .input_tokens = 2000, .output_tokens = 1000 } },
    };
    const now_ms = floored_base + block_duration_ms + 60000;
    const block = identifyActiveBlock(&entries, now_ms);
    try std.testing.expect(block != null);
    // Both entries should be in the same block since condition is `>`
    const p = pricing.findPricing("claude-sonnet-4-5-20250929").?;
    const expected = pricing.calculateEntryCost(p, entries[0].usage) + pricing.calculateEntryCost(p, entries[1].usage);
    try std.testing.expectApproxEqAbs(expected, block.?.cost, 1e-10);
}

test "identifyActiveBlock reverse order input sorted correctly" {
    const now_ms: i64 = 1700000000 * 1000;
    var entries = [_]TranscriptEntry{
        .{ .timestamp_ms = now_ms - 30000, .model = "claude-sonnet-4-5-20250929", .usage = .{ .input_tokens = 2000, .output_tokens = 1000 } },
        .{ .timestamp_ms = now_ms - 60000, .model = "claude-sonnet-4-5-20250929", .usage = .{ .input_tokens = 1000, .output_tokens = 500 } },
    };
    const block = identifyActiveBlock(&entries, now_ms);
    try std.testing.expect(block != null);
    // After sort, first entry timestamp should be the earlier one
    try std.testing.expect(entries[0].timestamp_ms < entries[1].timestamp_ms);
}

test "identifyActiveBlock now_ms before entries clamps elapsed" {
    const entry_ms: i64 = 1700000000 * 1000;
    const now_ms: i64 = entry_ms - 120000; // now is before entries
    var entries = [_]TranscriptEntry{
        .{ .timestamp_ms = entry_ms, .model = "claude-sonnet-4-5-20250929", .usage = .{ .input_tokens = 1000, .output_tokens = 500 } },
    };
    const block = identifyActiveBlock(&entries, now_ms);
    try std.testing.expect(block != null);
    // elapsed clamped to 60000 → burn_rate = cost / 1min * 60
    try std.testing.expect(block.?.burn_rate_per_hr > 0);
}

test "identifyActiveBlock multiple gaps picks last block" {
    const base_ms: i64 = 1700000000 * 1000;
    const gap = block_duration_ms + 1000;
    var entries = [_]TranscriptEntry{
        .{ .timestamp_ms = base_ms, .model = "claude-sonnet-4-5-20250929", .usage = .{ .input_tokens = 1000, .output_tokens = 500 } },
        .{ .timestamp_ms = base_ms + gap, .model = "claude-sonnet-4-5-20250929", .usage = .{ .input_tokens = 2000, .output_tokens = 1000 } },
        .{ .timestamp_ms = base_ms + 2 * gap, .model = "claude-sonnet-4-5-20250929", .usage = .{ .input_tokens = 3000, .output_tokens = 1500 } },
    };
    const now_ms = base_ms + 2 * gap + 60000;
    const block = identifyActiveBlock(&entries, now_ms);
    try std.testing.expect(block != null);
    // Only the last entry should be in the block
    const p = pricing.findPricing("claude-sonnet-4-5-20250929").?;
    const expected = pricing.calculateEntryCost(p, .{ .input_tokens = 3000, .output_tokens = 1500 });
    try std.testing.expectApproxEqAbs(expected, block.?.cost, 1e-10);
}

// --- computeBlockFromWindow boundary conditions ---

test "computeBlockFromWindow entry exactly at window_start" {
    const window_start: i64 = 1700000000 * 1000;
    const window_end: i64 = window_start + block_duration_ms;
    const now_ms: i64 = window_start + 2 * 3600 * 1000;

    var entries = [_]TranscriptEntry{
        .{ .timestamp_ms = window_start, .model = "claude-sonnet-4-5-20250929", .usage = .{ .input_tokens = 1000, .output_tokens = 500 } },
    };
    const block = computeBlockFromWindow(&entries, window_start, window_end, now_ms);
    try std.testing.expect(block != null);
    try std.testing.expect(block.?.cost > 0);
}

test "computeBlockFromWindow entry exactly at window_end" {
    const window_start: i64 = 1700000000 * 1000;
    const window_end: i64 = window_start + block_duration_ms;
    const now_ms: i64 = window_end + 60000;

    var entries = [_]TranscriptEntry{
        .{ .timestamp_ms = window_end, .model = "claude-sonnet-4-5-20250929", .usage = .{ .input_tokens = 1000, .output_tokens = 500 } },
    };
    const block = computeBlockFromWindow(&entries, window_start, window_end, now_ms);
    try std.testing.expect(block != null);
    try std.testing.expect(block.?.cost > 0);
}

test "computeBlockFromWindow now_ms before window clamps elapsed" {
    const window_start: i64 = 1700000000 * 1000;
    const window_end: i64 = window_start + block_duration_ms;
    const now_ms: i64 = window_start - 60000; // before window

    var entries = [_]TranscriptEntry{
        .{ .timestamp_ms = window_start + 1000, .model = "claude-sonnet-4-5-20250929", .usage = .{ .input_tokens = 1000, .output_tokens = 500 } },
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
    var entries = [_]TranscriptEntry{
        .{ .timestamp_ms = resets_at_ms - 2 * block_duration_ms, .model = "claude-sonnet-4-5-20250929", .usage = .{ .input_tokens = 1000, .output_tokens = 500 } },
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

    const result = benchFullScan(std.testing.io, alloc, projects, now_ms, day_start_ms, try tree.path("cache.bin"));
    const p = pricing.findPricing("claude-sonnet-4-5-20250929").?;
    const one = pricing.calculateEntryCost(p, .{ .input_tokens = 1000, .output_tokens = 500 });
    try std.testing.expectApproxEqAbs(2 * one, result.today_cost, 1e-10);
}

// --- parseCacheBytes corruption ---

fn findCachedFile(files: []const CachedFileEntry, path: []const u8) ?CachedFileEntry {
    for (files) |f| {
        if (mem.eql(u8, f.path, path)) return f;
    }
    return null;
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
    const result = benchFullScan(std.testing.io, alloc, projects, now_ms, day_start_ms, cp);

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
    try std.testing.expectApproxEqAbs(a.lifetime_cost, parseFileLifetimeCost(std.testing.io, alloc, a_path).?.cost, 1e-12);
    try std.testing.expectApproxEqAbs(b.lifetime_cost, parseFileLifetimeCost(std.testing.io, alloc, b_path).?.cost, 1e-12);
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
    _ = benchFullScan(std.testing.io, alloc, projects, now_ms, day_start_ms, cp);
    try createTmpFile(file_path, yesterday ++ "\n" ++ placeholder ++ "\n" ++ final ++ "\n");
    const cached = readCache(alloc, cp) orelse return error.TestUnexpectedResult;
    const result = diffScan(alloc, cached, now_ms, now_s, day_start_ms, cp) orelse
        return error.TestUnexpectedResult;

    const p = pricing.findPricing("claude-sonnet-4-5-20250929").?;
    const expected = pricing.calculateEntryCost(p, .{ .input_tokens = 1000, .output_tokens = 100 }) +
        pricing.calculateEntryCost(p, .{ .input_tokens = 100_000, .output_tokens = 751 });
    const entry = findCachedFile(result.files, file_path) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(expected, entry.lifetime_cost, 1e-9);
    try std.testing.expectApproxEqAbs(expected, parseFileLifetimeCost(std.testing.io, alloc, file_path).?.cost, 1e-9);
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
    _ = benchFullScan(std.testing.io, alloc, projects, now_ms, day_start_ms, cp);

    // Directory order decides which file owns the message; the finalized
    // line goes to the other one, where it was a cross-file duplicate.
    const cached = readCache(alloc, cp) orelse return error.TestUnexpectedResult;
    const a = findCachedFile(cached.files, a_path) orelse return error.TestUnexpectedResult;
    const cross_path = if (a.per_file_cost == 0) a_path else b_path;
    try createTmpFile(cross_path, placeholder ++ "\n" ++ final ++ "\n");

    const result = diffScan(alloc, cached, now_ms, now_s, day_start_ms, cp) orelse
        return error.TestUnexpectedResult;
    const p = pricing.findPricing("claude-sonnet-4-5-20250929").?;
    const expected = pricing.calculateEntryCost(p, .{ .input_tokens = 100_000, .output_tokens = 751 });
    const entry = findCachedFile(result.files, cross_path) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(expected, entry.lifetime_cost, 1e-9);
    try std.testing.expectApproxEqAbs(parseFileLifetimeCost(std.testing.io, alloc, cross_path).?.cost, entry.lifetime_cost, 1e-9);
    // today held the owner's placeholder; the finalized line replaces it.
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
        _ = benchFullScan(io, alloc, projects, full_scan_ms, day_start_ms, cp);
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
    const full = benchFullScan(io, alloc, projects, now_ms + 2000, day_start_ms, cp);
    try std.testing.expectApproxEqAbs(0.60, full.today_cost, 1e-12);
    try std.testing.expectApproxEqAbs(full.today_cost, resumed.scan.today_cost, 1e-12);
}

test "cache partial file entries truncated" {
    const Writer = std.Io.Writer;
    var aw: Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    const scan = ScanResult{ .today_cost = 1.0 };
    const files = [_]CachedFileEntry{
        .{ .path = "/tmp/f1.jsonl", .file_size = 100, .per_file_cost = 0.5, .parsed_size = 100 },
        .{ .path = "/tmp/f2.jsonl", .file_size = 200, .per_file_cost = 0.5, .parsed_size = 200 },
    };
    const day_start_ms: i64 = 1699920000000;
    try serializeCacheBytes(&aw.writer, scan, &files, 100, 100, day_start_ms, null);

    const full_data = aw.writer.buffered();
    // Truncate after first file entry (2 path_len + path + 40 fixed fields +
    // 2 tail_len with empty tail) + partial second entry
    const truncated_len = cache_header_size + 2 + "/tmp/f1.jsonl".len + 40 + 2 + 5;
    const result = parseCacheBytes(std.testing.allocator, full_data[0..truncated_len]) orelse
        return error.TestUnexpectedResult;
    defer std.testing.allocator.free(result.files);
    try std.testing.expectEqual(@as(usize, 1), result.files.len);
}

test "cache path length zero roundtrip" {
    const Writer = std.Io.Writer;
    var aw: Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    const scan = ScanResult{ .today_cost = 0.5 };
    const files = [_]CachedFileEntry{
        .{ .path = "", .file_size = 0, .per_file_cost = 0, .parsed_size = 0 },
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
    var seen = DedupSet.empty;
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"parentUuid":"par-1","isSidechain":false,"userType":"external","cwd":"/tmp","sessionId":"ses-1","version":"2.0.0","type":"assistant","uuid":"uid-1","timestamp":"2025-06-15T10:00:00Z","requestId":"req-1","message":{"id":"msg-1","type":"message","role":"assistant","model":"claude-sonnet-4-5-20250929","content":[{"type":"text","text":"hello with } and ] and \"quoted\""},{"type":"tool_use","id":"toolu-1","name":"Edit","input":{"path":"/x","old":"a","new":"b"}}],"stop_reason":"end_turn","stop_sequence":null,"usage":{"input_tokens":1234,"output_tokens":567,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}
    ;
    parseJsonlContent(alloc, alloc, line, &entries, &seen);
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
        var seen = DedupSet.empty;
        var entries: std.ArrayList(TranscriptEntry) = .empty;
        parseJsonlContent(alloc, alloc, c.line, &entries, &seen);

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
    var seen = DedupSet.empty;
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5","usage":{"input_tokens":4,"output_tokens":1198,"cache_read_input_tokens":171260,"cache_creation_input_tokens":5628,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":5628},"iterations":[{"input_tokens":2,"output_tokens":561,"cache_read_input_tokens":82816,"cache_creation_input_tokens":5628,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":5628},"type":"message"},{"input_tokens":90249,"output_tokens":15417,"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":0},"type":"advisor_message","model":"claude-fable-5"}],"speed":"standard"}}}
    ;
    parseJsonlContent(alloc, alloc, line, &entries, &seen);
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
    var seen = DedupSet.empty;
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":20,"cache_read_input_tokens":100,"cache_creation_input_tokens":0,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":0},"iterations":[{"input_tokens":10,"output_tokens":20,"cache_read_input_tokens":100,"cache_creation_input_tokens":0,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":0},"type":"message"}]}}}
    ;
    parseJsonlContent(alloc, alloc, line, &entries, &seen);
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
    var seen = DedupSet.empty;
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    // Outer nested cache_creation holds only the first iteration's breakdown
    // (5628) while the aggregate holds the true total (7819).
    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5","usage":{"input_tokens":4,"output_tokens":1198,"cache_read_input_tokens":0,"cache_creation_input_tokens":7819,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":5628},"iterations":[{"input_tokens":2,"output_tokens":561,"cache_creation_input_tokens":5628,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":5628},"type":"message"},{"input_tokens":2,"output_tokens":637,"cache_creation_input_tokens":2191,"cache_creation":{"ephemeral_5m_input_tokens":2191,"ephemeral_1h_input_tokens":0},"type":"message"}]}}}
    ;
    parseJsonlContent(alloc, alloc, line, &entries, &seen);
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
        var seen = DedupSet.empty;
        var entries: std.ArrayList(TranscriptEntry) = .empty;
        parseJsonlContent(alloc, alloc, c.line, &entries, &seen);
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
    var seen = DedupSet.empty;
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5","usage":{"input_tokens":4,"output_tokens":10,"iterations":[{"input_tokens":1000,"output_tokens":200,"type":"advisor_message","model":"claude-fable-5"},{"input_tokens":3000,"output_tokens":400,"type":"advisor_message","model":"claude-opus-5"}]}}}
    ;
    parseJsonlContent(alloc, alloc, line, &entries, &seen);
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
    var seen = DedupSet.empty;
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    // The unknown element carries no tokens, so the message sum still equals
    // the aggregate — the fallback must come from the unknown `type` itself.
    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5","usage":{"input_tokens":4,"output_tokens":10,"cache_creation_input_tokens":7819,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":5628},"iterations":[{"input_tokens":2,"output_tokens":5,"cache_creation_input_tokens":7819,"cache_creation":{"ephemeral_5m_input_tokens":2191,"ephemeral_1h_input_tokens":5628},"type":"message"},{"input_tokens":0,"output_tokens":0,"type":"future_message","model":"claude-fable-5"}]}}}
    ;
    parseJsonlContent(alloc, alloc, line, &entries, &seen);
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
    var seen = DedupSet.empty;
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"r1","message":{"id":"m1","model":"some-future-model","usage":{"input_tokens":4,"output_tokens":10,"iterations":[{"input_tokens":1000,"output_tokens":200,"type":"advisor_message","model":"claude-fable-5"}]}}}
    ;
    parseJsonlContent(alloc, alloc, line, &entries, &seen);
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
    var seen = DedupSet.empty;
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const content =
        \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5","usage":{"input_tokens":4,"output_tokens":6}}}
    ++ "\n" ++
        \\{"timestamp":"2025-06-15T10:00:05Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5","usage":{"input_tokens":4,"output_tokens":1198,"iterations":[{"input_tokens":4,"output_tokens":1198,"type":"message"},{"input_tokens":1000,"output_tokens":200,"type":"advisor_message","model":"claude-fable-5"}]}}}
    ++ "\n";
    parseJsonlContent(alloc, alloc, content, &entries, &seen);
    try std.testing.expectEqual(@as(usize, 1), entries.items.len);

    const opus = pricing.findPricing("claude-opus-5").?;
    const fable = pricing.findPricing("claude-fable-5").?;
    const expected = pricing.calculateEntryCost(opus, .{ .input_tokens = 4, .output_tokens = 1198 }) +
        pricing.calculateEntryCost(fable, .{ .input_tokens = 1000, .output_tokens = 200 });
    try std.testing.expectApproxEqAbs(expected, entryCost(entries.items[0]), 1e-12);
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
    _ = benchFullScan(std.testing.io, alloc, projects, now_ms, day_start_ms, cp);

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
    var seen = DedupSet.empty;
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5","usage":{"input_tokens":4,"output_tokens":10,"iterations":[}]}}}
    ;
    parseJsonlContent(alloc, alloc, line, &entries, &seen);
    try std.testing.expectEqual(@as(usize, 0), entries.items.len);
}

test "parseJsonlContent iteration with null cache_creation keeps the aggregate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var seen = DedupSet.empty;
    var entries: std.ArrayList(TranscriptEntry) = .empty;

    const line =
        \\{"timestamp":"2025-06-15T10:00:00Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5","usage":{"input_tokens":4,"output_tokens":10,"cache_creation_input_tokens":300,"cache_creation":{"ephemeral_5m_input_tokens":300,"ephemeral_1h_input_tokens":0},"iterations":[{"input_tokens":4,"output_tokens":10,"cache_creation_input_tokens":300,"cache_creation":null,"type":"message"},{"input_tokens":1000,"output_tokens":200,"cache_creation_input_tokens":500,"cache_creation":null,"type":"advisor_message","model":"claude-fable-5"}]}}}
    ;
    parseJsonlContent(alloc, alloc, line, &entries, &seen);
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
