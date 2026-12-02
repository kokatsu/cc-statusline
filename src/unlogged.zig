//! API cost the transcripts never record, mostly agent hook requests.
//!
//! Claude Code's `cost.total_cost_usd` includes those requests but is per
//! session, so it cannot feed `today` or the 5h block directly. Each call
//! carrying a session JSON compares it with the session's transcript cost
//! `T` and keeps the growth of the gap as timestamped increments, one state
//! file per session; the increments are then summed into any time window.
const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const scan = @import("scan.zig");
const Turn = @import("cost_sync.zig").Turn;
const types = @import("types.zig");
const TestTree = @import("test_tree.zig").TestTree;

pub const dir_name = @import("cost_sync.zig").dir_name;
const state_ext = ".bin";
const receipt_ext = ".receipt";
const magic = [4]u8{ 'C', 'C', 'U', 'L' };
const version: u32 = 3;
// An unavailable file whose saved cost may include pre-period usage.
const unknown_scope_size: i64 = -2;
const max_state_bytes: usize = 1 * 1024 * 1024;
/// A writer holds its temp file for milliseconds; one older than this was
/// left by a process killed mid-write.
const stale_tmp_ms: i64 = 60 * 1000;

/// Increments older than this are never summed: `today` starts within the
/// last 24h, the block within the last 5h, plus an hour of timezone margin.
pub const retention_ms: i64 = 25 * 60 * 60 * 1000;

/// Below this, a gap change is float noise: `fullScan` re-sums lifetime
/// costs while `diffScan` accumulates them, so `T` wobbles by ULPs.
const epsilon: f64 = 1e-9;

pub const Increment = struct {
    timestamp_ms: i64,
    amount: f64,
    period: ?Period = null,
    // For a closed period, keep the original receipt and the log cost already
    // priced in its time interval. Only the displayed coverage is recomputed.
    logged_basis: f64 = 0,
    covered: f64 = 0,
    // Latest receipt of the counter value this one was measured from. Only a
    // receipt measured from before a confirmed start spans the boundary.
    since_ms: i64 = 0,

    /// A negative amount returns earlier coverage.
    fn cover(self: *Increment, amount: f64) f64 {
        const used = std.math.clamp(amount, -self.covered, self.amount - self.covered);
        self.covered += used;
        return used;
    }
};

/// A fall in the reported total. A stale report admitted late and a new
/// period both cause one, so it only hides receipts until a boundary decides.
const Drop = struct {
    timestamp_ms: i64,
    since_ms: i64,
    amount: f64,

    fn spans(d: Drop, end_ms: i64) bool {
        return d.since_ms < end_ms and d.timestamp_ms >= end_ms;
    }

    /// Takes the fall from the newest receipts it could have reduced.
    fn hide(d: Drop, increments: *std.ArrayList(Increment), floor: i64) void {
        var remaining = d.amount;
        var i = increments.items.len;
        while (remaining > epsilon and i > 0) {
            i -= 1;
            const inc = &increments.items[i];
            if (inc.timestamp_ms < floor) break;
            if (inc.period != null or inc.timestamp_ms > d.timestamp_ms) continue;
            takeFrom(increments, i, &remaining);
        }
    }
};

/// What a closed basis counted while a v2 file was still unread: the price
/// each request had then, which no later rewrite or copy can change. The
/// unread extents join once they can be read.
const ClosedLogs = struct {
    start_ms: i64,
    counted: scan.CostHistory,
    // The v2 extents this basis lacked when it closed.
    unread: []const scan.FileInfo,

    /// Its period's start is set when it is added to a state.
    fn capture(a: mem.Allocator, records: []const FileRecord) !?ClosedLogs {
        var unread: std.ArrayList(scan.FileInfo) = .empty;
        var read: std.ArrayList(FileRecord) = .empty;
        for (records) |f| {
            if (f.v2Unread()) try unread.append(a, .{ .path = f.path, .size = f.v2_size }) else try read.append(a, f);
        }
        if (unread.items.len == 0) return null;
        const counted = try RequestPrices.collect(a, read.items, 0, false, true);
        return .{ .start_ms = 0, .counted = try counted.encode(a), .unread = unread.items };
    }
};

/// Adds each v2 extent a closed basis lacked once it can be read, so neither
/// restore order nor later copies matter.
fn settleClosedLogs(io: Io, a: mem.Allocator, state: *State) !void {
    var pending: std.ArrayList(ClosedLogs) = .empty;
    var settled = false;
    for (state.closed_logs) |logs| {
        for (state.increments) |inc| {
            if (inc.period) |p| if (p.start_ms == logs.start_ms) break;
        } else continue;
        var waiting: std.ArrayList(scan.FileInfo) = .empty;
        var joined: std.ArrayList(FileRecord) = .empty;
        try joined.append(a, .{ .path = "", .size = 0, .cost = 0, .history = logs.counted });
        for (logs.unread) |u| {
            const history = try scan.historyAt(io, a, u.path, u.size) orelse {
                try waiting.append(a, u);
                continue;
            };
            try joined.append(a, .{ .path = u.path, .size = u.size, .cost = 0, .history = history });
        }
        var counted = logs.counted;
        if (joined.items.len > 1) {
            const before = try RequestPrices.collect(a, joined.items[0..1], 0, false, true);
            const after = try RequestPrices.collect(a, joined.items, 0, false, true);
            const read = try after.change(a, before, true);
            if (read.len > 0) state.increments = try withClosedBasis(a, state.increments, logs.start_ms, read);
            if (waiting.items.len > 0) counted = try after.encode(a);
            settled = true;
        }
        if (waiting.items.len > 0) try pending.append(a, .{ .start_ms = logs.start_ms, .counted = counted, .unread = waiting.items });
    }
    state.closed_logs = pending.items;
    if (settled) {
        const incs = try a.dupe(Increment, state.increments);
        try projectClosed(a, incs, state.files);
        state.increments = incs;
    }
}

const Period = struct {
    start_ms: i64,
    end_ms: i64,
    // The successor's first receipt identifies a boundary still awaiting confirmation.
    confirm_by: i64 = 0,
};

/// One of the session's transcript files as last observed.
pub const FileRecord = struct {
    path: []const u8,
    size: i64,
    cost: f64,
    index_hash: u64 = 0,
    // Latest possible time of the observation that priced an absent file.
    priced_by_ms: ?i64 = null,
    opening: ?scan.OpeningCost = null,
    history: scan.CostHistory = .{},
    // Bytes a v2 ledger had read, which summed every file without deduplication.
    // They are read again until the file is present, even after its size gives way to unknown_scope_size.
    v2_size: i64 = 0,

    /// Saved once when the opening priced the same content as the file.
    fn sharesOpeningHistory(f: FileRecord) bool {
        const o = f.opening orelse return false;
        return o.index_hash != 0 and o.index_hash == f.index_hash;
    }

    fn v2Unread(f: FileRecord) bool {
        return f.v2_size > 0 and !f.history.keyed;
    }

    fn absentCostSince(f: FileRecord, start_ms: i64) ?f64 {
        if (f.history.since(start_ms)) |cost| return cost;
        if (f.cost == 0) return 0;
        const opening = f.opening orelse return null;
        const scoped = opening.costFromRange(start_ms) orelse return null;
        return if (f.index_hash != 0 and f.index_hash == opening.index_hash) scoped else null;
    }

    fn rememberOpening(f: *FileRecord) void {
        f.opening = if ((f.cost > 0 or f.history.keyed) and f.size >= 0) .{ .size = f.size, .cost = f.cost, .index_hash = f.index_hash, .history = f.history } else null;
    }

    fn accountRestored(prior: FileRecord, io: Io, allocator: std.mem.Allocator, current: FileRecord, start_ms: i64, restored: *RestoredExclusion) !void {
        const saved = scan.OpeningCost{ .size = prior.size, .cost = prior.cost, .index_hash = prior.index_hash };
        const price = saved.price(io, allocator, current.path, start_ms, current.index_hash, prior.priced_by_ms) orelse return error.Unreadable;
        const excluded = switch (price.basis) {
            .scoped => |old_scoped| @max(0, prior.cost - old_scoped),
            // A rewrite can erase the original split. Retire only a drop explained by pre-period rows.
            .rewritten => |cost| @min(@max(0, prior.cost - cost.in_period), cost.before_period),
        };
        if (price.matches_scoped) restored.conditional += excluded else restored.known += excluded;
    }
};

pub const State = struct {
    transcript_path: []const u8,
    last_total: f64,
    last_transcript_cost: f64,
    /// Negative gap change no stored increment could absorb, held to cancel
    /// a later positive one. The stdin total is taken when Claude Code
    /// spawns the statusline and `T` after, so either can run ahead.
    pending_negative: f64,
    files: []const FileRecord,
    /// Oldest first, every amount > 0.
    increments: []const Increment,
    start_ms: i64 = 0,
    // A delayed transcript can cancel only increments from this accounting period.
    baseline_ms: i64 = 0,
    hook_ms: i64 = 0,
    // For an estimated start, a checkpoint must fall between this lower
    // bound and the first observation of the period (baseline_ms).
    estimate_floor_ms: ?i64 = null,
    // First reported total while the cutoff is unresolved. Zero needs only the latest file histories.
    opening_total: ?f64 = null,
    rejected_checkpoint: ?scan.CostCheckpoint = null,
    // First receipt of this counter value. Repeated receipts refer back to it.
    report_ms: ?i64 = null,
    drops: []const Drop = &.{},
    closed_logs: []const ClosedLogs = &.{},

    fn gapGrowth(self: State, total: f64, transcript_cost: f64) f64 {
        return (total - self.last_total) - (transcript_cost - self.last_transcript_cost);
    }

    fn visibleIncrements(self: State, a: mem.Allocator) ![]const Increment {
        if (self.pending_negative < epsilon and self.drops.len == 0) {
            for (self.increments) |inc| {
                if (inc.covered > 0) break;
            } else return self.increments;
        }
        var visible: std.ArrayList(Increment) = .empty;
        try visible.appendSlice(a, self.increments);
        for (visible.items) |*inc| inc.amount -= inc.covered;
        _ = cancelAt(&visible, self.baseline_ms, std.math.maxInt(i64), self.pending_negative);
        for (self.drops) |d| d.hide(&visible, self.baseline_ms);
        return visible.items;
    }

    fn closePeriod(self: *State, a: mem.Allocator, end_ms: i64, now_ms: i64, confirmed: bool) !void {
        // A v2 ledger has no first observation, but a known start still bounds its period.
        const floor = if (self.baseline_ms > 0) self.baseline_ms else self.start_ms;
        const closed: Period = .{
            .start_ms = if (self.start_ms > 0) self.start_ms else self.baseline_ms,
            .end_ms = if (floor > 0) end_ms else 0,
            .confirm_by = if (confirmed) 0 else now_ms,
        };
        const boundary = if (confirmed and closed.end_ms > 0) closed.end_ms else std.math.maxInt(i64);
        var kept: std.ArrayList(Increment) = .empty;
        var successor: std.ArrayList(Increment) = .empty;
        for (self.increments) |inc| {
            if (inc.period != null or inc.timestamp_ms < @max(floor, boundary)) {
                try kept.append(a, inc);
            } else if (inc.since_ms >= boundary) {
                try successor.append(a, inc);
            }
        }
        for (self.drops) |d| {
            if (d.spans(boundary)) continue;
            d.hide(if (d.since_ms >= boundary) &successor else &kept, floor);
        }
        const incs = kept.items;
        var receipts = false;
        for (incs, 0..) |inc, i| {
            if (inc.period != null or inc.timestamp_ms < floor) continue;
            receipts = true;
            const run = incs[i..];
            for (run) |*receipt| receipt.period = closed;
            const dates = try loggedDates(a, self.files);
            const logged = try loggedByReceipt(a, run, dates);
            for (run, logged) |*receipt, amount| receipt.logged_basis = amount;
            // A log that belongs to the successor may already have hidden an
            // old receipt on screen while both counters showed the same total.
            var pending = self.pending_negative;
            for (dates[DatedCost.firstSince(dates, closed.end_ms)..]) |d| pending -= d.amount;
            run[run.len - 1].logged_basis -= @max(0, pending);
            projectReceipts(run, logged);
            break;
        }
        // The successor's receipts stay open, so its observations begin with them.
        self.baseline_ms = if (successor.items.len > 0) successor.items[0].timestamp_ms else now_ms;
        try kept.appendSlice(a, successor.items);
        self.increments = kept.items;
        if (receipts) if (try ClosedLogs.capture(a, self.files)) |logs| try self.addClosedLogs(a, closed.start_ms, logs);
        self.drops = &.{};
        self.pending_negative = 0;
    }

    fn addClosedLogs(self: *State, a: mem.Allocator, start_ms: i64, logs: ClosedLogs) !void {
        var placed = logs;
        placed.start_ms = start_ms;
        self.closed_logs = try mem.concat(a, ClosedLogs, &.{ self.closed_logs, &.{placed} });
    }

    fn hasProvisionalBoundary(self: State) bool {
        for (self.increments) |inc| {
            if (inc.period) |p| if (p.confirm_by != 0 and p.confirm_by == self.baseline_ms) return true;
        }
        return false;
    }

    fn confirmBoundary(self: *State, a: mem.Allocator, start: i64) !void {
        if (!self.hasProvisionalBoundary()) return;
        const incs = try a.dupe(Increment, self.increments);
        for (incs) |*inc| {
            if (inc.period) |*p| if (p.confirm_by == self.baseline_ms) {
                p.end_ms = start;
                p.confirm_by = 0;
            };
        }
        try projectClosed(a, incs, self.files);
        self.increments = incs;
    }
};

/// Fold one observation into the session state. `transcript_cost` and
/// `files` must describe the same moment as far as the caller can tell.
pub fn observe(
    allocator: std.mem.Allocator,
    prev: ?State,
    transcript_path: []const u8,
    total: f64,
    transcript_cost: f64,
    files: []const FileRecord,
    now_ms: i64,
    since_ms: i64,
) !State {
    var increments: std.ArrayList(Increment) = .empty;
    if (prev) |p| {
        var i: usize = 0;
        while (i < p.increments.len) {
            const end = receiptEnd(p.increments, i);
            if (p.increments[end - 1].timestamp_ms >= now_ms - retention_ms) try increments.appendSlice(allocator, p.increments[i..end]);
            i = end;
        }
    }

    // A first sight takes the current gap as the baseline: for a resumed
    // session it was already counted before. `T` running ahead of the total
    // at that moment is held as pending so the total catching up is not
    // recorded as spend.
    const p = prev orelse return firstObservation(increments, transcript_path, total, transcript_cost, files);
    if (!mem.eql(u8, p.transcript_path, transcript_path)) {
        for (increments.items) |*inc| inc.period = .{ .start_ms = 0, .end_ms = 0 };
        var fresh = firstObservation(increments, transcript_path, total, transcript_cost, files);
        fresh.baseline_ms = now_ms;
        return fresh;
    }

    var state = p;
    state.files = files;
    var drops: std.ArrayList(Drop) = .empty;
    for (p.drops) |d| {
        if (d.timestamp_ms >= now_ms - retention_ms) try drops.append(allocator, d);
    }
    state.drops = drops.items;
    if (!samePrices(p.files, files)) try projectClosed(allocator, increments.items, files);

    var delta = p.gapGrowth(total, transcript_cost);
    state.last_total = total;
    state.last_transcript_cost = transcript_cost;
    var growth = transcript_cost - p.last_transcript_cost;
    if (growth > epsilon and increments.items.len > 0 and (delta < -epsilon or total > p.last_total)) {
        const before = try RequestPrices.collect(allocator, p.files, p.start_ms, false, true);
        const after = try RequestPrices.collect(allocator, files, p.start_ms, false, true);
        for (try after.growth(allocator, before)) |charge| {
            // A late request can explain a previous report even if this observation also reports new spend.
            const prior_report = charge.timestamp_ms <= (p.report_ms orelse 0);
            const eligible = if (prior_report) growth else @min(growth, -delta);
            const amount = @min(eligible, charge.amount);
            if (amount > epsilon) {
                const used = cancelAt(&increments, @max(p.baseline_ms, charge.timestamp_ms), charge.timestamp_ms, amount);
                // A request newer than the reports may still be ahead of the counter.
                // Keep the original receipt dates until the paid total catches up.
                const pending = @min(amount - used, @max(0, -delta - used));
                state.pending_negative += pending;
                delta += used + pending;
                growth -= used + pending;
            }
        }
    }
    state.increments = increments.items;
    if (@abs(delta) < epsilon) return state;
    if (delta > 0) {
        const absorbed = @min(state.pending_negative, delta);
        state.pending_negative -= absorbed;
        const rest = delta - absorbed;
        if (rest >= epsilon) try increments.append(allocator, .{ .timestamp_ms = now_ms, .amount = rest, .since_ms = since_ms });
    } else {
        const fell = @min(-delta, @max(0, p.last_total - total));
        if (fell >= epsilon) try drops.append(allocator, .{ .timestamp_ms = now_ms, .since_ms = since_ms, .amount = fell });
        state.drops = drops.items;
        const rest = -delta - fell;
        state.pending_negative += rest - cancelAt(&increments, state.baseline_ms, std.math.maxInt(i64), rest);
    }
    state.increments = increments.items;
    return state;
}

fn cancelAt(increments: *std.ArrayList(Increment), floor: i64, request_ms: i64, amount: f64) f64 {
    var remaining = amount;
    while (remaining > epsilon) {
        var candidate: ?usize = null;
        var pos = increments.items.len;
        while (pos > 0) {
            pos -= 1;
            const inc = increments.items[pos];
            if (inc.timestamp_ms < floor) break;
            if (inc.period != null) continue;
            if (inc.timestamp_ms < request_ms) {
                if (candidate == null) candidate = pos;
                break;
            }
            candidate = pos;
        }
        takeFrom(increments, candidate orelse break, &remaining);
    }
    return amount - remaining;
}

/// Takes up to `remaining` from receipt `i`, dropping the receipt once spent.
fn takeFrom(increments: *std.ArrayList(Increment), i: usize, remaining: *f64) void {
    const inc = &increments.items[i];
    const used = @min(inc.amount, remaining.*);
    remaining.* -= used;
    inc.amount -= used;
    if (inc.amount < epsilon) _ = increments.orderedRemove(i);
}

fn samePrices(prior: []const FileRecord, current: []const FileRecord) bool {
    if (prior.len != current.len) return false;
    for (prior, current) |old, new| {
        if (old.index_hash != new.index_hash or !mem.eql(u8, old.path, new.path)) return false;
    }
    return true;
}

fn receiptEnd(incs: []const Increment, first: usize) usize {
    var end = first + 1;
    if (incs[first].period) |period| {
        while (end < incs.len and std.meta.eql(incs[end].period, @as(?Period, period))) end += 1;
    }
    return end;
}

const DatedCost = struct {
    timestamp_ms: i64,
    amount: f64,

    fn firstSince(dates: []const DatedCost, start: i64) usize {
        return std.sort.partitionPoint(DatedCost, dates, start, before);
    }

    fn before(start: i64, d: DatedCost) bool {
        return d.timestamp_ms < start;
    }
};

fn loggedDates(a: mem.Allocator, files: []const FileRecord) ![]const DatedCost {
    return (try RequestPrices.collect(a, files, 0, false, true)).growth(a, .{});
}

// Each request belongs to the first receipt at or after it, or the final
// receipt of the period. This keeps both sides on their original dates.
fn loggedByReceipt(a: mem.Allocator, run: []const Increment, dates: []const DatedCost) ![]f64 {
    const amounts = try a.alloc(f64, run.len);
    @memset(amounts, 0);
    const period = run[0].period.?;
    var i: usize = 0;
    for (dates[DatedCost.firstSince(dates, period.start_ms)..]) |d| {
        if (d.timestamp_ms >= period.end_ms) break;
        while (i + 1 < run.len and run[i].timestamp_ms < d.timestamp_ms) i += 1;
        amounts[i] += d.amount;
    }
    return amounts;
}

fn projectReceipts(run: []Increment, amounts: []const f64) void {
    // A replay can move a request into another receipt's interval, so one
    // interval's decrease must offset the other's increase in either direction.
    var left: f64 = 0;
    for (run, amounts) |*inc, logged| {
        left += logged - inc.logged_basis;
        inc.covered = 0;
        left -= inc.cover(@max(0, left));
    }
    var i = run.len;
    while (@abs(left) > epsilon and i > 0) {
        i -= 1;
        left -= run[i].cover(left);
    }
}

fn withClosedBasis(a: mem.Allocator, increments: []const Increment, start_ms: i64, dates: []const DatedCost) ![]const Increment {
    const incs = try a.dupe(Increment, increments);
    var i: usize = 0;
    while (i < incs.len) {
        const end = receiptEnd(incs, i);
        if (incs[i].period) |p| if (p.start_ms == start_ms and p.end_ms > p.start_ms) {
            const run = incs[i..end];
            for (run, try loggedByReceipt(a, run, dates)) |*inc, amount| inc.logged_basis += amount;
        };
        i = end;
    }
    return incs;
}

fn projectClosed(a: mem.Allocator, incs: []Increment, files: []const FileRecord) !void {
    var dates: ?[]const DatedCost = null;
    var i: usize = 0;
    while (i < incs.len) {
        const end = receiptEnd(incs, i);
        if (incs[i].period) |p| if (p.end_ms > p.start_ms) {
            if (dates == null) dates = try loggedDates(a, files);
            const run = incs[i..end];
            projectReceipts(run, try loggedByReceipt(a, run, dates.?));
        };
        i = end;
    }
}

fn firstObservation(
    increments: std.ArrayList(Increment),
    transcript_path: []const u8,
    total: f64,
    transcript_cost: f64,
    files: []const FileRecord,
) State {
    return .{
        .transcript_path = transcript_path,
        .last_total = total,
        .last_transcript_cost = transcript_cost,
        .pending_negative = @max(0, transcript_cost - total),
        .files = files,
        .increments = increments.items,
    };
}

// ============================================================
// Session transcript cost
// ============================================================

/// The session's transcript files that exist now: the main transcript and
/// every `.jsonl` below `<transcript minus .jsonl>/subagents/`, including
/// workflow logs under `subagents/workflows/`. Subagent requests are in
/// `total_cost_usd`, so leaving their files out would count them as unlogged.
pub fn sessionFiles(io: Io, allocator: std.mem.Allocator, transcript_path: []const u8) []const scan.FileInfo {
    var files: std.ArrayList(scan.FileInfo) = .empty;
    if (Io.Dir.cwd().statFile(io, transcript_path, .{})) |st| {
        files.append(allocator, .{ .path = transcript_path, .size = @intCast(st.size) }) catch {};
    } else |_| {}

    const sub_path = subagentsDir(allocator, transcript_path) orelse return files.items;
    appendLogsBelow(io, allocator, sub_path, &files);
    return files.items;
}

fn subagentsDir(allocator: std.mem.Allocator, transcript_path: []const u8) ?[]const u8 {
    if (!mem.endsWith(u8, transcript_path, ".jsonl")) return null;
    return allocator.print("{s}/subagents", .{transcript_path[0 .. transcript_path.len - ".jsonl".len]}) catch null;
}

fn appendLogsBelow(io: Io, allocator: std.mem.Allocator, dir_path: []const u8, files: *std.ArrayList(scan.FileInfo)) void {
    var dir = Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind == .directory) {
            const child = allocator.print("{s}/{s}", .{ dir_path, entry.name }) catch continue;
            appendLogsBelow(io, allocator, child, files);
            continue;
        }
        if (entry.kind != .file or !mem.endsWith(u8, entry.name, ".jsonl")) continue;
        const st = dir.statFile(io, entry.name, .{}) catch continue;
        const path = allocator.print("{s}/{s}", .{ dir_path, entry.name }) catch continue;
        files.append(allocator, .{ .path = path, .size = @intCast(st.size) }) catch continue;
    }
}

const RestoredExclusion = struct {
    known: f64 = 0,
    conditional: f64 = 0,
};

const TranscriptCost = struct {
    total: f64,
    files: []const FileRecord,
    restored: RestoredExclusion,

    fn alignBaseline(t: TranscriptCost, io: Io, a: mem.Allocator, previous: *State, total: f64, start: i64) !void {
        previous.last_transcript_cost -= t.restored.known;
        if ((previous.opening_total orelse 0) > 0 and start != 0)
            previous.last_transcript_cost -= openingGapAdjustment(io, a, previous.*, t.files, start) orelse return error.Unreadable;
        // A restored file's saved price may already be scoped. The remaining
        // reported growth must cover its new log cost before reclassifying it.
        if (t.restored.conditional > 0 and previous.gapGrowth(total, t.total) + epsilon >= t.restored.conditional)
            previous.last_transcript_cost -= t.restored.conditional;
        previous.start_ms = start;
    }
};

const HistoryMode = enum { none, latest, opening, update };

fn rememberedAtCutoff(a: mem.Allocator, previous: State, current: []const scan.FileInfo, start: i64, from_zero: bool, priced_ms: i64) ![]const FileRecord {
    const priced_start = if ((previous.opening_total orelse 0) > 0) 0 else previous.start_ms;
    if (start == priced_start) return previous.files;
    var missing: std.ArrayList(FileRecord) = .empty;
    for (previous.files) |r| {
        for (current) |c| {
            if (mem.eql(u8, r.path, c.path)) break;
        } else {
            const scoped: ?f64 = r.absentCostSince(start) orelse if (priced_ms < start) @as(f64, 0) else null;
            const unknown = scoped == null and !from_zero;
            try missing.append(a, .{
                .path = r.path,
                .size = if (unknown) unknown_scope_size else if (scoped != null) @max(-1, r.size) else -1,
                .index_hash = if (unknown) 0 else r.index_hash,
                .priced_by_ms = if (unknown) r.priced_by_ms orelse priced_ms else null,
                .cost = scoped orelse r.cost,
                .history = r.history,
                .v2_size = r.v2_size,
            });
        }
    }
    return missing.items;
}

const Price = scan.CostHistory.Price;
const TotalsByTime = std.AutoArrayHashMapUnmanaged(i64, f64);

const RequestPrices = struct {
    by_id: std.AutoHashMapUnmanaged(u64, Price) = .empty,
    anonymous: TotalsByTime = .empty,
    duplicate_cost: f64 = 0,

    fn collect(a: mem.Allocator, files: []const FileRecord, start: i64, opening: bool, dated: bool) !RequestPrices {
        var prices: RequestPrices = .{};
        for (files) |f| {
            const h = if (opening) (f.opening orelse continue).history else f.history;
            var pos: usize = 0;
            while (h.next(&pos)) |row| {
                if (row.timestamp_ms < start) continue;
                if (row.id == 0) {
                    if (dated) try addDated(a, &prices.anonymous, row.timestamp_ms, row.amount);
                    continue;
                }
                const slot = try prices.by_id.getOrPut(a, row.id);
                if (!slot.found_existing) {
                    slot.value_ptr.* = row;
                    continue;
                }
                const old = slot.value_ptr.*;
                if (row.timestamp_ms > old.timestamp_ms or (row.timestamp_ms == old.timestamp_ms and row.amount > old.amount)) {
                    prices.duplicate_cost += old.amount;
                    slot.value_ptr.* = row;
                } else prices.duplicate_cost += row.amount;
            }
        }
        return prices;
    }

    fn encode(prices: RequestPrices, a: mem.Allocator) !scan.CostHistory {
        var out: Io.Writer.Allocating = .init(a);
        var it = prices.by_id.valueIterator();
        while (it.next()) |row| try scan.CostHistory.writePrice(&out.writer, row.*);
        for (prices.anonymous.keys(), prices.anonymous.values()) |ts, amount| try scan.CostHistory.writePrice(&out.writer, .{ .timestamp_ms = ts, .amount = amount, .id = 0 });
        return .{ .bytes = out.written(), .keyed = true };
    }

    fn growth(after: RequestPrices, a: mem.Allocator, before: RequestPrices) ![]const DatedCost {
        return after.change(a, before, false);
    }

    /// Like `growth`, but a lowered or vanished price counts as a negative amount.
    fn change(after: RequestPrices, a: mem.Allocator, before: RequestPrices, signed: bool) ![]const DatedCost {
        var amounts = try after.anonymous.clone(a);
        for (amounts.keys(), amounts.values()) |ts, *amount| {
            amount.* -= before.anonymous.get(ts) orelse 0;
            if (!signed) amount.* = @max(0, amount.*);
        }
        if (signed) for (before.anonymous.keys(), before.anonymous.values()) |ts, amount| {
            if (!after.anonymous.contains(ts)) try addDated(a, &amounts, ts, -amount);
        };
        var it = after.by_id.iterator();
        while (it.next()) |entry| {
            const row = entry.value_ptr.*;
            const old = before.by_id.get(row.id);
            if (signed) if (old) |r| if (r.timestamp_ms != row.timestamp_ms) {
                // A newer copy moves the charge to its own time.
                try addDated(a, &amounts, r.timestamp_ms, -r.amount);
                try addDated(a, &amounts, row.timestamp_ms, row.amount);
                continue;
            };
            const added = row.amount - if (old) |r| r.amount else 0;
            if (added > epsilon or (signed and added < -epsilon)) try addDated(a, &amounts, row.timestamp_ms, added);
        }
        if (signed) {
            var gone = before.by_id.iterator();
            while (gone.next()) |entry| {
                if (!after.by_id.contains(entry.key_ptr.*)) try addDated(a, &amounts, entry.value_ptr.timestamp_ms, -entry.value_ptr.amount);
            }
        }
        var dates: std.ArrayList(DatedCost) = .empty;
        for (amounts.keys(), amounts.values()) |ts, amount| {
            if (@abs(amount) > epsilon) try dates.append(a, .{ .timestamp_ms = ts, .amount = amount });
        }
        mem.sort(DatedCost, dates.items, {}, struct {
            fn earlier(_: void, l: DatedCost, r: DatedCost) bool {
                return l.timestamp_ms < r.timestamp_ms;
            }
        }.earlier);
        return dates.items;
    }
};

fn addDated(a: mem.Allocator, amounts: *TotalsByTime, ts: i64, amount: f64) !void {
    const slot = try amounts.getOrPut(a, ts);
    if (!slot.found_existing) slot.value_ptr.* = 0;
    slot.value_ptr.* += amount;
}

fn duplicateCost(a: mem.Allocator, files: []const FileRecord, start: i64, opening: bool) !f64 {
    var keyed = false;
    for (files) |f| {
        const h = if (opening) (f.opening orelse continue).history else f.history;
        if (!h.keyed or h.bytes.len == 0) continue;
        if (keyed) return (try RequestPrices.collect(a, files, start, opening, false)).duplicate_cost;
        keyed = true;
    }
    return 0;
}

fn keptRecord(r: FileRecord, history_mode: HistoryMode) FileRecord {
    var kept = r;
    if (history_mode == .latest or history_mode == .none) kept.opening = null;
    if (history_mode == .opening) kept.rememberOpening();
    return kept;
}

/// Lifetime cost of each session file, preferring the cheapest source that
/// is current: the scan's list, then the value remembered at the same size,
/// then a full parse. Older files can drop out of the scan's 25h window
/// while their usage still counts toward the session's lifetime total. Files
/// remembered but gone from disk keep counting: their requests stay in the
/// session total. Fails rather than return a partial sum.
fn transcriptCost(
    io: Io,
    allocator: std.mem.Allocator,
    current: []const scan.FileInfo,
    tracked: []const scan.CachedFileEntry,
    remembered: []const FileRecord,
    start_ms: i64,
    history_mode: HistoryMode,
) !TranscriptCost {
    var files: std.ArrayList(FileRecord) = .empty;
    var sum: f64 = 0;
    var restored: RestoredExclusion = .{};
    for (current) |c| {
        const prior = for (remembered) |r| {
            if (mem.eql(u8, r.path, c.path)) break r;
        } else null;
        if (prior) |r| if (r.v2Unread() and r.v2_size > c.size) {
            // The file does not yet hold what v2 had read, so its saved record still stands for it.
            try files.append(allocator, keptRecord(r, history_mode));
            sum += r.cost;
            continue;
        };
        var rec: FileRecord = blk: {
            var size = c.size;
            var scan_hash: ?u64 = null;
            for (tracked) |t| {
                // The scan ran after `current` was stat'ed, so a larger
                // tracked size is the same file, read later.
                if (mem.eql(u8, t.path, c.path) and t.file_size >= c.size) {
                    if (t.costSince(start_ms)) |cost| {
                        var history: scan.CostHistory = .{};
                        if (t.lifetime_cost > 0 or (t.snapshots != null and t.snapshots.?.len > 0)) {
                            if (prior) |r| {
                                if (r.index_hash != 0 and r.index_hash == t.index_hash and (r.history.keyed or t.snapshots == null)) history = r.history;
                            }
                            if (history.bytes.len == 0) {
                                if (t.snapshots) |rows| history = try .fromRows(allocator, rows);
                            }
                        }
                        if ((history_mode == .none and t.snapshots != null) or t.lifetime_cost == 0 or history.bytes.len > 0)
                            break :blk .{ .path = c.path, .size = t.file_size, .cost = cost, .index_hash = t.index_hash, .history = history };
                    }
                    size = t.file_size;
                    scan_hash = t.index_hash;
                    break;
                }
            }
            if (prior) |r| {
                if ((history_mode == .none or r.history.bytes.len > 0 or (start_ms == 0 and r.cost == 0)) and r.size == size and
                    (scan_hash == null or (r.index_hash != 0 and r.index_hash == scan_hash.?))) break :blk r;
            }
            // Leaving the file out would read as its cost turning unlogged.
            const parsed = scan.parseFileCostSince(io, allocator, c.path, start_ms) orelse return error.Unreadable;
            if (scan_hash) |hash| if (hash != 0 and hash != parsed.index_hash) return error.StaleScan;
            break :blk .{ .path = c.path, .size = parsed.size, .cost = parsed.cost, .index_hash = parsed.index_hash, .history = try .fromRows(allocator, parsed.rows) };
        };
        if (prior) |r| {
            if (r.size == unknown_scope_size and start_ms > 0) try r.accountRestored(io, allocator, rec, start_ms, &restored);
            if (history_mode == .update) rec.opening = r.opening;
        }
        rec = keptRecord(rec, history_mode);
        try files.append(allocator, rec);
        sum += rec.cost;
    }
    outer: for (remembered) |r| {
        for (current) |c| {
            if (mem.eql(u8, r.path, c.path)) continue :outer;
        }
        try files.append(allocator, keptRecord(r, history_mode));
        sum += r.cost;
    }
    return .{ .total = sum - try duplicateCost(allocator, files.items, start_ms, false), .files = files.items, .restored = restored };
}

// ============================================================
// State files
// ============================================================

/// Null for an id that could escape the directory or is not one Claude Code
/// produces (UUIDs).
pub fn statePath(allocator: std.mem.Allocator, config_dir: []const u8, session_id: []const u8) ?[]const u8 {
    if (session_id.len == 0 or session_id.len > 128) return null;
    for (session_id) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return null;
    }
    return allocator.print("{s}/{s}/{s}{s}", .{ config_dir, dir_name, session_id, state_ext }) catch null;
}

pub const LockedSession = struct {
    path: []const u8,
    file: Io.File,
    turn: ?Turn = null,

    pub fn begin(io: Io, allocator: std.mem.Allocator, config_dir: []const u8, id: []const u8) ?LockedSession {
        const path = statePath(allocator, config_dir, id) orelse return null;
        const turn = Turn.enter(io, allocator, Io.Dir.path.dirname(path).?, id) catch return null;
        var session = acquire(io, allocator, path, false) orelse {
            turn.close(io);
            return null;
        };
        session.turn = turn;
        return session;
    }

    fn acquire(io: Io, allocator: std.mem.Allocator, path: []const u8, nonblocking: bool) ?LockedSession {
        const lock_path = allocator.print("{s}.lock", .{path}) catch return null;
        while (true) {
            const file = Io.Dir.createFileAbsolute(io, lock_path, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = nonblocking }) catch return null;
            const stat = file.stat(io) catch {
                file.close(io);
                return null;
            };
            // Cleanup can unlink an idle lock while a waiter is opening it.
            if (stat.nlink != 0) return .{ .path = path, .file = file };
            file.close(io);
        }
    }

    pub fn close(self: LockedSession, io: Io) void {
        self.file.close(io);
        if (self.turn) |turn| turn.close(io);
    }
};

const Cursor = struct {
    data: []const u8,
    pos: usize = 0,

    fn take(self: *Cursor, comptime T: type) ?T {
        if (self.data.len - self.pos < @sizeOf(T)) return null;
        const Int = @Int(.unsigned, @bitSizeOf(T));
        const v: T = @bitCast(mem.readInt(Int, self.data[self.pos..][0..@sizeOf(T)], .little));
        self.pos += @sizeOf(T);
        return v;
    }

    fn bytes(self: *Cursor) ?[]const u8 {
        const len = self.take(u16) orelse return null;
        if (self.data.len - self.pos < len) return null;
        const out = self.data[self.pos..][0..len];
        self.pos += len;
        return out;
    }
};

/// Slices in the result borrow from `content`, which may contain only the header.
fn parseState(allocator: std.mem.Allocator, content: []const u8, file_size: usize) ?State {
    if (content.len < magic.len or !mem.eql(u8, content[0..magic.len], &magic)) return null;
    var c: Cursor = .{ .data = content, .pos = magic.len };
    const v = c.take(u32) orelse return null;
    if (v != 2 and v != version) return null;
    const header_len = if (v == 2) content.len else c.take(u32) orelse return null;
    if (header_len > content.len or header_len > max_state_bytes or header_len < c.pos) return null;
    c.data = content[0..header_len];
    const transcript_path = c.bytes() orelse return null;
    var last_total = c.take(f64) orelse return null;
    var last_transcript_cost = c.take(f64) orelse return null;
    const pending_negative = c.take(f64) orelse return null;

    const file_count = c.take(u32) orelse return null;
    if (file_count > (c.data.len - c.pos) / (@sizeOf(u16) + @sizeOf(i64) + @sizeOf(f64))) return null;
    const files = allocator.alloc(FileRecord, file_count) catch return null;
    for (files) |*f| {
        f.* = .{ .path = c.bytes() orelse return null, .size = c.take(i64) orelse return null, .cost = c.take(f64) orelse return null };
    }

    const inc_count = c.take(u32) orelse return null;
    if (inc_count > (c.data.len - c.pos) / (@sizeOf(i64) + @sizeOf(f64))) return null;
    const increments = allocator.alloc(Increment, inc_count) catch return null;
    for (increments) |*inc| {
        inc.* = .{ .timestamp_ms = c.take(i64) orelse return null, .amount = c.take(f64) orelse return null };
    }

    if (v == 2) {
        // V2 updated the file prices even when equal growth left both counters at an older observation.
        if (files.len > 0) {
            var logged: f64 = 0;
            for (files) |f| logged += f.cost;
            last_total = @max(0, last_total + (logged - last_transcript_cost));
            last_transcript_cost = logged;
        }
        for (files) |*f| f.v2_size = f.size;
        // V2 kept no cutoff, so a paid ledger's whole transcript is its opening.
        const paid = last_total > 0;
        if (paid) for (files) |*f| f.rememberOpening();
        return .{
            .transcript_path = transcript_path,
            .last_total = last_total,
            .last_transcript_cost = last_transcript_cost,
            .pending_negative = pending_negative,
            .files = files,
            .increments = increments,
            .estimate_floor_ms = if (paid) 0 else null,
            .opening_total = if (paid) last_total else null,
        };
    }

    const start_ms = c.take(i64) orelse return null;
    const baseline_ms = c.take(i64) orelse return null;
    const hook_ms = c.take(i64) orelse return null;
    const floor = c.take(i64) orelse return null;
    for (files) |*f| f.index_hash = c.take(u64) orelse return null;
    const opening_total = c.take(f64) orelse return null;
    if (opening_total >= 0) for (files) |*f| {
        const size = c.take(i64) orelse return null;
        if (size < 0) continue;
        f.opening = .{ .size = size, .cost = c.take(f64) orelse return null, .index_hash = c.take(u64) orelse return null };
    };
    const rejected_start = c.take(i64) orelse return null;
    const checkpoint: ?scan.CostCheckpoint = if (rejected_start == 0) null else .{
        .startTime = rejected_start,
        .totalCostUSD = c.take(f64) orelse return null,
        .totalDuration = c.take(i64) orelse return null,
    };
    for (files) |*f| {
        if (f.size == unknown_scope_size) f.priced_by_ms = c.take(i64) orelse return null;
    }
    const report_ms = c.take(i64) orelse return null;
    const period_count = c.take(u32) orelse return null;
    if (period_count > increments.len) return null;
    for (0..period_count) |_| {
        const i = c.take(u32) orelse return null;
        if (i >= increments.len or increments[i].period != null) return null;
        increments[i].period = .{
            .start_ms = c.take(i64) orelse return null,
            .end_ms = c.take(i64) orelse return null,
            .confirm_by = c.take(i64) orelse return null,
        };
        increments[i].logged_basis = c.take(f64) orelse return null;
        increments[i].covered = c.take(f64) orelse return null;
    }
    for (increments) |*inc| inc.since_ms = c.take(i64) orelse return null;
    const drop_count = c.take(u32) orelse return null;
    if (drop_count > (c.data.len - c.pos) / (2 * @sizeOf(i64) + @sizeOf(f64))) return null;
    const drops = allocator.alloc(Drop, drop_count) catch return null;
    for (drops) |*d| d.* = .{ .timestamp_ms = c.take(i64) orelse return null, .since_ms = c.take(i64) orelse return null, .amount = c.take(f64) orelse return null };
    for (files) |*f| f.v2_size = c.take(i64) orelse return null;
    const log_count = c.take(u32) orelse return null;
    if (log_count > (c.data.len - c.pos) / (@sizeOf(i64) + @sizeOf(u32))) return null;
    const closed_logs = allocator.alloc(ClosedLogs, log_count) catch return null;
    for (closed_logs) |*logs| {
        const logs_start = c.take(i64) orelse return null;
        const unread_count = c.take(u32) orelse return null;
        if (unread_count > (c.data.len - c.pos) / (@sizeOf(u16) + @sizeOf(i64))) return null;
        const unread = allocator.alloc(scan.FileInfo, unread_count) catch return null;
        for (unread) |*u| u.* = .{ .path = c.bytes() orelse return null, .size = c.take(i64) orelse return null };
        logs.* = .{ .start_ms = logs_start, .counted = .{}, .unread = unread };
    }

    var pos: usize = header_len;
    for (files) |*f| {
        f.history = readHistory(&c, content, &pos, file_size) orelse return null;
        if (f.opening) |*o| {
            o.history = if (f.sharesOpeningHistory()) f.history else readHistory(&c, content, &pos, file_size) orelse return null;
        }
    }
    for (closed_logs) |*logs| logs.counted = readHistory(&c, content, &pos, file_size) orelse return null;
    if (pos != file_size or c.pos != header_len) return null;
    return .{
        .transcript_path = transcript_path,
        .last_total = last_total,
        .last_transcript_cost = last_transcript_cost,
        .pending_negative = pending_negative,
        .files = files,
        .increments = increments,
        .start_ms = start_ms,
        .baseline_ms = baseline_ms,
        .hook_ms = hook_ms,
        .estimate_floor_ms = if (floor >= 0) floor else null,
        .opening_total = if (opening_total >= 0) opening_total else null,
        .rejected_checkpoint = checkpoint,
        .report_ms = if (report_ms >= 0) report_ms else null,
        .drops = drops,
        .closed_logs = closed_logs,
    };
}

const keyed_bit: u32 = 1 << 31;

fn readHistory(c: *Cursor, content: []const u8, pos: *usize, file_size: usize) ?scan.CostHistory {
    const tag = c.take(u32) orelse return null;
    const keyed = tag & keyed_bit != 0;
    const len = if (keyed) tag & ~keyed_bit else tag;
    if (len % (if (keyed) scan.CostHistory.keyed_stride else scan.CostHistory.stride) != 0 or len > file_size - pos.*) return null;
    const start = pos.*;
    pos.* += len;
    return .{ .bytes = if (content.len == file_size) content[start..pos.*] else &.{}, .keyed = keyed };
}

fn writeHistoryLength(w: *Io.Writer, h: scan.CostHistory) !void {
    if (h.bytes.len >= keyed_bit) return error.Overflow;
    try writeVal(w, @as(u32, @intCast(h.bytes.len)) | (if (h.keyed) keyed_bit else 0));
}

fn writeVal(w: *std.Io.Writer, value: anytype) !void {
    const T = @TypeOf(value);
    const Int = @Int(.unsigned, @bitSizeOf(T));
    try w.writeInt(Int, @bitCast(value), .little);
}

fn writeBytes(w: *std.Io.Writer, b: []const u8) !void {
    try writeVal(w, @as(u16, @intCast(b.len)));
    try w.writeAll(b);
}

fn serializeStateCore(w: *std.Io.Writer, state: State) !void {
    try w.writeAll(&magic);
    try writeVal(w, version);
    try writeVal(w, @as(u32, 0));
    try writeBytes(w, state.transcript_path);
    try writeVal(w, state.last_total);
    try writeVal(w, state.last_transcript_cost);
    try writeVal(w, state.pending_negative);
    try writeVal(w, @as(u32, @intCast(state.files.len)));
    for (state.files) |f| {
        try writeBytes(w, f.path);
        try writeVal(w, f.size);
        try writeVal(w, f.cost);
    }
    try writeVal(w, @as(u32, @intCast(state.increments.len)));
    for (state.increments) |inc| {
        try writeVal(w, inc.timestamp_ms);
        try writeVal(w, inc.amount);
    }
    try writeVal(w, state.start_ms);
    try writeVal(w, state.baseline_ms);
    try writeVal(w, state.hook_ms);
    try writeVal(w, state.estimate_floor_ms orelse @as(i64, -1));
    for (state.files) |f| try writeVal(w, f.index_hash);
    try writeVal(w, state.opening_total orelse @as(f64, -1));
    if (state.opening_total != null) for (state.files) |f| {
        try writeVal(w, if (f.opening) |p| p.size else @as(i64, -1));
        if (f.opening) |p| {
            try writeVal(w, p.cost);
            try writeVal(w, p.index_hash);
        }
    };
    try writeVal(w, if (state.rejected_checkpoint) |cp| cp.startTime else @as(i64, 0));
    if (state.rejected_checkpoint) |cp| {
        try writeVal(w, cp.totalCostUSD);
        try writeVal(w, cp.totalDuration);
    }
    for (state.files) |f| {
        if (f.size == unknown_scope_size) try writeVal(w, f.priced_by_ms orelse return error.MissingPriceTime);
    }
    try writeVal(w, state.report_ms orelse @as(i64, -1));
    var count: u32 = 0;
    for (state.increments) |inc| count += @intFromBool(inc.period != null);
    try writeVal(w, count);
    for (state.increments, 0..) |inc, i| {
        const period = inc.period orelse continue;
        try writeVal(w, @as(u32, @intCast(i)));
        try writeVal(w, period.start_ms);
        try writeVal(w, period.end_ms);
        try writeVal(w, period.confirm_by);
        try writeVal(w, inc.logged_basis);
        try writeVal(w, inc.covered);
    }
    for (state.increments) |inc| try writeVal(w, inc.since_ms);
    try writeVal(w, @as(u32, @intCast(state.drops.len)));
    for (state.drops) |d| {
        try writeVal(w, d.timestamp_ms);
        try writeVal(w, d.since_ms);
        try writeVal(w, d.amount);
    }
    for (state.files) |f| try writeVal(w, f.v2_size);
    try writeVal(w, @as(u32, @intCast(state.closed_logs.len)));
    for (state.closed_logs) |logs| {
        try writeVal(w, logs.start_ms);
        try writeVal(w, @as(u32, @intCast(logs.unread.len)));
        for (logs.unread) |u| {
            try writeBytes(w, u.path);
            try writeVal(w, u.size);
        }
    }
}

fn serializeState(out: *Io.Writer.Allocating, state: State) !void {
    const w = &out.writer;
    try serializeStateCore(w, state);
    for (state.files) |f| {
        try writeHistoryLength(w, f.history);
        if (f.opening) |o| {
            if (!f.sharesOpeningHistory()) try writeHistoryLength(w, o.history);
        }
    }
    for (state.closed_logs) |logs| try writeHistoryLength(w, logs.counted);
    const header = out.written();
    if (header.len > max_state_bytes) return error.Overflow;
    mem.writeInt(u32, header[8..12], @intCast(header.len), .little);
    for (state.files) |f| {
        try w.writeAll(f.history.bytes);
        if (f.opening) |o| {
            if (!f.sharesOpeningHistory()) try w.writeAll(o.history.bytes);
        }
    }
    for (state.closed_logs) |logs| try w.writeAll(logs.counted.bytes);
}

const StoredState = struct {
    state: State,
    /// The file's bytes, to tell whether a new state would change them.
    bytes: []const u8,
    file_size: usize = 0,
    mtime_ms: i64 = 0,
    repeated_report_ms: ?i64 = null,

    const StartMatch = enum { outside, possible, corroborated };

    fn reportTime(self: StoredState) i64 {
        return self.repeated_report_ms orelse self.state.report_ms orelse self.mtime_ms;
    }

    fn withHistories(self: StoredState, io: Io, a: mem.Allocator, path: []const u8) !StoredState {
        if (self.bytes.len >= self.file_size) return self;
        return loadState(io, a, path, self.reportTime(), .history) orelse error.Unreadable;
    }

    fn accountingState(self: StoredState, io: Io, a: mem.Allocator, path: []const u8, tracked: []const scan.CachedFileEntry) !State {
        var state = self.state;
        var recovered: ?[]FileRecord = null;
        for (state.files, 0..) |saved, i| {
            var f = saved;
            if (f.v2Unread()) {
                f.history = try scan.historyAt(io, a, f.path, f.v2_size) orelse f.history;
            } else if (f.cost > 0)
                f.history = try scan.recoverHistory(io, a, f.history, f.path, f.size, f.index_hash, tracked);
            if (f.opening) |*o| {
                o.history = if (f.index_hash == o.index_hash and f.history.keyed)
                    f.history
                else
                    try scan.recoverHistory(io, a, o.history, f.path, o.size, o.index_hash, tracked);
            }
            if (f.history.keyed == saved.history.keyed and
                (f.opening == null or f.opening.?.history.keyed == saved.opening.?.history.keyed)) continue;
            if (recovered == null) recovered = try a.dupe(FileRecord, state.files);
            recovered.?[i] = f;
        }
        if (recovered) |files| {
            // Restoring a saved snapshot can reveal overlap that was unknowable when it was saved.
            const overlap = try duplicateCost(a, files, state.start_ms, false) - try duplicateCost(a, state.files, state.start_ms, false);
            state.last_transcript_cost -= overlap;
            // Credit held because that overstated total ran ahead of the report goes with it.
            state.pending_negative = @max(0, state.pending_negative - overlap);
            state.files = files;
        }
        // Only a v2 ledger lacks a first observation. Its checkpoints may be away at the upgrade.
        if (state.baseline_ms == 0) try placeV2Receipts(io, a, &state, Io.Dir.path.stem(path), tracked, self.reportTime());
        if (state.closed_logs.len > 0) try settleClosedLogs(io, a, &state);
        return state;
    }

    fn live(self: StoredState, now_ms: i64) bool {
        return self.reportTime() >= now_ms - retention_ms;
    }

    fn matchStart(self: StoredState, start: i64) StartMatch {
        if (start == self.state.start_ms) return .corroborated;
        const floor = self.state.estimate_floor_ms orelse return .outside;
        const first = if (self.state.baseline_ms != 0) self.state.baseline_ms else self.mtime_ms;
        if (start < floor or start > first) return .outside;
        // A first observation without a preceding paid report has no lower bound.
        return if (floor > 0 and self.state.baseline_ms > 0) .corroborated else .possible;
    }
};

const StateRead = enum { summary, history };

/// V2 kept no periods. Each receipt belongs to the last checkpoint start
/// before it, and a later start the ledger had already observed ends it.
/// The saved logs are the basis the receipt was measured against.
fn placeV2Receipts(io: Io, a: mem.Allocator, state: *State, id: []const u8, tracked: []const scan.CachedFileEntry, observed_ms: i64) !void {
    const size = if (scan.findCachedFile(tracked, state.transcript_path)) |f| f.parsed_size else std.math.cast(i64, (Io.Dir.cwd().statFile(io, state.transcript_path, .{}) catch return).size) orelse return;
    if (size == 0) return;
    const starts = scan.checkpointStarts(io, a, state.transcript_path, id, @intCast(size));
    var current: i64 = 0;
    for (starts) |date| {
        if (date <= observed_ms) current = date;
    }
    if (current == 0) return;
    const incs = try a.dupe(Increment, state.increments);
    for (incs) |*inc| {
        var start: i64 = 0;
        var end: i64 = 0;
        for (starts) |date| {
            if (date > inc.timestamp_ms) {
                if (date <= current) end = date;
                break;
            }
            start = date;
        }
        if (start > 0 and end > start) inc.period = .{ .start_ms = start, .end_ms = end };
    }
    const dates = try loggedDates(a, state.files);
    const unread = try ClosedLogs.capture(a, state.files);
    var i: usize = 0;
    while (i < incs.len) {
        const end = receiptEnd(incs, i);
        if (incs[i].period) |p| {
            const run = incs[i..end];
            for (run, try loggedByReceipt(a, run, dates)) |*inc, amount| inc.logged_basis = amount;
            if (unread) |logs| try state.addClosedLogs(a, p.start_ms, logs);
        }
        i = end;
    }
    state.increments = incs;
    state.baseline_ms = current;
}

fn loadState(io: Io, allocator: std.mem.Allocator, path: []const u8, now_ms: i64, mode: StateRead) ?StoredState {
    const f = Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer f.close(io);
    const stat = f.stat(io) catch return null;
    const file_size = std.math.cast(usize, stat.size) orelse return null;
    const mtime_ms = stat.mtime.toMilliseconds();
    var prefix: [12]u8 = undefined;
    if ((f.readPositionalAll(io, &prefix, 0) catch return null) != prefix.len or !mem.eql(u8, prefix[0..4], &magic)) return null;
    const v = mem.readInt(u32, prefix[4..8], .little);
    const header_len = if (v != 2) mem.readInt(u32, prefix[8..12], .little) else file_size;
    if (header_len < prefix.len or header_len > file_size or header_len > max_state_bytes) return null;
    const read_len = if (mode == .history and file_size <= max_state_bytes) file_size else header_len;
    const first = allocator.alloc(u8, read_len) catch return null;
    @memcpy(first[0..prefix.len], &prefix);
    if ((f.readPositionalAll(io, first[prefix.len..], prefix.len) catch return null) != read_len - prefix.len) return null;
    const state = parseState(allocator, first, file_size) orelse return null;
    var stored: StoredState = .{ .state = state, .bytes = first, .file_size = file_size, .mtime_ms = mtime_ms };
    if (state.report_ms) |anchor| stored.repeated_report_ms = readReceipt(io, allocator, path, anchor, now_ms);
    if (mode == .summary or read_len == file_size or !stored.live(now_ms)) return stored;
    // The header has validated the complete extent of every price history.
    const content = allocator.alloc(u8, file_size) catch return null;
    @memcpy(content[0..header_len], first);
    if ((f.readPositionalAll(io, content[header_len..], header_len) catch return null) != file_size - header_len) return null;
    stored.state = parseState(allocator, content, file_size) orelse return null;
    stored.bytes = content;
    return stored;
}

fn receiptPath(allocator: std.mem.Allocator, path: []const u8) ?[]const u8 {
    return allocator.print("{s}" ++ receipt_ext, .{path}) catch null;
}

fn readReceipt(io: Io, allocator: std.mem.Allocator, path: []const u8, anchor: i64, now_ms: i64) ?i64 {
    const receipt = receiptPath(allocator, path) orelse return null;
    var buf: [17]u8 = undefined;
    const bytes = Io.Dir.cwd().readFile(io, receipt, &buf) catch return null;
    if (bytes.len != 16 or mem.readInt(i64, buf[0..8], .little) != anchor) return null;
    const latest = mem.readInt(i64, buf[8..16], .little);
    return if (latest > anchor and latest <= now_ms) latest else null;
}

fn readLiveState(io: Io, allocator: std.mem.Allocator, path: []const u8, now_ms: i64) ?StoredState {
    const stored = loadState(io, allocator, path, now_ms, .history) orelse return null;
    return if (stored.live(now_ms)) stored else null;
}

fn isExpired(mtime: Io.Timestamp, now_ms: i64, max_age_ms: i64) bool {
    const mtime_ms: i64 = @intCast(@divFloor(mtime.nanoseconds, std.time.ns_per_ms));
    return now_ms - mtime_ms > max_age_ms;
}

/// A reader aggregating across sessions can see either complete version.
fn writeState(session: LockedSession, io: Io, allocator: std.mem.Allocator, state: State, current: []const u8) void {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    serializeState(&aw, state) catch return;
    if (mem.eql(u8, aw.written(), current)) return;

    writeAtomic(io, session.path, aw.written());
}

fn writeAtomic(io: Io, path: []const u8, bytes: []const u8) void {
    var tmp_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const tmp = scan.tmpPath(io, &tmp_buf, path) orelse return;
    var f = Io.Dir.createFileAbsolute(io, tmp, .{ .exclusive = true }) catch return;
    const written = blk: {
        f.writeStreamingAll(io, bytes) catch break :blk false;
        break :blk true;
    };
    f.close(io);
    if (!written) {
        Io.Dir.deleteFileAbsolute(io, tmp) catch {};
        return;
    }
    Io.Dir.renameAbsolute(tmp, path, io) catch Io.Dir.deleteFileAbsolute(io, tmp) catch {};
}

pub const Report = struct {
    total: f64,
    duration_ms: ?i64 = null,
};

const CheckpointDecision = union(enum) {
    unavailable,
    conflicting,
    period: struct { start_ms: i64, continues: bool },
};

// A paid first observation leaves max(0, reported - logged) uncredited.
// Keep that rule when its cutoff becomes known. Requests appended after
// the opening do not belong to its baseline.
fn openingGapAdjustment(io: Io, allocator: std.mem.Allocator, state: State, current: []const FileRecord, start_ms: i64) ?f64 {
    const paid = state.opening_total orelse return 0;
    var lifetime: f64 = 0;
    var scoped: f64 = 0;
    var rewritten_excluded: f64 = 0;
    for (state.files) |old| {
        const opening = old.opening orelse continue;
        lifetime += opening.cost;
        for (current) |f| {
            if (!mem.eql(u8, f.path, old.path)) continue;
            if (f.size == unknown_scope_size) {
                scoped += opening.cost;
                break;
            }
            if (opening.costFromRange(start_ms)) |cost| {
                scoped += cost;
                break;
            }
            if (f.index_hash != 0 and f.index_hash == opening.index_hash) {
                scoped += f.cost;
            } else {
                const price = opening.price(io, allocator, f.path, start_ms, f.index_hash, null) orelse return null;
                switch (price.basis) {
                    .scoped => |cost| scoped += cost,
                    .rewritten => |cost| {
                        scoped += opening.cost;
                        rewritten_excluded += cost.before_period;
                    },
                }
            }
            break;
        }
    }
    lifetime -= duplicateCost(allocator, state.files, 0, true) catch return null;
    scoped -= duplicateCost(allocator, state.files, start_ms, true) catch return null;
    return @max(0, paid - scoped) - @max(0, paid - lifetime) + rewritten_excluded;
}

fn latestCheckpoint(io: Io, allocator: std.mem.Allocator, path: []const u8, id: []const u8, tracked: []const scan.CachedFileEntry, check_tail: bool) ?scan.CostCheckpoint {
    var cached: ?scan.CostCheckpoint = null;
    if (mem.eql(u8, Io.Dir.path.stem(path), id)) {
        for (tracked) |t| {
            if (mem.eql(u8, t.path, path)) {
                if (!check_tail) return t.checkpoint;
                cached = t.checkpoint;
                break;
            }
        }
    }
    const file = Io.Dir.openFileAbsolute(io, path, .{}) catch return cached;
    defer file.close(io);
    const size = file.length(io) catch return cached;
    // On startup a recent shutdown checkpoint can be newer than the shared scan.
    var tail: [64 * 1024]u8 = undefined;
    const offset = size -| tail.len;
    const n = file.readPositionalAll(io, &tail, offset) catch return cached;
    var lines = mem.splitBackwardsScalar(u8, tail[0..n], '\n');
    while (lines.next()) |line| {
        if (offset != 0 and line.ptr == tail[0..].ptr) break;
        if (scan.CostCheckpoint.parse(allocator, line, id)) |c| return c;
    }
    return cached;
}

fn assessCheckpoint(checkpoint: ?scan.CostCheckpoint, report: Report, previous: ?StoredState, now_ms: i64) CheckpointDecision {
    const c = checkpoint orelse return .unavailable;
    if (c.startTime <= 0 or c.startTime > now_ms or c.totalDuration < 0 or c.totalCostUSD < 0) return .unavailable;
    if (c.totalCostUSD > report.total) return .conflicting;
    const duration = report.duration_ms orelse return .unavailable;
    const start_match = if (previous) |p| p.matchStart(c.startTime) else .outside;
    if (report.total == 0) {
        const p = previous orelse return .unavailable;
        if (p.state.last_total > 0) {
            if (c.startTime <= p.reportTime()) return .unavailable;
            return .{ .period = .{ .start_ms = c.startTime, .continues = false } };
        }
        if (start_match != .corroborated) return .unavailable;
    }
    if (c.totalDuration > duration and start_match != .corroborated) return .conflicting;
    // The first report after resume may already include calls made since shutdown.
    var continues = false;
    if (previous) |p| {
        if (p.state.rejected_checkpoint) |rejected| {
            if (c.startTime == rejected.startTime and c.totalCostUSD <= rejected.totalCostUSD and c.totalDuration <= rejected.totalDuration) return .unavailable;
        }
        if (c.startTime < (p.state.estimate_floor_ms orelse p.state.start_ms)) return .unavailable;
        // A zero checkpoint in the same millisecond as the paid report could belong to either period.
        if (c.totalCostUSD == 0 and p.state.estimate_floor_ms == c.startTime) return .unavailable;
        continues = start_match != .outside and c.totalCostUSD >= p.state.last_total;
        if (!continues and c.startTime <= p.reportTime() and c.totalCostUSD != report.total) return .unavailable;
    } else if (c.totalCostUSD != report.total) return .unavailable;
    return .{ .period = .{ .start_ms = c.startTime, .continues = continues } };
}

pub fn markSessionStart(io: Io, allocator: std.mem.Allocator, config_dir: []const u8, session_id: []const u8) void {
    const session = LockedSession.begin(io, allocator, config_dir, session_id) orelse return;
    defer session.close(io);
    const dir = Io.Dir.path.dirname(session.path).?;
    var markers = Io.Dir.openDirAbsolute(io, dir, .{ .iterate = true }) catch return;
    defer markers.close(io);
    const now_ms = Io.Clock.real.now(io).toMilliseconds();
    var it = markers.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind == .file and (mem.endsWith(u8, entry.name, ".start") or mem.endsWith(u8, entry.name, ".lock")))
            pruneSideFile(io, allocator, markers, dir, entry.name, now_ms);
    }
    const marker = allocator.print("{s}.start", .{session.path}) catch return;
    var file = Io.Dir.createFileAbsolute(io, marker, .{}) catch return;
    defer file.close(io);
    file.writeStreamingAll(io, "1") catch {};
}

pub fn recordReport(
    session: LockedSession,
    io: Io,
    allocator: std.mem.Allocator,
    transcript_path: []const u8,
    report: Report,
    session_files: []const scan.FileInfo,
    tracked: []const scan.CachedFileEntry,
    now_ms: i64,
) void {
    const path = session.path;
    const stored = readLiveState(io, allocator, path, now_ms);
    const prev: ?State = if (stored) |st| st.accountingState(io, allocator, path, tracked) catch return else null;
    // A changed transcript path starts over, so files remembered under the
    // old one must not carry into `T`.
    const same = if (prev) |p| mem.eql(u8, p.transcript_path, transcript_path) else false;
    const old_start = if (same) prev.?.start_ms else 0;
    const marker = allocator.print("{s}.start", .{path}) catch return;
    const hook_ms = if (Io.Dir.cwd().statFile(io, marker, .{})) |st| st.mtime.toMilliseconds() else |_| 0;
    const new_hook = hook_ms > 0 and hook_ms <= now_ms and (!same or hook_ms > prev.?.hook_ms);
    var start_ms = old_start;
    var estimate_floor = if (same) prev.?.estimate_floor_ms else null;
    const total = report.total;
    const reset = same and total == 0 and prev.?.last_total > 0 and report.duration_ms != null;
    const check_tail = !same or new_hook or total < prev.?.last_total;
    const opens_at_zero = total == 0 and (!same or reset or new_hook);
    const unresolved = old_start == 0 or estimate_floor != null;
    const saved = if (unresolved or opens_at_zero or (total > 0 and (new_hook or report.duration_ms != null)))
        latestCheckpoint(io, allocator, transcript_path, Io.Dir.path.stem(path), tracked, check_tail)
    else
        null;
    const checkpoint = assessCheckpoint(saved, report, if (same) stored else null, now_ms);
    if (checkpoint == .period) {
        start_ms = checkpoint.period.start_ms;
        estimate_floor = null;
    } else if (new_hook and same and total > 0 and total != prev.?.last_total) {
        start_ms = 0;
        estimate_floor = null;
    }
    if (checkpoint != .period and total == 0 and (reset or new_hook or old_start == 0)) {
        if (report.duration_ms) |duration| {
            // A synchronous startup hook can cap the estimate if delivery of
            // the zero report was delayed. An older observation can predate the restart.
            const latest_start = if (new_hook) hook_ms else now_ms;
            const earlier_observation = same and stored.?.reportTime() <= latest_start;
            const prior_paid = if (saved) |c| c.startTime > 0 and c.startTime <= now_ms -| duration and c.totalCostUSD > 0 else false;
            if ((new_hook or earlier_observation or prior_paid) and duration >= 0 and duration < now_ms) {
                const floor = if (reset and earlier_observation) stored.?.reportTime() else 0;
                start_ms = @max(old_start, std.math.clamp(now_ms - duration, floor, latest_start));
                if (reset or start_ms != old_start) estimate_floor = floor;
            }
        }
    }
    const continues = checkpoint == .period and checkpoint.period.continues;
    const rebase = same and (reset or (start_ms != old_start and !continues) or (new_hook and checkpoint != .period and total != prev.?.last_total));
    const new_period = !same or rebase;
    const provisional = start_ms == 0 or estimate_floor != null;
    const opening_total: ?f64 = if (!provisional) null else if (new_period) total else prev.?.opening_total orelse 0;
    const paid_opening = same and (prev.?.opening_total orelse 0) > 0;
    const from_zero = if (new_period) total == 0 else !paid_opening and prev.?.estimate_floor_ms != null;
    const remembered = if (same) rememberedAtCutoff(allocator, prev.?, session_files, start_ms, from_zero, stored.?.mtime_ms) catch return else &.{};
    var previous = prev;
    const history_mode: HistoryMode = if (opening_total == null) .none else if (opening_total.? == 0) .latest else if (new_period) .opening else .update;
    const t = transcriptCost(io, allocator, session_files, tracked, remembered, start_ms, history_mode) catch return;
    if (rebase) {
        // A witnessed reset without a checkpoint still proves which requests predate the last paid receipt.
        const end = if (checkpoint == .period) start_ms else if (reset) @min(start_ms, stored.?.reportTime() +| 1) else hook_ms;
        previous.?.closePeriod(allocator, end, now_ms, checkpoint == .period) catch return;
        previous.?.last_total = total;
        previous.?.last_transcript_cost = t.total;
        previous.?.pending_negative = @max(0, t.total - total);
        previous.?.start_ms = start_ms;
    } else if (same) {
        if (continues) previous.?.confirmBoundary(allocator, start_ms) catch return;
        t.alignBaseline(io, allocator, &previous.?, total, start_ms) catch return;
    }
    var state = observe(allocator, previous, transcript_path, total, t.total, t.files, now_ms, if (same) stored.?.reportTime() else 0) catch return;
    if (new_period) {
        if (!rebase) state.baseline_ms = now_ms;
        if (start_ms == 0) estimate_floor = 0;
    }
    state.opening_total = opening_total;
    state.start_ms = start_ms;
    state.estimate_floor_ms = estimate_floor;
    if (new_period or prev.?.last_total != total or state.report_ms == null) {
        state.report_ms = now_ms;
    } else if (now_ms > stored.?.reportTime()) {
        // Keep the latest receipt without rewriting the file histories on idle displays.
        const receipt = receiptPath(allocator, path) orelse return;
        var buf: [16]u8 = undefined;
        mem.writeInt(i64, buf[0..8], state.report_ms.?, .little);
        mem.writeInt(i64, buf[8..16], now_ms, .little);
        writeAtomic(io, receipt, &buf);
    }
    if (checkpoint == .period) {
        state.rejected_checkpoint = null;
    } else if (saved) |cp| {
        if (cp.startTime > 0 and (opens_at_zero or (provisional and checkpoint == .conflicting))) state.rejected_checkpoint = cp;
    }
    state.hook_ms = if (new_hook) hook_ms else if (same) prev.?.hook_ms else 0;
    writeState(session, io, allocator, state, if (stored) |st| st.bytes else &.{});
}

// ============================================================
// Aggregation
// ============================================================

fn pruneSideFile(io: Io, allocator: std.mem.Allocator, dir: Io.Dir, dir_path: []const u8, name: []const u8, now_ms: i64) void {
    const split = mem.find(u8, name, state_ext ++ ".") orelse return;
    const state_name = name[0 .. split + state_ext.len];
    const suffix = name[state_name.len..];
    const age = if (mem.endsWith(u8, suffix, ".tmp"))
        stale_tmp_ms
    else if (mem.eql(u8, suffix, ".lock") or mem.eql(u8, suffix, ".start") or mem.eql(u8, suffix, receipt_ext))
        retention_ms
    else
        return;
    const st = dir.statFile(io, name, .{}) catch return;
    if (!isExpired(st.mtime, now_ms, age)) return;
    const path = allocator.print("{s}/{s}", .{ dir_path, state_name }) catch return;
    const session = LockedSession.acquire(io, allocator, path, true) orelse return;
    defer session.close(io);
    const current = dir.statFile(io, name, .{}) catch return;
    if (!isExpired(current.mtime, now_ms, age)) return;
    // The ledger owns its receipt, even when the receipt's file timestamp is old.
    if (mem.eql(u8, suffix, receipt_ext)) {
        if (dir.access(io, state_name, .{})) return else |err| if (err != error.FileNotFound) return;
    }
    dir.deleteFile(io, name) catch {};
}

fn stateForDisplay(io: Io, allocator: std.mem.Allocator, path: []const u8, now_ms: i64) ?StoredState {
    if (loadState(io, allocator, path, now_ms, .summary)) |s| {
        if (s.live(now_ms)) return s;
    }
    const session = LockedSession.acquire(io, allocator, path, true) orelse return null;
    defer session.close(io);
    // A report may have refreshed either file since the directory scan began.
    const read_ms = @max(now_ms, Io.Clock.real.now(io).toMilliseconds());
    if (loadState(io, allocator, path, read_ms, .summary)) |s| {
        if (s.live(now_ms)) return s;
    } else {
        const st = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
        if (!isExpired(st.mtime, now_ms, retention_ms)) return null;
    }
    Io.Dir.deleteFileAbsolute(io, path) catch return null;
    const receipt = receiptPath(allocator, path) orelse return null;
    Io.Dir.deleteFileAbsolute(io, receipt) catch {};
    return null;
}

/// Project the last report onto the prices in this display. A transcript
/// alone can explain an existing correction, but cannot establish new
/// unlogged spend. Only an actual report changes the ledger.
fn displayIncrements(io: Io, allocator: mem.Allocator, stored: StoredState, path: []const u8, tracked: []const scan.CachedFileEntry, now_ms: i64) ![]const Increment {
    const state = stored.state;
    if (state.increments.len == 0) return state.increments;
    const subagents = if (subagentsDir(allocator, state.transcript_path)) |dir| try allocator.print("{s}/", .{dir}) else null;
    var changed: std.ArrayList(scan.FileInfo) = .empty;
    var closing: ?i64 = null;
    var confirmed: ?i64 = null;
    for (tracked) |file| {
        if (mem.eql(u8, file.path, state.transcript_path) and file.checkpoint != null and
            mem.eql(u8, Io.Dir.path.stem(path), Io.Dir.path.stem(file.path)))
        {
            const cp = file.checkpoint.?;
            const later = cp.startTime > (state.report_ms orelse stored.reportTime());
            const provisional = state.hasProvisionalBoundary();
            if (later or provisional) {
                const decision = assessCheckpoint(cp, .{ .total = cp.totalCostUSD, .duration_ms = cp.totalDuration }, stored, now_ms);
                if (decision == .period) {
                    if (decision.period.continues) {
                        if (provisional) confirmed = cp.startTime;
                    } else if (later) closing = cp.startTime;
                }
            }
        }
        if (!mem.eql(u8, file.path, state.transcript_path) and
            !(subagents != null and mem.startsWith(u8, file.path, subagents.?))) continue;
        for (state.files) |old| {
            if (old.size >= 0 and old.index_hash != 0 and old.index_hash == file.index_hash and mem.eql(u8, old.path, file.path)) break;
        } else {
            try changed.append(allocator, .{ .path = file.path, .size = file.file_size });
        }
    }
    // A pending closed basis may be waiting for a file that returned unchanged.
    if (changed.items.len == 0 and closing == null and confirmed == null and state.closed_logs.len == 0) return state.visibleIncrements(allocator);
    const full = try (try stored.withHistories(io, allocator, path)).accountingState(io, allocator, path, tracked);
    const start = confirmed orelse state.start_ms;
    const remembered = if (confirmed != null)
        try rememberedAtCutoff(allocator, full, changed.items, start, (state.opening_total orelse 0) == 0, stored.mtime_ms)
    else
        full.files;
    const t = try transcriptCost(io, allocator, changed.items, tracked, remembered, start, .none);
    var previous = full;
    if (closing) |end| {
        try previous.closePeriod(allocator, end, now_ms, true);
        previous.last_transcript_cost = t.total;
    } else {
        if (confirmed) |boundary| try previous.confirmBoundary(allocator, boundary);
        try t.alignBaseline(io, allocator, &previous, state.last_total, start);
        previous.last_transcript_cost = @min(previous.last_transcript_cost, t.total);
    }
    const projected = try observe(allocator, previous, state.transcript_path, state.last_total, t.total, t.files, now_ms, stored.reportTime());
    return projected.visibleIncrements(allocator);
}

/// Adds live sessions' increments to both windows of the same scan.
pub fn reconciledCost(io: Io, allocator: std.mem.Allocator, config_dir: []const u8, snapshot: scan.ScanOutput, now_ms: i64, day_start_ms: i64) types.ScanResult {
    const result = snapshot.scan;
    // Reconciliation cannot tell an unreadable transcript from one with no usage.
    if (!snapshot.complete) return result;
    const dir_path = allocator.print("{s}/{s}", .{ config_dir, dir_name }) catch return result;
    var dir = Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return result;
    defer dir.close(io);

    var today: f64 = 0;
    var block: f64 = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!mem.endsWith(u8, entry.name, state_ext)) {
            pruneSideFile(io, allocator, dir, dir_path, entry.name, now_ms);
            continue;
        }

        const path = allocator.print("{s}/{s}", .{ dir_path, entry.name }) catch continue;
        const stored = stateForDisplay(io, allocator, path, now_ms) orelse continue;
        const increments = displayIncrements(io, allocator, stored, path, snapshot.files, now_ms) catch continue;
        for (increments) |inc| {
            if (inc.timestamp_ms >= day_start_ms) today += inc.amount;
            if (result.block) |b| {
                if (inc.timestamp_ms >= b.start_ms and inc.timestamp_ms <= b.end_ms) block += inc.amount;
            }
        }
    }

    var out = result;
    out.today_cost += today;
    if (out.block) |*b| {
        b.cost += block;
        b.burn_rate_per_hr = scan.computeBurnRate(b.cost, b.start_ms, now_ms);
    }
    return out;
}

// ============================================================
// Tests
// ============================================================

fn withUnlogged(io: Io, allocator: mem.Allocator, config_dir: []const u8, result: types.ScanResult, now_ms: i64, day_start_ms: i64) types.ScanResult {
    return reconciledCost(io, allocator, config_dir, .{ .scan = result, .files = &.{} }, now_ms, day_start_ms);
}

test "cost display keeps healthy sessions when one transcript disappears during reconciliation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tree = try TestTree.init(a);
    defer tree.deinit();
    const now = realNowMs();

    for ([_][]const u8{ "good", "missing" }) |id| {
        const path = try tree.path(try a.print("{s}.jsonl", .{id}));
        const files: []const scan.FileInfo = &.{.{ .path = path, .size = 0 }};
        const tracked: []const scan.CachedFileEntry = &.{.{
            .path = path,
            .file_size = 0,
            .parsed_size = 0,
            .index_hash = 1,
        }};
        record(io, a, tree.root, id, path, .{ .total = 0 }, files, tracked, now);
        record(io, a, tree.root, id, path, .{ .total = 0.12 }, files, tracked, now + 1);
    }

    const result = reconciledCost(io, a, tree.root, .{
        .scan = .{ .today_cost = 0.30, .block = .{
            .cost = 0.30,
            .start_ms = now,
            .end_ms = now + 1000,
            .burn_rate_per_hr = 0,
        } },
        .files = &.{.{
            .path = try tree.path("missing.jsonl"),
            .file_size = 10,
            .parsed_size = 10,
            .lifetime_cost = 0.30,
            .snapshots = null,
            .index_hash = 2,
        }},
    }, now + 2, now);
    try expectWindows(result, 0.42, 0.42);
}

test "a shared scan cancels only the owner's current-period correction in its original time window" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const saved: State = .{
        .transcript_path = "/p/a.jsonl",
        .start_ms = 100,
        .baseline_ms = 110,
        .last_total = 1,
        .last_transcript_cost = 0,
        .pending_negative = 0,
        .files = &.{},
        .increments = &.{
            .{ .timestamp_ms = 90, .amount = 0.25 },
            .{ .timestamp_ms = 120, .amount = 0.50 },
            .{ .timestamp_ms = 150, .amount = 0.25 },
        },
    };
    const files = [_]scan.CachedFileEntry{
        .{ .path = "/p/a/subagents/w/log.jsonl", .file_size = 120, .parsed_size = 120, .snapshots = &.{
            .{ .timestamp_ms = 95, .cost = 3, .last_cost = 3 },
            .{ .timestamp_ms = 140, .cost = 0.375, .last_cost = 0.375 },
        } },
        .{ .path = "/p/aa/subagents/b.jsonl", .file_size = 80, .parsed_size = 80, .snapshots = &.{
            .{ .timestamp_ms = 140, .cost = 2, .last_cost = 2 },
        } },
    };
    const increments = try displayIncrements(std.testing.io, arena.allocator(), .{ .state = saved, .bytes = &.{} }, "", &files, 180);
    try std.testing.expectEqualSlices(Increment, &.{
        .{ .timestamp_ms = 90, .amount = 0.25 },
        .{ .timestamp_ms = 120, .amount = 0.375 },
    }, increments);
    try std.testing.expectEqual(@as(f64, 1), incrementSum(saved));
}

test "daily and block displays conserve each session's charges in all 24 interleavings of two reports and two logs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const t = realNowMs();
    const ids = [_][]const u8{ "a", "b" };
    const rows: @FieldType(scan.CachedFileEntry, "snapshots") = &.{.{ .timestamp_ms = t + 1, .cost = 0.30, .last_cost = 0.30 }};
    const next = [_]f64{ 0.30, 0.42 }; // A's log is late. B incurred a separate charge.
    for ([_]bool{ false, true }) |a_log_first| {
        for ([_]bool{ false, true }) |b_log_first| {
            for ([_][]const u8{ "aabb", "abab", "abba", "baab", "baba", "bbaa" }) |order| {
                var tree = try TestTree.init(a);
                defer tree.deinit();
                var paid = [_]f64{ 0.30, 0.12 };
                var files: [2]scan.CachedFileEntry = undefined;
                for (ids, 0..) |id, i| {
                    const path = try tree.path(if (i == 0) "a.jsonl" else "b.jsonl");
                    files[i] = .{ .path = path, .file_size = 0, .parsed_size = 0, .index_hash = 1 };
                    const empty: scan.FileInfo = .{ .path = path, .size = 0 };
                    record(io, a, tree.root, id, path, .{ .total = 0 }, &.{empty}, files[i..][0..1], t);
                    record(io, a, tree.root, id, path, .{ .total = paid[i] }, &.{empty}, files[i..][0..1], t + 1);
                }
                var log_next = [_]bool{ a_log_first, b_log_first };
                for (order, 0..) |who, step| {
                    const i: usize = if (who == 'a') 0 else 1;
                    const at = t + 2 + @as(i64, @intCast(step));
                    const f = &files[i];
                    if (log_next[i]) {
                        f.file_size = 1;
                        f.parsed_size = 1;
                        f.index_hash = 2;
                        f.lifetime_cost = 0.30;
                        f.snapshots = rows;
                    } else {
                        paid[i] = next[i];
                        record(io, a, tree.root, ids[i], f.path, .{ .total = paid[i] }, &.{.{ .path = f.path, .size = f.file_size }}, &files, at);
                    }
                    log_next[i] = !log_next[i];
                    const logged = files[0].lifetime_cost + files[1].lifetime_cost;
                    const totals: types.ScanResult = .{ .today_cost = logged, .block = .{ .cost = logged, .start_ms = t, .end_ms = t + 1000, .burn_rate_per_hr = 0 } };
                    const out = reconciledCost(io, a, tree.root, .{ .scan = totals, .files = &files }, at, t);
                    const expected = @max(paid[0], files[0].lifetime_cost) + @max(paid[1], files[1].lifetime_cost);
                    try std.testing.expectApproxEqAbs(expected, out.today_cost, epsilon);
                    try std.testing.expectApproxEqAbs(expected, out.block.?.cost, epsilon);
                }
            }
        }
    }
}

fn readState(io: Io, allocator: std.mem.Allocator, path: []const u8) ?State {
    const stored = loadState(io, allocator, path, realNowMs(), .summary) orelse return null;
    return stored.state;
}

fn record(io: Io, allocator: std.mem.Allocator, config_dir: []const u8, id: []const u8, transcript_path: []const u8, report: Report, files: []const scan.FileInfo, tracked: []const scan.CachedFileEntry, now_ms: i64) void {
    const session = LockedSession.begin(io, allocator, config_dir, id) orelse return;
    defer session.close(io);
    recordReport(session, io, allocator, transcript_path, report, files, tracked, now_ms);
}

fn testObserve(alloc: std.mem.Allocator, prev: ?State, total: f64, t: f64, now_ms: i64) !State {
    return observe(alloc, prev, "/p/s.jsonl", total, t, &.{}, now_ms, if (prev) |p| p.report_ms orelse 0 else 0);
}

fn incrementSum(state: State) f64 {
    var sum: f64 = 0;
    for (state.increments) |inc| sum += inc.amount;
    return sum;
}

test "first observation records no increment, even mid-session" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try testObserve(arena.allocator(), null, 5.0, 3.0, 1000);
    try std.testing.expectEqual(@as(usize, 0), s.increments.len);
    try std.testing.expectEqual(@as(f64, 5.0), s.last_total);
    try std.testing.expectEqual(@as(f64, 0), s.pending_negative);
}

test "hook cost between observations becomes an increment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try testObserve(a, null, 1.0, 1.0, 1000);
    // Transcript +0.5, total +0.7: 0.2 never reached the transcript.
    s = try testObserve(a, s, 1.7, 1.5, 2000);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), incrementSum(s), 1e-12);
    try std.testing.expectEqual(@as(i64, 2000), s.increments[0].timestamp_ms);
}

test "unchanged observation records nothing and keeps the snapshot" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try testObserve(a, null, 1.0, 1.0, 1000);
    s = try testObserve(a, s, 1.0 + 1e-12, 1.0, 2000);
    try std.testing.expectEqual(@as(usize, 0), s.increments.len);
    try std.testing.expectEqual(@as(f64, 1.0 + 1e-12), s.last_total);
}

test "transcript running ahead is held as pending and cancels the catch-up" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try testObserve(a, null, 1, 1, 1000);
    s = try testObserve(a, s, 1, 2, 2000);
    try std.testing.expectApproxEqAbs(@as(f64, 1), s.pending_negative, 1e-12);
    s = try testObserve(a, s, 2, 2, 3000);
    try std.testing.expectEqual(@as(f64, 0), incrementSum(s));
    try std.testing.expectApproxEqAbs(@as(f64, 0), s.pending_negative, 1e-12);
    // Same values again: nothing more.
    s = try testObserve(a, s, 2, 2, 4000);
    try std.testing.expectEqual(@as(f64, 0), incrementSum(s));
}

test "total running ahead is cancelled from the increment it created" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try testObserve(a, null, 1, 1, 1000);
    s = try testObserve(a, s, 2, 1, 2000);
    try std.testing.expectApproxEqAbs(@as(f64, 1), incrementSum(s), 1e-12);
    s = try testObserve(a, s, 2, 2, 3000);
    try std.testing.expectEqual(@as(usize, 0), s.increments.len);
    try std.testing.expectEqual(@as(f64, 0), s.pending_negative);
}

test "both drift directions keep the real hook cost" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Total ahead, then a 0.3 hook, then the transcript catches up.
    var s = try testObserve(a, null, 1, 1, 1000);
    s = try testObserve(a, s, 2, 1, 2000);
    s = try testObserve(a, s, 2.3, 1, 3000);
    s = try testObserve(a, s, 2.3, 2, 4000);
    try std.testing.expectApproxEqAbs(@as(f64, 0.3), incrementSum(s), 1e-12);
    // Transcript ahead, then the total catches up with a 0.4 hook on top.
    var t = try testObserve(a, null, 1, 1, 1000);
    t = try testObserve(a, t, 1, 2, 2000);
    t = try testObserve(a, t, 2.4, 2, 3000);
    try std.testing.expectApproxEqAbs(@as(f64, 0.4), incrementSum(t), 1e-12);
}

test "negative change beyond stored increments carries into pending" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try testObserve(a, null, 1, 1, 1000);
    s = try testObserve(a, s, 1.5, 1, 2000);
    s = try testObserve(a, s, 1.5, 2.25, 3000);
    try std.testing.expectEqual(@as(usize, 0), s.increments.len);
    try std.testing.expectApproxEqAbs(@as(f64, 0.75), s.pending_negative, 1e-12);
}

test "first observation with the transcript ahead seeds pending" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try testObserve(a, null, 1, 2, 1000);
    try std.testing.expectApproxEqAbs(@as(f64, 1), s.pending_negative, 1e-12);
    const caught_up = try testObserve(a, s, 2, 2, 2000);
    try std.testing.expectEqual(@as(f64, 0), incrementSum(caught_up));
    const with_hook = try testObserve(a, s, 2.2, 2, 2000);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), incrementSum(with_hook), 1e-12);
    // The total ahead at first sight is indistinguishable from a resumed
    // session's earlier unlogged cost; the catch-up then eats a later hook.
    s = try testObserve(a, null, 2, 1, 1000);
    s = try testObserve(a, s, 2, 2, 2000);
    s = try testObserve(a, s, 2.2, 2, 3000);
    try std.testing.expectEqual(@as(f64, 0), incrementSum(s));
    try std.testing.expectApproxEqAbs(@as(f64, 0.8), s.pending_negative, 1e-12);
}

test "a changed transcript path starts over but keeps increments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try testObserve(a, null, 1, 1, 1000);
    s = try testObserve(a, s, 1.5, 1, 2000);
    s = try observe(a, s, "/p/other.jsonl", 9, 3, &.{}, 3000, 0);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), incrementSum(s), 1e-12);
    try std.testing.expectEqual(@as(f64, 9), s.last_total);
}

test "increments past retention are dropped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try testObserve(a, null, 1, 1, 0);
    s = try testObserve(a, s, 2, 1, 1000);
    s = try testObserve(a, s, 2, 1, 1000 + retention_ms + 1);
    try std.testing.expectEqual(@as(usize, 0), s.increments.len);
}

test "state round-trips through its file format" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const files = [_]FileRecord{
        .{ .path = "/p/s.jsonl", .size = 10, .cost = 0.5, .index_hash = 19, .opening = .{ .size = 8, .cost = 0.25, .index_hash = 17 } },
        .{ .path = "/p/s/subagents/agent-1.jsonl", .size = unknown_scope_size, .cost = 0.25, .priced_by_ms = 3, .v2_size = 144 },
    };
    const incs = [_]Increment{ .{ .timestamp_ms = 5, .amount = 0.1 }, .{ .timestamp_ms = 6, .amount = 0.2, .since_ms = 5 } };
    const state: State = .{
        .drops = &.{.{ .timestamp_ms = 6, .since_ms = 5, .amount = 0.05 }},
        .closed_logs = &.{.{
            .start_ms = 4,
            .counted = .{ .bytes = &@as([24]u8, @splat(1)), .keyed = true },
            .unread = &.{.{ .path = "/p/s/subagents/a.jsonl", .size = 20 }},
        }},
        .transcript_path = "/p/s.jsonl",
        .last_total = 1.5,
        .last_transcript_cost = 0.75,
        .pending_negative = 0.125,
        .files = &files,
        .increments = &incs,
        .start_ms = 4,
        .baseline_ms = 5,
        .report_ms = 6,
        .estimate_floor_ms = 3,
        .opening_total = 1.0,
        .rejected_checkpoint = .{ .startTime = 1, .totalCostUSD = 0.75, .totalDuration = 4 },
    };
    var aw: std.Io.Writer.Allocating = .init(a);
    try serializeState(&aw, state);
    const bytes = aw.written();
    const back = parseState(a, bytes, bytes.len) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualDeep(state, back);
    // Every truncation is rejected, never misread.
    for (0..bytes.len) |n| try std.testing.expect(parseState(a, bytes[0..n], n) == null);
}

test "large opening histories keep window totals readable and survive a live-state reload" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tree = try TestTree.init(a);
    defer tree.deinit();
    const now = realNowMs();
    const history = try a.alloc(u8, max_state_bytes + scan.CostHistory.stride);
    const count = history.len / scan.CostHistory.stride;
    for (0..count) |i| {
        const pair = history[i * scan.CostHistory.stride ..][0..scan.CostHistory.stride];
        mem.writeInt(i64, pair[0..8], @intCast(i), .little);
        mem.writeInt(u64, pair[8..16], @bitCast(@as(f64, 0.25)), .little);
    }
    var f = FileRecord{ .path = "s.jsonl", .size = @intCast(history.len * 8), .cost = 0.25 * @as(f64, @floatFromInt(count)), .index_hash = 18, .history = .{ .bytes = history } };
    f.rememberOpening();
    const session = LockedSession.begin(io, a, tree.root, "s").?;
    const path = session.path;
    writeState(session, io, a, .{
        .transcript_path = f.path,
        .last_total = f.cost + 1,
        .last_transcript_cost = f.cost,
        .opening_total = f.cost,
        .pending_negative = 0,
        .increments = &.{.{ .timestamp_ms = now, .amount = 1 }},
        .files = &.{f},
    }, &.{});
    session.close(io);
    try std.testing.expectEqual(@as(f64, 1), withUnlogged(io, a, tree.root, .{}, now, now - 100).today_cost);
    const stored = readLiveState(io, a, path, now).?;
    try std.testing.expectEqual(@as(f64, 0.25), stored.state.files[0].opening.?.history.since(@intCast(count - 1)).?);
    try std.testing.expect(stored.bytes.len < 2 * history.len);
    const truncated = stored.bytes[0 .. stored.bytes.len - 1];
    try std.testing.expect(parseState(a, truncated, truncated.len) == null);
}

test "statePath rejects ids that could leave the directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "/c/statusline-unlogged/0a1b-c2.bin",
        statePath(a, "/c", "0a1b-c2").?,
    );
    try std.testing.expect(statePath(a, "/c", "") == null);
    try std.testing.expect(statePath(a, "/c", "../x") == null);
    try std.testing.expect(statePath(a, "/c", "a/b") == null);
}

fn writeTestFile(tree: TestTree, rel: []const u8, content: []const u8) !void {
    var f = try Io.Dir.createFileAbsolute(std.testing.io, try tree.path(rel), .{});
    defer f.close(std.testing.io);
    try f.writeStreamingAll(std.testing.io, content);
}

const line_a =
    \\{"timestamp":"2025-06-15T10:00:00Z","message":{"id":"msg_a","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":100}},"requestId":"req_a"}
;
const line_b =
    \\{"timestamp":"2025-06-15T10:01:00Z","message":{"id":"msg_b","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":2000,"output_tokens":200}},"requestId":"req_b"}
;

test "sessionFiles finds the transcript and every log under its subagents" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = try TestTree.init(a);
    defer tree.deinit();
    try tree.tmp.dir.createDirPath(std.testing.io, "p/s/subagents/workflows/wf_x");
    try writeTestFile(tree, "p/s.jsonl", line_a ++ "\n");
    try writeTestFile(tree, "p/s/subagents/agent-1.jsonl", line_b ++ "\n");
    try writeTestFile(tree, "p/s/subagents/agent-1.meta.json", "{}");
    try writeTestFile(tree, "p/s/subagents/workflows/wf_x/agent-2.jsonl", line_b ++ "\n");
    try writeTestFile(tree, "p/other.jsonl", line_b ++ "\n");

    const files = sessionFiles(std.testing.io, a, try tree.path("p/s.jsonl"));
    try std.testing.expectEqual(@as(usize, 3), files.len);
    try std.testing.expectEqualStrings(try tree.path("p/s.jsonl"), files[0].path);
    // Directory iteration order is unspecified.
    const want = [_][]const u8{ "p/s/subagents/agent-1.jsonl", "p/s/subagents/workflows/wf_x/agent-2.jsonl" };
    for (want) |rel| {
        const p = try tree.path(rel);
        for (files[1..]) |f| {
            if (mem.eql(u8, f.path, p)) break;
        } else return error.TestExpectedFile;
    }
}

test "transcriptCost prefers the scan, then the remembered value, then a parse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = try TestTree.init(a);
    defer tree.deinit();
    try tree.tmp.dir.createDirPath(std.testing.io, "p");
    try writeTestFile(tree, "p/tracked.jsonl", line_a ++ "\n");
    try writeTestFile(tree, "p/remembered.jsonl", line_a ++ "\n");
    try writeTestFile(tree, "p/new.jsonl", line_b ++ "\n");
    const tracked_path = try tree.path("p/tracked.jsonl");
    const remembered_path = try tree.path("p/remembered.jsonl");
    const new_path = try tree.path("p/new.jsonl");
    const current = [_]scan.FileInfo{
        .{ .path = tracked_path, .size = 100 },
        .{ .path = remembered_path, .size = 200 },
        .{ .path = new_path, .size = 300 },
    };
    const tracked = [_]scan.CachedFileEntry{
        .{ .path = tracked_path, .file_size = 100, .lifetime_cost = 1.0, .parsed_size = 100 },
    };
    const remembered = [_]FileRecord{
        .{ .path = remembered_path, .size = 200, .cost = 2.0 },
        // Gone from disk, still part of the session's spend.
        .{ .path = "/gone/agent.jsonl", .size = 5, .cost = 4.0 },
    };
    const t = try transcriptCost(std.testing.io, a, &current, &tracked, &remembered, 0, .none);
    const parsed = scan.parseFileCostSince(std.testing.io, a, new_path, 0).?.cost;
    try std.testing.expect(parsed > 0);
    try std.testing.expectApproxEqAbs(1.0 + 2.0 + parsed + 4.0, t.total, 1e-12);
    try std.testing.expectEqual(@as(usize, 4), t.files.len);
}

test "transcriptCost re-parses a remembered file whose size changed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = try TestTree.init(a);
    defer tree.deinit();
    try tree.tmp.dir.createDirPath(std.testing.io, "p");
    try writeTestFile(tree, "p/s.jsonl", line_a ++ "\n" ++ line_b ++ "\n");
    const path = try tree.path("p/s.jsonl");
    const current = [_]scan.FileInfo{.{ .path = path, .size = 999 }};
    const remembered = [_]FileRecord{.{ .path = path, .size = 1, .cost = 100 }};
    const t = try transcriptCost(std.testing.io, a, &current, &.{}, &remembered, 0, .none);
    try std.testing.expectApproxEqAbs(scan.parseFileCostSince(std.testing.io, a, path, 0).?.cost, t.total, 1e-12);
}

test "an omitted cache index reuses the scoped cost only at the observed size" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = try TestTree.init(a);
    defer tree.deinit();
    const path = try tree.path("unreadable.jsonl");
    const current = [_]scan.FileInfo{.{ .path = path, .size = 100 }};
    const tracked = [_]scan.CachedFileEntry{.{ .path = path, .file_size = 120, .parsed_size = 120, .snapshots = null, .index_hash = 17 }};
    var remembered = [_]FileRecord{.{ .path = path, .size = 120, .cost = 0.30, .index_hash = 17 }};
    const hit = try transcriptCost(std.testing.io, a, &current, &tracked, &remembered, 1000, .none);
    try std.testing.expectEqual(@as(f64, 0.30), hit.total);
    remembered[0].size = 100;
    try std.testing.expectError(error.Unreadable, transcriptCost(std.testing.io, a, &current, &tracked, &remembered, 1000, .none));
}

test "record writes a state the next call builds on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = try TestTree.init(a);
    defer tree.deinit();
    try tree.tmp.dir.createDirPath(std.testing.io, "projects/p");
    try writeTestFile(tree, "projects/p/s.jsonl", line_a ++ "\n");
    const transcript = try tree.path("projects/p/s.jsonl");

    // First sight of a session whose file no scan has listed yet.
    var files = sessionFiles(std.testing.io, a, transcript);
    record(std.testing.io, a, tree.root, "s", transcript, .{ .total = 0.5 }, files, &.{}, 1000);
    const path = statePath(a, tree.root, "s").?;
    const first = readState(std.testing.io, a, path) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), first.increments.len);

    // A response lands in the transcript, and a hook adds 0.3 off-transcript.
    try writeTestFile(tree, "projects/p/s.jsonl", line_a ++ "\n" ++ line_b ++ "\n");
    const added = scan.parseFileCostSince(std.testing.io, a, transcript, 0).?.cost - first.last_transcript_cost;
    files = sessionFiles(std.testing.io, a, transcript);
    record(std.testing.io, a, tree.root, "s", transcript, .{ .total = 0.5 + added + 0.3 }, files, &.{}, 2000);
    const second = readState(std.testing.io, a, path) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(@as(f64, 0.3), incrementSum(second), 1e-9);
}

test "record counts a workflow log under subagents as transcript cost" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = try TestTree.init(a);
    defer tree.deinit();
    const io = std.testing.io;
    try tree.tmp.dir.createDirPath(io, "projects/p/s/subagents/workflows/wf_x");
    try writeTestFile(tree, "projects/p/s.jsonl", line_a ++ "\n");
    const transcript = try tree.path("projects/p/s.jsonl");
    const main_cost = scan.parseFileCostSince(io, a, transcript, 0).?.cost;
    record(io, a, tree.root, "s", transcript, .{ .total = main_cost }, sessionFiles(io, a, transcript), &.{}, 1000);

    // The workflow's request is in the total and in its own log.
    const nested = "projects/p/s/subagents/workflows/wf_x/agent-1.jsonl";
    try writeTestFile(tree, nested, line_b ++ "\n");
    const nested_cost = scan.parseFileCostSince(io, a, try tree.path(nested), 0).?.cost;
    record(io, a, tree.root, "s", transcript, .{ .total = main_cost + nested_cost }, sessionFiles(io, a, transcript), &.{}, 2000);

    const state = readState(io, a, statePath(a, tree.root, "s").?) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), state.increments.len);
}

/// A state as the version before 2 wrote it: its `T` left out logs nested
/// below `subagents/`, so the next `T` jumps by their lifetime cost.
fn writeV1TestState(tree: TestTree, alloc: std.mem.Allocator, id: []const u8, transcript: []const u8, transcript_cost: f64, increments: []const Increment) !void {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    try serializeState(&aw, .{
        .transcript_path = transcript,
        .last_total = transcript_cost + 1.1,
        .last_transcript_cost = transcript_cost - 1,
        .pending_negative = 0,
        .files = &.{},
        .increments = increments,
    });
    const bytes = aw.written();
    mem.writeInt(u32, bytes[magic.len..][0..4], 1, .little);
    try tree.tmp.dir.createDirPath(std.testing.io, dir_name);
    try writeTestFile(tree, try alloc.print("{s}/{s}{s}", .{ dir_name, id, state_ext }), bytes);
}

test "withUnlogged ignores a version 1 state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = try TestTree.init(a);
    defer tree.deinit();
    const now_ms = realNowMs();
    try writeV1TestState(tree, a, "s", "/p/s.jsonl", 1, &.{.{ .timestamp_ms = now_ms, .amount = 0.5 }});
    const out = withUnlogged(std.testing.io, a, tree.root, .{}, now_ms, now_ms - 1000);
    try std.testing.expectEqual(@as(f64, 0), out.today_cost);
}

test "record starts over from a version 1 state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = try TestTree.init(a);
    defer tree.deinit();
    const io = std.testing.io;
    try tree.tmp.dir.createDirPath(io, "projects/p");
    try writeTestFile(tree, "projects/p/s.jsonl", line_a ++ "\n");
    const transcript = try tree.path("projects/p/s.jsonl");
    const t = scan.parseFileCostSince(io, a, transcript, 0).?.cost;
    const total = t + 1.1;
    const now_ms = realNowMs();
    const hour: i64 = 3600 * 1000;
    const path = statePath(a, tree.root, "s").?;

    // The workflow's increment has aged out: carrying the jump in `T` as
    // pending would swallow hook cost recorded after the update.
    try writeV1TestState(tree, a, "s", transcript, t, &.{.{ .timestamp_ms = now_ms - hour, .amount = 0.1 }});
    record(io, a, tree.root, "s", transcript, .{ .total = total }, sessionFiles(io, a, transcript), &.{}, now_ms);
    record(io, a, tree.root, "s", transcript, .{ .total = total + 0.2 }, sessionFiles(io, a, transcript), &.{}, now_ms + 1000);
    var state = readState(io, a, path) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), incrementSum(state), 1e-9);
    try std.testing.expectEqual(@as(f64, 0), state.pending_negative);

    // The workflow's increment is still retained: its double count and the
    // hook cost after it are both dropped, a one-time loss the update accepts.
    try writeV1TestState(tree, a, "s", transcript, t, &.{
        .{ .timestamp_ms = now_ms - 20 * hour, .amount = 1 },
        .{ .timestamp_ms = now_ms - hour, .amount = 0.1 },
    });
    record(io, a, tree.root, "s", transcript, .{ .total = total }, sessionFiles(io, a, transcript), &.{}, now_ms);
    state = readState(io, a, path) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), state.increments.len);
}

fn writeTestState(io: Io, alloc: std.mem.Allocator, config_dir: []const u8, id: []const u8, increments: []const Increment) !void {
    const session = LockedSession.begin(io, alloc, config_dir, id) orelse return error.TestUnexpectedResult;
    defer session.close(io);
    writeState(session, io, alloc, .{
        .transcript_path = "/p/s.jsonl",
        .last_total = 0,
        .last_transcript_cost = 0,
        .pending_negative = 0,
        .files = &.{},
        .increments = increments,
    }, &.{});
}

fn realNowMs() i64 {
    return Io.Clock.real.now(std.testing.io).toMilliseconds();
}

test "withUnlogged adds every session's increments to today and the block" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = try TestTree.init(a);
    defer tree.deinit();
    const io = std.testing.io;

    const now_ms = realNowMs();
    const hour: i64 = 3600 * 1000;
    const day_start_ms = now_ms - 10 * hour;
    try writeTestState(io, a, tree.root, "s1", &.{
        .{ .timestamp_ms = now_ms - 12 * hour, .amount = 1.0 }, // before today
        .{ .timestamp_ms = now_ms - 6 * hour, .amount = 0.5 }, // today, before the block
        .{ .timestamp_ms = now_ms - hour, .amount = 0.25 }, // today and block
    });
    try writeTestState(io, a, tree.root, "s2", &.{.{ .timestamp_ms = now_ms - 2 * hour, .amount = 0.125 }});

    const base: types.ScanResult = .{
        .today_cost = 10,
        .block = .{ .start_ms = now_ms - 3 * hour, .end_ms = now_ms + 2 * hour, .cost = 2, .burn_rate_per_hr = 0 },
    };
    const out = withUnlogged(io, a, tree.root, base, now_ms, day_start_ms);
    try std.testing.expectApproxEqAbs(@as(f64, 10 + 0.5 + 0.25 + 0.125), out.today_cost, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 2 + 0.25 + 0.125), out.block.?.cost, 1e-12);
    try std.testing.expectApproxEqAbs(scan.computeBurnRate(2.375, now_ms - 3 * hour, now_ms), out.block.?.burn_rate_per_hr, 1e-12);

    // No block: increments go to today only.
    const no_block = withUnlogged(io, a, tree.root, .{ .today_cost = 1 }, now_ms, day_start_ms);
    try std.testing.expectApproxEqAbs(@as(f64, 1 + 0.875), no_block.today_cost, 1e-12);
    try std.testing.expectEqual(@as(?types.BlockInfo, null), no_block.block);
}

test "withUnlogged deletes stale states and abandoned temp files only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = try TestTree.init(a);
    defer tree.deinit();
    const io = std.testing.io;

    const now_ms = realNowMs();
    try writeTestState(io, a, tree.root, "s1", &.{.{ .timestamp_ms = now_ms, .amount = 0.5 }});
    // A temp file is a half-written state; it must never be summed.
    try writeTestFile(tree, dir_name ++ "/s2.bin.abc.tmp", "garbage");
    try writeTestFile(tree, dir_name ++ "/s1.bin" ++ receipt_ext, "receipt");
    const dir_rel = dir_name;

    // Within both limits: everything stays, the temp file is not read.
    var out = withUnlogged(io, a, tree.root, .{}, now_ms, now_ms - 1000);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), out.today_cost, 1e-12);
    try tree.tmp.dir.access(io, dir_rel ++ "/s1.bin", .{});
    try tree.tmp.dir.access(io, dir_rel ++ "/s2.bin.abc.tmp", .{});

    // Two minutes on: the temp file is abandoned, the state still live.
    out = withUnlogged(io, a, tree.root, .{}, now_ms + 2 * 60 * 1000, now_ms - 1000);
    try tree.tmp.dir.access(io, dir_rel ++ "/s1.bin", .{});
    try std.testing.expectError(error.FileNotFound, tree.tmp.dir.access(io, dir_rel ++ "/s2.bin.abc.tmp", .{}));

    // Past retention: the state goes, and with it its increments.
    out = withUnlogged(io, a, tree.root, .{}, now_ms + retention_ms + 60 * 1000, now_ms - 1000);
    try std.testing.expectEqual(@as(f64, 0), out.today_cost);
    try std.testing.expectError(error.FileNotFound, tree.tmp.dir.access(io, dir_rel ++ "/s1.bin", .{}));
    try std.testing.expectError(error.FileNotFound, tree.tmp.dir.access(io, dir_rel ++ "/s1.bin" ++ receipt_ext, .{}));
}

test "record skips an observation whose transcript cannot be read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = try TestTree.init(a);
    defer tree.deinit();
    const io = std.testing.io;
    try tree.tmp.dir.createDirPath(io, "projects/p");
    try writeTestFile(tree, "projects/p/s.jsonl", line_a ++ "\n");
    const transcript = try tree.path("projects/p/s.jsonl");

    const now_ms = realNowMs();
    record(io, a, tree.root, "s", transcript, .{ .total = 0.5 }, sessionFiles(io, a, transcript), &.{}, now_ms);
    const path = statePath(a, tree.root, "s").?;
    const before = readState(io, a, path) orelse return error.TestUnexpectedResult;

    // Stat'ed at a new size, gone by the time it is parsed.
    try tree.tmp.dir.deleteFile(io, "projects/p/s.jsonl");
    const vanished = [_]scan.FileInfo{.{ .path = transcript, .size = 99999 }};
    record(io, a, tree.root, "s", transcript, .{ .total = 0.5 }, &vanished, &.{}, now_ms + 1000);

    const after = readState(io, a, path) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), after.increments.len);
    try std.testing.expectEqual(before.last_transcript_cost, after.last_transcript_cost);
}

test "record starts over from a state past retention" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = try TestTree.init(a);
    defer tree.deinit();
    const io = std.testing.io;
    try tree.tmp.dir.createDirPath(io, "projects/p");
    try writeTestFile(tree, "projects/p/s.jsonl", line_a ++ "\n");
    const transcript = try tree.path("projects/p/s.jsonl");

    const now_ms = realNowMs();
    record(io, a, tree.root, "s", transcript, .{ .total = 0.5 }, sessionFiles(io, a, transcript), &.{}, now_ms);
    // Unobserved for longer than retention, the gap grew by 2.
    const later = now_ms + retention_ms + 60 * 1000;
    record(io, a, tree.root, "s", transcript, .{ .total = 2.5 }, sessionFiles(io, a, transcript), &.{}, later);

    const state = readState(io, a, statePath(a, tree.root, "s").?) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), state.increments.len);
    try std.testing.expectEqual(@as(f64, 2.5), state.last_total);
}

test "record and standalone cleanup use the same receipt and the same 25-hour boundary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const now = realNowMs();
    const cutoff = now - retention_ms;
    const first = cutoff - 1000;
    const Case = struct { anchor: i64, latest: i64, live: bool };
    for ([_]Case{
        .{ .anchor = first, .latest = now - 2000, .live = true },
        .{ .anchor = first, .latest = cutoff, .live = true },
        .{ .anchor = first, .latest = cutoff - 1, .live = false },
        .{ .anchor = first + 1, .latest = now - 2000, .live = false },
        .{ .anchor = first, .latest = now + retention_ms, .live = false },
    }) |case| {
        for ([_]bool{ false, true }) |standalone| {
            var tree = try TestTree.init(a);
            defer tree.deinit();
            const log = try tree.path("s.jsonl");
            try writeTestFile(tree, "s.jsonl", "");
            const path = statePath(a, tree.root, "s").?;
            record(io, a, tree.root, "s", log, .{ .total = 2 }, &.{}, &.{}, first);
            try setTestMtime(io, path, first);
            var receipt: [16]u8 = undefined;
            mem.writeInt(i64, receipt[0..8], case.anchor, .little);
            mem.writeInt(i64, receipt[8..16], case.latest, .little);
            const name = dir_name ++ "/s.bin" ++ receipt_ext;
            try writeTestFile(tree, name, &receipt);
            try setTestMtime(io, try tree.path(name), first);

            if (standalone) {
                _ = withUnlogged(io, a, tree.root, .{}, now, now - 100);
                if (case.live) {
                    try Io.Dir.cwd().access(io, path, .{});
                    try tree.tmp.dir.access(io, name, .{});
                } else {
                    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, path, .{}));
                    try std.testing.expectError(error.FileNotFound, tree.tmp.dir.access(io, name, .{}));
                }
            }
            for ([_]i64{ now, now + 1 }) |at| {
                record(io, a, tree.root, "s", log, .{ .total = 2.25 }, &.{}, &.{}, at);
                try std.testing.expectEqual(@as(f64, if (case.live) 0.25 else 0), withUnlogged(io, a, tree.root, .{}, at, now - 100).today_cost);
            }
        }
    }
}

test "a paused zero observation admits the next paid report only after recording the reset" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const t = realNowMs();
    for ([_]f64{ 0, 0.10 }) |previous_cost| {
        var tree = try TestTree.init(a);
        defer tree.deinit();
        const log = try tree.path("s.jsonl");
        try writeTestFile(tree, "s.jsonl", "");
        record(io, a, tree.root, "s", log, .{ .total = 0, .duration_ms = 10 }, &.{}, &.{}, t);
        record(io, a, tree.root, "s", log, .{ .total = previous_cost, .duration_ms = 30 }, &.{}, &.{}, t + 20);
        {
            const scanning = LockedSession.begin(io, a, tree.root, "s").?;
            defer scanning.close(io);
            // Exercise the sweep at the point where the CLI is reading transcripts.
            try setTestMtime(io, try tree.path(dir_name ++ "/s.bin.lock"), t - retention_ms - 1);
            _ = withUnlogged(io, a, tree.root, .{}, t + 40, t);
            try std.testing.expect(LockedSession.acquire(io, a, scanning.path, true) == null);
            const other = LockedSession.acquire(io, a, statePath(a, tree.root, "other").?, true).?;
            other.close(io);
            recordReport(scanning, io, a, log, .{ .total = 0, .duration_ms = 10 }, &.{}, &.{}, t + 40);
        }
        for ([_]i64{ t + 60, t + 80 }) |at| {
            record(io, a, tree.root, "s", log, .{ .total = 0.25, .duration_ms = 50 }, &.{}, &.{}, at);
            try std.testing.expectApproxEqAbs(previous_cost + 0.25, withUnlogged(io, a, tree.root, .{}, at, t).today_cost, epsilon);
        }
    }
}

test "record skips an observation whose transcript fails mid-read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = try TestTree.init(a);
    defer tree.deinit();
    const io = std.testing.io;
    try tree.tmp.dir.createDirPath(io, "projects/p");
    try writeTestFile(tree, "projects/p/s.jsonl", line_a ++ "\n");
    const transcript = try tree.path("projects/p/s.jsonl");

    const now_ms = realNowMs();
    record(io, a, tree.root, "s", transcript, .{ .total = 0.5 }, sessionFiles(io, a, transcript), &.{}, now_ms);

    // A directory at the path opens, then fails on read.
    try tree.tmp.dir.deleteFile(io, "projects/p/s.jsonl");
    try tree.tmp.dir.createDirPath(io, "projects/p/s.jsonl");
    const broken = [_]scan.FileInfo{.{ .path = transcript, .size = 99999 }};
    record(io, a, tree.root, "s", transcript, .{ .total = 0.5 }, &broken, &.{}, now_ms + 1000);

    const state = readState(io, a, statePath(a, tree.root, "s").?) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), state.increments.len);
}

fn stateMtimeMs(io: Io, path: []const u8) !i64 {
    const st = try Io.Dir.cwd().statFile(io, path, .{});
    return @intCast(@divFloor(st.mtime.nanoseconds, std.time.ns_per_ms));
}

test "record leaves an unchanged state file untouched" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = try TestTree.init(a);
    defer tree.deinit();
    const io = std.testing.io;
    try tree.tmp.dir.createDirPath(io, "projects/p");
    try writeTestFile(tree, "projects/p/s.jsonl", line_a ++ "\n");
    const transcript = try tree.path("projects/p/s.jsonl");
    const path = statePath(a, tree.root, "s").?;

    const now_ms = realNowMs();
    record(io, a, tree.root, "s", transcript, .{ .total = 0.5 }, sessionFiles(io, a, transcript), &.{}, now_ms);
    // Back-date the file so a rewrite would show in its mtime.
    const old_ms = now_ms - 3600 * 1000;
    {
        var f = try Io.Dir.openFileAbsolute(io, path, .{});
        defer f.close(io);
        try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(@as(i96, old_ms) * std.time.ns_per_ms) } });
    }

    record(io, a, tree.root, "s", transcript, .{ .total = 0.5 }, sessionFiles(io, a, transcript), &.{}, now_ms + 1000);
    try std.testing.expectEqual(old_ms, try stateMtimeMs(io, path));
    try std.testing.expectEqual(now_ms + 1000, readLiveState(io, a, path, now_ms + 1000).?.reportTime());

    record(io, a, tree.root, "s", transcript, .{ .total = 0.75 }, sessionFiles(io, a, transcript), &.{}, now_ms + 2000);
    try std.testing.expect(try stateMtimeMs(io, path) > old_ms);
    try std.testing.expectEqual(now_ms + 2000, readLiveState(io, a, path, now_ms + 2000).?.reportTime());
}

test "zero ledger scopes old and late logs, preserves previous corrections and absorbs same-period catch-up" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = try TestTree.init(a);
    defer tree.deinit();
    const io = std.testing.io;
    const start = @import("time.zig").parseIso8601ToMs("2025-06-15T10:01:00Z").?;
    const transcript = try tree.path("p/s.jsonl");
    try tree.tmp.dir.createDirPath(io, "p/s/subagents");
    try writeTestFile(tree, "p/s.jsonl", line_a ++ "\n" ++ line_b ++ "\n");
    const path = statePath(a, tree.root, "s").?;

    markSessionStart(io, a, tree.root, "s");
    try writeV2TestState(tree, transcript, .{ .total = 6, .transcript_cost = 5, .increments = &.{.{ .timestamp_ms = start - 1000, .amount = 1 }} });
    const marker = try Io.Dir.openFileAbsolute(io, try tree.path(dir_name ++ "/s.bin.start"), .{});
    defer marker.close(io);
    try marker.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(@as(i96, start + 1000) * std.time.ns_per_ms) } });
    const files = sessionFiles(io, a, transcript);
    record(io, a, tree.root, "s", transcript, .{ .total = 0, .duration_ms = 1000 }, files, &.{}, start + 2000);
    const zero = readState(io, a, path).?;
    try std.testing.expectEqual(start + 1000, zero.start_ms);
    try std.testing.expectEqual(@as(f64, 0), zero.pending_negative);
    try std.testing.expectEqual(@as(f64, 1), incrementSum(zero));

    // A pre-start subagent file may only become visible after the reset.
    try writeTestFile(tree, "p/s/subagents/old.jsonl", line_a ++ "\n");
    record(io, a, tree.root, "s", transcript, .{ .total = 0.2 }, sessionFiles(io, a, transcript), &.{}, start + 3000);
    record(io, a, tree.root, "s", transcript, .{ .total = 0.2 }, sessionFiles(io, a, transcript), &.{}, start + 4000);
    const after = readState(io, a, path).?;
    try std.testing.expectApproxEqAbs(@as(f64, 1.2), incrementSum(after), 1e-12);
    const sums = withUnlogged(io, a, tree.root, .{ .block = .{ .cost = 0, .start_ms = start, .end_ms = start + 5000, .burn_rate_per_hr = 0 } }, start + 4000, start - 2000);
    try std.testing.expectApproxEqAbs(@as(f64, 1.2), sums.today_cost, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), sums.block.?.cost, 1e-12);

    const lagging = try observe(a, after, transcript, 0.2, 3, &.{}, start + 5000, 0);
    try std.testing.expectEqual(@as(f64, 1), incrementSum(lagging));
}

test "a restored paid ledger uses its matching checkpoint across a pause" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = try TestTree.init(a);
    defer tree.deinit();
    const io = std.testing.io;
    const start = @import("time.zig").parseIso8601ToMs("2025-06-15T10:01:00Z").?;
    const transcript = try tree.path("s.jsonl");
    const checkpoint = try a.print("{{\"type\":\"cost-state\",\"sessionId\":\"s\",\"startTime\":{d},\"totalCostUSD\":2,\"totalDuration\":1000}}\n", .{start});
    try writeTestFile(tree, "s.jsonl", try mem.concat(a, u8, &.{ line_a ++ "\n" ++ line_b ++ "\n", checkpoint }));
    const now_ms = start + 86400000;
    for ([_]Report{ .{ .total = 1, .duration_ms = 2000 }, .{ .total = 2, .duration_ms = 500 }, .{ .total = 2 } }) |report| {
        try std.testing.expect(assessCheckpoint(latestCheckpoint(io, a, transcript, "s", &.{}, true), report, null, now_ms) != .period);
    }
    const report = Report{ .total = 2, .duration_ms = 2000 };
    try std.testing.expect(assessCheckpoint(latestCheckpoint(io, a, transcript, "other", &.{}, true), report, null, now_ms) == .unavailable);
    record(io, a, tree.root, "s", transcript, report, sessionFiles(io, a, transcript), &.{}, now_ms);
    const state = readState(io, a, statePath(a, tree.root, "s").?).?;
    try std.testing.expectEqual(start, state.start_ms);
    try std.testing.expectApproxEqAbs(@as(f64, 0.009), state.last_transcript_cost, 1e-12);
    try std.testing.expectEqual(@as(f64, 0), incrementSum(state));
}

fn setTestMtime(io: Io, path: []const u8, ms: i64) !void {
    const f = try Io.Dir.openFileAbsolute(io, path, .{});
    defer f.close(io);
    try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(@as(i96, ms) * std.time.ns_per_ms) } });
}

fn testCheckpoint(a: std.mem.Allocator, start: i64, total: f64) ![]const u8 {
    return a.print("{{\"type\":\"cost-state\",\"sessionId\":\"s\",\"startTime\":{d},\"totalCostUSD\":{d},\"totalDuration\":100}}\n", .{ start, total });
}

test "a checkpoint already present at zero cannot take over as the paid counter catches up" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const day = fixture_midnight;
    const start = day + 12 * 3600000;
    const log =
        \\{"timestamp":"2025-06-15T10:01:00Z","requestId":"r","message":{"id":"m","model":"claude-sonnet-4-6","usage":{"input_tokens":100000}}}
    ;
    const original = try mem.concat(a, u8, &.{ log ++ "\n", try testCheckpoint(a, day, 0.30) });
    for ([_]bool{ true, false }) |hook| {
        var tree = try TestTree.init(a);
        defer tree.deinit();
        const transcript = try tree.path("s.jsonl");
        try writeTestFile(tree, "s.jsonl", original);
        if (hook) {
            markSessionStart(io, a, tree.root, "s");
            try setTestMtime(io, try tree.path(dir_name ++ "/s.bin.start"), start);
        }
        for ([_]f64{ 0, 0.20, 0.30, 0.31, 0.31, 0.36 }, 0..) |total, i| {
            if (i == 5) try writeTestFile(tree, "s.jsonl", try mem.concat(a, u8, &.{ original, try testCheckpoint(a, start - 10, 0.36) }));
            const now = start + 50 + @as(i64, @intCast(i)) * 100;
            record(io, a, tree.root, "s", transcript, .{ .total = total, .duration_ms = now - start }, sessionFiles(io, a, transcript), &.{}, now);
            const out = withUnlogged(io, a, tree.root, .{ .today_cost = 0.30 }, now, day);
            try std.testing.expectApproxEqAbs(0.30 + total, out.today_cost, 1e-12);
        }
        try std.testing.expectEqual(start - 10, readState(io, a, statePath(a, tree.root, "s").?).?.start_ms);
    }
}

test "a paid v2 state continues only a period that predates its last observation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const t = realNowMs();
    for ([_]i64{ t - 1000, t + 500 }, [_]f64{ 0.50, 0.25 }) |start, expected| {
        var tree = try TestTree.init(a);
        defer tree.deinit();
        const transcript = try tree.path("s.jsonl");
        try writeTestFile(tree, "s.jsonl", try testCheckpoint(a, start, 2.50));
        try writeV2TestState(tree, transcript, .{ .total = 2.25, .increments = &.{.{ .timestamp_ms = t, .amount = 0.25 }} });
        try setTestMtime(io, statePath(a, tree.root, "s").?, t);
        for ([_]i64{ t + 1000, t + 1100 }) |now| {
            record(io, a, tree.root, "s", transcript, .{ .total = 2.50, .duration_ms = 500 }, sessionFiles(io, a, transcript), &.{}, now);
            try std.testing.expectEqual(expected, withUnlogged(io, a, tree.root, .{}, now, t - 2000).today_cost);
        }
    }
}

fn testReportedToday(tree: TestTree, paid: f64, now: i64, day: i64) !f64 {
    return (try testDisplay(tree, "s", paid, now, day, null)).today_cost;
}

fn testDisplay(tree: TestTree, id: ?[]const u8, paid: f64, now: i64, day: i64, end: ?i64) !types.ScanResult {
    const io = std.testing.io;
    const a = tree.allocator;
    var env: std.process.Environ.Map = .init(a);
    try env.put("CLAUDE_CONFIG_DIR", tree.root);
    const path = if (id) |s| try tree.path(try a.print("projects/p/{s}.jsonl", .{s})) else "";
    const files = if (id != null) sessionFiles(io, a, path) else &.{};
    const output = scan.scanTranscripts(io, &env, a, now, day, end, files) orelse return error.TestUnexpectedResult;
    if (id) |s| record(io, a, tree.root, s, path, .{ .total = paid, .duration_ms = 1000 }, files, output.files, now);
    return reconciledCost(io, a, tree.root, output, now, day);
}

fn expectWindows(out: types.ScanResult, today: f64, block: f64) !void {
    try std.testing.expectApproxEqAbs(today, out.today_cost, epsilon);
    try std.testing.expectApproxEqAbs(block, (out.block orelse return error.TestUnexpectedResult).cost, epsilon);
}

const fixture_midnight = 1749945600000; // 2025-06-15 00:00 UTC
const prior_charge =
    \\{"timestamp":"2025-06-14T23:58:00Z","requestId":"r","message":{"id":"m","model":"claude-sonnet-4-6","usage":{"input_tokens":100000}}}
++ "\n";

test "cross-file prices merge only identified replays and accept a newer zero price" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const main: FileRecord = .{ .path = "s.jsonl", .size = 1, .cost = 0.60, .history = try .fromRows(a, &.{
        .{ .timestamp_ms = 1, .hash = 1, .cost = 0.30, .last_cost = 0.30 },
        .{ .timestamp_ms = 1, .cost = 0.30, .last_cost = 0.30 },
    }) };
    const sub: FileRecord = .{ .path = "s/subagents/a.jsonl", .size = 1, .cost = 0.60, .history = try .fromRows(a, &.{
        .{ .timestamp_ms = 2, .hash = 1, .cost = 0, .last_cost = 0 },
        .{ .timestamp_ms = 1, .hash = 2, .cost = 0.30, .last_cost = 0.30 },
        .{ .timestamp_ms = 1, .cost = 0.30, .last_cost = 0.30 },
    }) };
    for ([_][2]FileRecord{ .{ main, sub }, .{ sub, main } }) |files| {
        const t = try transcriptCost(std.testing.io, a, &.{}, &.{}, &files, 0, .none);
        try std.testing.expectApproxEqAbs(0.90, t.total, epsilon);
    }
}

test "session replays keep a separate correction across files, including after the source disappears" {
    const midnight = fixture_midnight;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const main = "projects/p/s.jsonl";
    const child = "projects/p/s/subagents/workflows/w/agent.jsonl";
    for ([_]bool{ false, true }) |child_first| {
        var tree = try TestTree.init(a);
        defer tree.deinit();
        try tree.tmp.dir.createDirPath(std.testing.io, "projects/p/s/subagents/workflows/w");
        try writeTestFile(tree, main, "");
        try writeTestFile(tree, child, "");
        const first = if (child_first) child else main;
        const copy = if (child_first) main else child;
        const day = midnight - std.time.ms_per_day;
        const end = midnight + 3600000;
        _ = try testDisplay(tree, "s", 0, midnight - 180000, day, end);
        try writeTestFile(tree, first, prior_charge);
        _ = try testDisplay(tree, "s", 0.30, midnight - 115000, day, end);
        try expectWindows(try testDisplay(tree, "s", 0.60, midnight - 110000, day, end), 0.60, 0.60);
        try writeTestFile(tree, copy, prior_charge);
        for ([_]?[]const u8{ "b", null, "s" }) |id|
            try expectWindows(try testDisplay(tree, id, if (id != null and mem.eql(u8, id.?, "s")) 0.60 else 0, midnight - 60000, day, end), 0.60, 0.60);
        try tree.tmp.dir.deleteFile(std.testing.io, first);
        try expectWindows(try testDisplay(tree, "s", 0.60, midnight - 10000, day, end), 0.60, 0.60);
    }
}

test "late and timely requests cancel the same receipt across midnight, including a simultaneous new charge" {
    const midnight = fixture_midnight;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const main = "projects/p/s.jsonl";
    const end = midnight + 3600000;
    const day = midnight - std.time.ms_per_day;
    for ([_]enum { early, together, late }{ .early, .together, .late }) |order| {
        var tree = try TestTree.init(arena.allocator());
        defer tree.deinit();
        try tree.tmp.dir.createDirPath(std.testing.io, "projects/p");
        try writeTestFile(tree, main, "");
        _ = try testDisplay(tree, "s", 0, midnight - 180000, day, end);
        if (order == .early) try writeTestFile(tree, main, prior_charge);
        _ = try testDisplay(tree, "s", 0.30, midnight - 110000, day, end);
        if (order == .together) try writeTestFile(tree, main, prior_charge);
        _ = try testDisplay(tree, "s", 0.50, midnight + 1000, midnight, end);
        if (order == .late) try writeTestFile(tree, main, prior_charge);
        for ([_]?[]const u8{ null, "s", null }) |id|
            try expectWindows(try testDisplay(tree, id, 0.50, midnight + 61000, midnight, end), 0.20, 0.50);
    }
}

test "closing a period settles only the old logged charge, even if the owner has already switched" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = fixture_midnight;
    const day = t - std.time.ms_per_day;
    const end = t + 3600000;
    const main = "projects/p/s.jsonl";
    const new = try mem.replaceOwned(u8, a, try mem.replaceOwned(u8, a, prior_charge, "\"r\"", "\"next\""), "23:58:00", "23:58:30");
    const old_cp = try testCheckpoint(a, t - 3600000, 0.60);
    const new_log = try mem.concat(a, u8, &.{ new, try testCheckpoint(a, t - 90000, 0.30) });
    for ([_]enum { timely, together, later, after_zero_reset }{ .timely, .together, .later, .after_zero_reset }) |arrival| {
        for ([_]?[]const u8{ "s", "b", null }) |first| {
            var tree = try TestTree.init(a);
            defer tree.deinit();
            try tree.tmp.dir.createDirPath(std.testing.io, "projects/p");
            try writeTestFile(tree, main, "");
            _ = try testDisplay(tree, "s", 0, t - 180000, day, end);
            try writeTestFile(tree, main, try mem.concat(a, u8, &.{ old_cp, if (arrival == .timely) prior_charge else "" }));
            _ = try testDisplay(tree, "s", 0.60, t - 110000, day, end);
            if (arrival == .after_zero_reset) _ = try testDisplay(tree, "s", 0, t - 89000, day, end);
            const later = arrival == .later or arrival == .after_zero_reset;
            const at_switch = try mem.concat(a, u8, &.{ old_cp, if (later) "" else prior_charge, new_log });
            try writeTestFile(tree, main, at_switch);
            for ([_]?[]const u8{ first, "s" }) |id| try expectWindows(try testDisplay(tree, id, 0.30, t - 55000, day, end), 0.90, 0.90);
            if (later) try writeTestFile(tree, main, try mem.concat(a, u8, &.{ at_switch, prior_charge }));
            for ([_]?[]const u8{ first, "s", null }) |id| try expectWindows(try testDisplay(tree, id, 0.30, t - 20000, day, end), 0.90, 0.90);
            try expectWindows(try testDisplay(tree, "s", 0.40, t - 10000, day, end), 1.00, 1.00);
        }
    }
}

test "closed receipts keep their value across checkpoint order and log restoration" {
    const io = std.testing.io;
    const main = "projects/p/s.jsonl";
    const child = "projects/p/s/subagents/old.jsonl";
    const t = fixture_midnight;
    const day = t - std.time.ms_per_day;
    const end = t + 3600000;
    for ([_]bool{ false, true }) |marked| {
        for ([_]bool{ false, true }) |checkpoint_first| {
            {
                var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer arena.deinit();
                const a = arena.allocator();
                var tree = try TestTree.init(a);
                defer tree.deinit();
                try tree.tmp.dir.createDirPath(io, "projects/p/s/subagents");
                try writeTestFile(tree, main, "");
                try writeTestFile(tree, child, "");
                _ = try testDisplay(tree, "s", 0, t - 180000, day, end);
                const first = try testCheckpoint(a, t - 3600000, 0.60);
                try writeTestFile(tree, main, first);
                try writeTestFile(tree, child, prior_charge);
                try expectWindows(try testDisplay(tree, "s", 0.60, t - 110000, day, end), 0.60, 0.60);

                const paid: f64 = if (marked) 0.30 else 0.60;
                const expected = 0.60 + paid;
                const restart = t - 90000;
                if (marked) {
                    markSessionStart(io, a, tree.root, "s");
                    try setTestMtime(io, try tree.path(dir_name ++ "/s.bin.start"), restart + 1);
                }
                const unique = try mem.replaceOwned(u8, a, prior_charge, "\"r\"", "\"new\"");
                const new_request = try mem.replaceOwned(u8, a, try mem.replaceOwned(u8, a, unique, "23:58:00", "23:59:00"), "100000", if (marked) "100000" else "200000");
                const without_checkpoint = try mem.concat(a, u8, &.{ first, new_request });
                if (!checkpoint_first) {
                    try writeTestFile(tree, main, without_checkpoint);
                    _ = try testDisplay(tree, "s", paid, t - 50000, day, end);
                }
                const both = try mem.concat(a, u8, &.{ without_checkpoint, try testCheckpoint(a, restart, paid) });
                try writeTestFile(tree, main, both);
                try writeTestFile(tree, "projects/p/b.jsonl", "{}\n");
                for ([_]?[]const u8{ "b", null, "s" }) |id|
                    try expectWindows(try testDisplay(tree, id, paid, t - 40000, day, end), expected, expected);

                const late = try mem.replaceOwned(u8, a, try mem.replaceOwned(u8, a, prior_charge, "\"r\"", "\"late\""), "100000", "50000");
                try writeTestFile(tree, main, try mem.concat(a, u8, &.{ both, late }));
                try writeTestFile(tree, "projects/p/b.jsonl", "{}\n{}\n");
                for ([_]?[]const u8{ "b", "s", null }) |id|
                    try expectWindows(try testDisplay(tree, id, paid, t - 30000, day, end), expected, expected);
                for (0..2) |cycle| {
                    const now = t - 20000 + @as(i64, @intCast(cycle)) * 5000;
                    try writeTestFile(tree, child, "");
                    _ = try testDisplay(tree, "s", paid, now, day, end);
                    try writeTestFile(tree, child, prior_charge);
                    for ([_]?[]const u8{ "s", null }) |id|
                        try expectWindows(try testDisplay(tree, id, paid, now + 1000, day, end), expected, expected);
                }
            }
        }
    }
}

test "an unchanged paid report between today's log and its bill keeps yesterday's correction on yesterday" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = fixture_midnight;
    const main = "projects/p/s.jsonl";
    const today = try mem.replaceOwned(u8, a, prior_charge, "14T23:58:00", "15T00:00:00");
    for ([_]i64{ t + 3600000, t + 5 * 3600000 }) |end| {
        const includes_yesterday = end < t + 5 * 3600000;
        for ([_]bool{ false, true }) |intervening| {
            var tree = try TestTree.init(a);
            defer tree.deinit();
            try tree.tmp.dir.createDirPath(std.testing.io, "projects/p");
            try writeTestFile(tree, main, "");
            _ = try testDisplay(tree, "s", 0, t - 120000, t - std.time.ms_per_day, end);
            _ = try testDisplay(tree, "s", 0.30, t - 60000, t - std.time.ms_per_day, end);
            try writeTestFile(tree, main, today);
            if (intervening) {
                for ([_]?[]const u8{ "s", "s", null }) |id| try expectWindows(try testDisplay(tree, id, 0.30, t + 1000, t, end), 0.30, 0.30);
            }
            for ([_]f64{ 0.45, 0.60, 0.70 }) |paid| {
                const expected = @max(0.30, paid - 0.30);
                for ([_]?[]const u8{ "s", null }) |id| try expectWindows(try testDisplay(tree, id, paid, t + 5000, t, end), expected, if (includes_yesterday) paid else expected);
            }
        }
    }
}

test "a closed period explains yesterday's and today's receipts on the same dates after replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = fixture_midnight;
    const period = Period{ .start_ms = t - 10000, .end_ms = t + 10000 };
    var receipts = [_]Increment{
        .{ .period = period, .timestamp_ms = t - 100, .amount = 0.30, .logged_basis = 0.03 },
        .{ .period = period, .timestamp_ms = t + 100, .amount = 0.20 },
    };
    const prices = [_]DatedCost{
        .{ .timestamp_ms = t - 200, .amount = 0.28 },
        .{ .timestamp_ms = t + 80, .amount = 0.10 },
    };
    for ([_][]const DatedCost{ &prices, &.{}, &prices }) |log| {
        projectReceipts(&receipts, try loggedByReceipt(a, &receipts, log));
        const today_log: f64 = if (log.len > 0) 0.10 else 0;
        try std.testing.expectApproxEqAbs(@as(f64, 0.20), receipts[1].amount - receipts[1].covered + today_log, epsilon);
        try std.testing.expectApproxEqAbs(if (log.len > 0) @as(f64, 0.25) else 0, receipts[0].covered, epsilon);
    }
}

test "a new-period checkpoint protects corrections whichever session reads the log first" {
    const midnight = fixture_midnight;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const main = "projects/p/s.jsonl";
    const day = midnight - std.time.ms_per_day;
    const end = midnight + 3600000;
    for ([_]?[]const u8{ "b", null, "s" }) |first| {
        var tree = try TestTree.init(a);
        defer tree.deinit();
        try tree.tmp.dir.createDirPath(std.testing.io, "projects/p");
        try writeTestFile(tree, main, "");
        _ = try testDisplay(tree, "s", 0, midnight - 300000, day, end);
        _ = try testDisplay(tree, "s", 0.30, midnight - 240000, day, end);
        try writeTestFile(tree, main, try mem.concat(a, u8, &.{ prior_charge, try testCheckpoint(a, midnight - 180000, 0.30) }));
        for ([_]?[]const u8{ first, "s", null }) |id|
            try expectWindows(try testDisplay(tree, id, if (id != null and mem.eql(u8, id.?, "s")) 0.30 else 0, midnight - 60000, day, end), 0.60, 0.60);
    }
}

test "confirming a paid period after an opening price rewrite preserves earned corrections" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const rel = "projects/p/s.jsonl";
    const day = fixture_midnight;
    const first =
        \\{"timestamp":"2025-06-15T10:01:00Z","requestId":"r","message":{"id":"m","model":"claude-sonnet-4-6","usage":{"input_tokens":10000}}}
    ;
    const rewritten = try mem.replaceOwned(u8, a, first, "10000", "90000");
    try std.testing.expectEqual(first.len, rewritten.len);
    const Case = struct { start: i64, resumed: f64, history: []const u8 = "", history_cost: f64 = 0 };
    for ([_]Case{
        .{ .start = day, .resumed = 2.49 },
        .{ .start = day + 11 * 3600000, .resumed = 2.25 },
        .{ .start = day + 10 * 3600000 + 30000, .resumed = 2.49, .history = line_a ++ "\n", .history_cost = 0.0045 },
    }) |case| {
        var tree = try TestTree.init(a);
        defer tree.deinit();
        try tree.tmp.dir.createDirPath(io, "projects/p");
        try writeTestFile(tree, rel, try mem.concat(a, u8, &.{ case.history, first ++ "\n" }));
        for ([_]f64{ 2, 2.25, case.resumed, case.resumed }, [_]f64{ 0.03, 0.28, 0.52, 0.52 }, 0..) |paid, today, i| {
            if (i == 2) try writeTestFile(tree, rel, try mem.concat(a, u8, &.{ case.history, rewritten, "\n", try testCheckpoint(a, case.start, paid) }));
            const now = day + 12 * 3600000 + @as(i64, @intCast(i)) * 600000;
            try std.testing.expectApproxEqAbs(today + case.history_cost, try testReportedToday(tree, paid, now, day), 1e-12);
        }
    }
}

test "confirming a period while a subagent log is absent preserves corrections on restore" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const rel = "projects/p/s.jsonl";
    const child = "projects/p/s/subagents/old.jsonl";
    const day = fixture_midnight;
    const history =
        \\{"timestamp":"2025-06-14T23:00:00Z","message":{"id":"m","model":"claude-sonnet-4-6","usage":{"input_tokens":100000}},"requestId":"old"}
    ;
    for ([_][]const u8{ "", line_a ++ "\n" }) |in_period| {
        var tree = try TestTree.init(a);
        defer tree.deinit();
        try tree.tmp.dir.createDirPath(io, "projects/p/s/subagents");
        try writeTestFile(tree, rel, "");
        try writeTestFile(tree, child, try mem.concat(a, u8, &.{ history ++ "\n", in_period }));
        for ([_]f64{ 2, 2.25, 2.50, 2.50, 2.50, 2.60, 2.60 }, [_]f64{ 0, 0.25, 0.50, 0.50, 0.50, 0.60, 0.60 }, 0..) |paid, expected, i| {
            if (i == 2) {
                try tree.tmp.dir.rename(child, tree.tmp.dir, "away.jsonl", io);
                try writeTestFile(tree, rel, try testCheckpoint(a, day, paid));
            }
            const restore_at: usize = if (in_period.len == 0) 3 else 6;
            if (i == 3) try writeTestFile(tree, rel, "");
            if (i == restore_at) try tree.tmp.dir.rename("away.jsonl", tree.tmp.dir, child, io);
            if (i == 6) {
                const late_history = try mem.replaceOwned(u8, a, history, "\"old\"", "\"late-old\"");
                try writeTestFile(tree, child, try mem.concat(a, u8, &.{ history ++ "\n", in_period, late_history, "\n" }));
            }
            const now = day + 12 * 3600000 + @as(i64, @intCast(i)) * 600000;
            const logged: f64 = if (in_period.len > 0 and (i < 2 or i >= restore_at)) 0.0045 else 0;
            try std.testing.expectApproxEqAbs(expected + logged, try testReportedToday(tree, paid, now, day), 1e-12);
        }
    }
}

test "a late pre-period request while a mixed child is absent never moves a correction across midnight" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const day = fixture_midnight;
    const midnight = day + 86400000;
    const main = "projects/p/s.jsonl";
    const child = "projects/p/s/subagents/mixed.jsonl";
    const history =
        \\{"timestamp":"2025-06-14T23:00:00Z","message":{"id":"m","model":"claude-sonnet-4-6","usage":{"input_tokens":100000}},"requestId":"old"}
    ;
    var tree = try TestTree.init(a);
    defer tree.deinit();
    try tree.tmp.dir.createDirPath(io, "projects/p/s/subagents");
    try writeTestFile(tree, main, "");
    try writeTestFile(tree, child, history ++ "\n" ++ line_a ++ "\n");
    _ = try testReportedToday(tree, 2, midnight - 4000000, day);
    // The last child valuation before disappearance differs from its opening.
    try writeTestFile(tree, child, history ++ "\n" ++ line_a ++ "\n" ++ line_b ++ "\n");
    _ = try testReportedToday(tree, 2.259, midnight - 3000000, day);
    try tree.tmp.dir.rename(child, tree.tmp.dir, "away.jsonl", io);
    const checkpoint = try testCheckpoint(a, day, 2.509);
    try writeTestFile(tree, main, checkpoint);
    try std.testing.expectApproxEqAbs(0.50, try testReportedToday(tree, 2.509, midnight - 2000000, day), epsilon);
    const late = try mem.replaceOwned(u8, a, history ++ "\n", "\"old\"", "\"late\"");
    try writeTestFile(tree, main, try mem.concat(a, u8, &.{ checkpoint, late }));
    try std.testing.expectApproxEqAbs(0.60, try testReportedToday(tree, 2.609, midnight - 1000000, day), epsilon);
    try tree.tmp.dir.rename("away.jsonl", tree.tmp.dir, child, io);
    try std.testing.expectApproxEqAbs(0.0, try testReportedToday(tree, 2.609, midnight + 1000, midnight), epsilon);
    try std.testing.expectApproxEqAbs(0.10, try testReportedToday(tree, 2.709, midnight + 2000, midnight), epsilon);
}

test "the paid opening prices independent requests across permutations and late insertions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const day = fixture_midnight;
    const old =
        \\{"timestamp":"2025-06-14T23:00:00Z","message":{"id":"a","model":"claude-sonnet-4-6","usage":{"input_tokens":10000}},"requestId":"old"}
    ;
    const inside =
        \\{"timestamp":"2025-06-15T10:00:00Z","message":{"id":"b","model":"claude-sonnet-4-6","usage":{"input_tokens":10000}},"requestId":"in"}
    ;
    const late = try mem.replaceOwned(u8, a, try mem.replaceOwned(u8, a, old ++ "\n", "\"old\"", "\"late\""), "10000", "100000");
    const rows = [_][]const u8{ old ++ "\n", inside ++ "\n", late };
    for ([_][3]usize{ .{ 0, 1, 2 }, .{ 1, 0, 2 }, .{ 0, 2, 1 }, .{ 1, 2, 0 }, .{ 2, 0, 1 }, .{ 2, 1, 0 } }) |order| {
        var tree = try TestTree.init(a);
        defer tree.deinit();
        try tree.tmp.dir.createDirPath(std.testing.io, "projects/p");
        const main = "projects/p/s.jsonl";
        try writeTestFile(tree, main, old ++ "\n" ++ inside ++ "\n");
        const now = day + 12 * 3600000;
        _ = try testReportedToday(tree, 2, now, day);
        _ = try testReportedToday(tree, 2.25, now + 600000, day);
        try writeTestFile(tree, main, try mem.concat(a, u8, &.{ rows[order[0]], rows[order[1]], rows[order[2]], try testCheckpoint(a, day, 2.50) }));
        try std.testing.expectApproxEqAbs(0.53, try testReportedToday(tree, 2.50, now + 1200000, day), epsilon);
        try std.testing.expectApproxEqAbs(0.63, try testReportedToday(tree, 2.60, now + 1800000, day), epsilon);
    }
}

/// A ledger whose absent subagent log was priced over its whole lifetime,
/// so how much of that price precedes the period is unknown.
fn writeUnscopedLogState(tree: TestTree, day: i64, now: i64, amounts: struct { paid: f64, saved: f64, correction: f64 }) ![]const u8 {
    const io = std.testing.io;
    const a = tree.allocator;
    const main = "projects/p/s.jsonl";
    const child = "projects/p/s/subagents/old.jsonl";
    try tree.tmp.dir.createDirPath(io, "projects/p/s/subagents");
    try tree.tmp.dir.createDirPath(io, dir_name);
    try writeTestFile(tree, main, try testCheckpoint(a, day, amounts.paid));
    var bytes: Io.Writer.Allocating = .init(a);
    try serializeState(&bytes, .{
        .transcript_path = try tree.path(main),
        .last_total = amounts.paid,
        .last_transcript_cost = amounts.saved,
        .pending_negative = 0,
        .files = &.{.{ .path = try tree.path(child), .size = unknown_scope_size, .cost = amounts.saved, .priced_by_ms = now }},
        .increments = &.{.{ .timestamp_ms = now - 1000, .amount = amounts.correction }},
        .start_ms = day,
        .baseline_ms = day,
    });
    try writeTestFile(tree, dir_name ++ "/s.bin", bytes.written());
    return child;
}

test "restoring an unchanged unscoped log preserves corrections for both lifetime and scoped saved prices" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const day = fixture_midnight;
    const now = day + 12 * 3600000;
    const before =
        \\{"timestamp":"2025-06-14T23:00:00Z","message":{"model":"claude-sonnet-4-6","usage":{"input_tokens":100000}}}
    ;
    const inside =
        \\{"timestamp":"2025-06-15T01:00:00Z","message":{"model":"claude-sonnet-4-6","usage":{"input_tokens":100000}}}
    ;
    const Case = struct { log: []const u8, correction: f64, paid: f64, today: f64 };
    for ([_]Case{
        .{ .log = before ++ "\n", .correction = 0.50, .paid = 2.50, .today = 0.50 },
        .{ .log = before ++ "\n" ++ inside ++ "\n", .correction = 0.75, .paid = 1.05, .today = 1.05 },
    }) |case| {
        var tree = try TestTree.init(a);
        defer tree.deinit();
        const child = try writeUnscopedLogState(tree, day, now, .{ .paid = case.paid, .saved = 0.30, .correction = case.correction });
        try std.testing.expectApproxEqAbs(case.correction, try testReportedToday(tree, case.paid, now, day), epsilon);
        try writeTestFile(tree, child, case.log);
        for ([_]i64{ now + 600000, now + 1200000 }) |at|
            try std.testing.expectApproxEqAbs(case.today, try testReportedToday(tree, case.paid, at, day), epsilon);
        try std.testing.expectApproxEqAbs(case.today + 0.10, try testReportedToday(tree, case.paid + 0.10, now + 1800000, day), epsilon);
    }
}

test "a zero first report preserves the price history of a log absent at confirmation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const day = fixture_midnight;
    const now = day + 12 * 3600000;
    const main = "projects/p/s.jsonl";
    const child = "projects/p/s/subagents/old.jsonl";
    const old =
        \\{"timestamp":"2025-06-14T23:00:00Z","message":{"model":"claude-sonnet-4-6","usage":{"input_tokens":100000}}}
    ;
    for ([_]bool{ false, true }) |absent| {
        var tree = try TestTree.init(a);
        defer tree.deinit();
        try tree.tmp.dir.createDirPath(io, "projects/p/s/subagents");
        try writeTestFile(tree, main, "");
        try writeTestFile(tree, child, old ++ "\n");
        _ = try testReportedToday(tree, 0, now, day);
        _ = try testReportedToday(tree, 0.25, now + 600000, day);
        if (absent) try tree.tmp.dir.rename(child, tree.tmp.dir, "away", io);
        try writeTestFile(tree, main, try testCheckpoint(a, day, 0.50));
        try std.testing.expectApproxEqAbs(0.50, try testReportedToday(tree, 0.50, now + 1200000, day), epsilon);
        if (absent) try tree.tmp.dir.rename("away", tree.tmp.dir, child, io);
        try std.testing.expectApproxEqAbs(0.50, try testReportedToday(tree, 0.50, now + 1800000, day), epsilon);
        try std.testing.expectApproxEqAbs(0.60, try testReportedToday(tree, 0.60, now + 2400000, day), epsilon);
    }
}

test "confirming an earlier cutoff includes a missing request excluded by the zero report's estimate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const day = fixture_midnight;
    const t = day + 12 * 3600000;
    const main = "projects/p/s.jsonl";
    const child = "projects/p/s/subagents/child.jsonl";
    var tree = try TestTree.init(a);
    defer tree.deinit();
    try tree.tmp.dir.createDirPath(io, "projects/p/s/subagents");
    try writeTestFile(tree, main, "");
    try writeTestFile(tree, child,
        \\{"timestamp":"2025-06-15T12:00:00Z","message":{"model":"claude-sonnet-4-6","usage":{"input_tokens":100000}}}
        \\
    );
    markSessionStart(io, a, tree.root, "s");
    try setTestMtime(io, try tree.path(dir_name ++ "/s.bin.start"), t + 50);
    _ = try testReportedToday(tree, 0, t + 1020, day);
    _ = try testReportedToday(tree, 0.25, t + 600000, day);
    try tree.tmp.dir.rename(child, tree.tmp.dir, "away", io);
    try writeTestFile(tree, main, try testCheckpoint(a, t - 1, 0.50));
    // While the file is away the daily scan sees none of its $0.30.
    try std.testing.expectApproxEqAbs(0.20, try testReportedToday(tree, 0.50, t + 1200000, day), epsilon);
    try tree.tmp.dir.rename("away", tree.tmp.dir, child, io);
    try std.testing.expectApproxEqAbs(0.50, try testReportedToday(tree, 0.50, t + 1800000, day), epsilon);
}

test "a paid opening keeps a contradictory checkpoint rejected until a new one is written" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const t = realNowMs();
    for ([_]Report{ .{ .total = 2, .duration_ms = 200 }, .{ .total = 2 }, .{ .total = 2, .duration_ms = 50 } }, [_]f64{ 2.25, 2.25, 2.0 }) |first, saved| {
        var tree = try TestTree.init(a);
        defer tree.deinit();
        const log = try tree.path("s.jsonl");
        const stale = try testCheckpoint(a, t - 86400000, saved);
        try writeTestFile(tree, "s.jsonl", stale);
        markSessionStart(io, a, tree.root, "s");
        record(io, a, tree.root, "s", log, first, sessionFiles(io, a, log), &.{}, t + 100);
        record(io, a, tree.root, "s", log, .{ .total = saved, .duration_ms = 500 }, sessionFiles(io, a, log), &.{}, t + 200);
        record(io, a, tree.root, "s", log, .{ .total = 2.25, .duration_ms = 600 }, sessionFiles(io, a, log), &.{}, t + 300);
        try writeTestFile(tree, "s.jsonl", try mem.concat(a, u8, &.{ stale, try testCheckpoint(a, t, 2.50) }));
        try setTestMtime(io, try tree.path(dir_name ++ "/s.bin.start"), t + 400);
        for ([_]i64{ t + 500, t + 600 }) |now| {
            record(io, a, tree.root, "s", log, .{ .total = 2.50, .duration_ms = 1000 }, sessionFiles(io, a, log), &.{}, now);
            try std.testing.expectEqual(@as(f64, 0.50), withUnlogged(io, a, tree.root, .{}, now, t - 2000).today_cost);
        }
    }
}

test "a contradictory checkpoint first seen after the opening cannot claim the period on catch-up" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const t = realNowMs();
    for ([_]?i64{ 500, null, 50 }, [_]f64{ 2.25, 2.25, 2.10 }) |duration, saved| {
        var tree = try TestTree.init(a);
        defer tree.deinit();
        const log = try tree.path("s.jsonl");
        try writeTestFile(tree, "s.jsonl", "");
        record(io, a, tree.root, "s", log, .{ .total = 2, .duration_ms = 40 }, sessionFiles(io, a, log), &.{}, t + 100);
        const stale = try testCheckpoint(a, t - 86400000, saved);
        try writeTestFile(tree, "s.jsonl", stale);
        record(io, a, tree.root, "s", log, .{ .total = 2.10, .duration_ms = duration }, sessionFiles(io, a, log), &.{}, t + 200);
        record(io, a, tree.root, "s", log, .{ .total = 2.25, .duration_ms = 600 }, sessionFiles(io, a, log), &.{}, t + 300);
        try writeTestFile(tree, "s.jsonl", try mem.concat(a, u8, &.{ stale, try testCheckpoint(a, t, 2.50) }));
        markSessionStart(io, a, tree.root, "s");
        try setTestMtime(io, try tree.path(dir_name ++ "/s.bin.start"), t + 400);
        for ([_]i64{ t + 500, t + 600 }) |now| {
            record(io, a, tree.root, "s", log, .{ .total = 2.50, .duration_ms = 1000 }, sessionFiles(io, a, log), &.{}, now);
            try std.testing.expectApproxEqAbs(0.50, withUnlogged(io, a, tree.root, .{}, now, t - 2000).today_cost, epsilon);
        }
    }
}

test "duration sampled ahead of the paid report still identifies the same period on resume" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const t = realNowMs();
    for ([_]bool{ false, true }) |early| {
        var tree = try TestTree.init(a);
        defer tree.deinit();
        const log = try tree.path("s.jsonl");
        try writeTestFile(tree, "s.jsonl", "");
        markSessionStart(io, a, tree.root, "s");
        const marker = try tree.path(dir_name ++ "/s.bin.start");
        try setTestMtime(io, marker, t);
        record(io, a, tree.root, "s", log, .{ .total = 0, .duration_ms = 50 }, sessionFiles(io, a, log), &.{}, t + 50);
        record(io, a, tree.root, "s", log, .{ .total = 0.25, .duration_ms = 98 }, sessionFiles(io, a, log), &.{}, t + 98);
        const checkpoint = try testCheckpoint(a, t, 0.25);
        if (early) try writeTestFile(tree, "s.jsonl", checkpoint);
        record(io, a, tree.root, "s", log, .{ .total = 0.25, .duration_ms = 99 }, sessionFiles(io, a, log), &.{}, t + 99);
        if (!early) try writeTestFile(tree, "s.jsonl", checkpoint);
        try setTestMtime(io, marker, t + 101);
        for ([_]i64{ 150, 151 }) |duration| {
            record(io, a, tree.root, "s", log, .{ .total = 0.50, .duration_ms = duration }, sessionFiles(io, a, log), &.{}, t + duration);
            try std.testing.expectApproxEqAbs(0.50, withUnlogged(io, a, tree.root, .{}, t + duration, t).today_cost, epsilon);
        }
    }
}

test "a witnessed reset bounds the checkpoint start even when delivery delays the estimate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const t = realNowMs();
    const last_paid = t + 100;
    const start = t + 130;
    const zero = t + 159;
    const Case = struct { early: bool, zero_duration: i64 };
    for ([_]Case{
        .{ .early = false, .zero_duration = 15 },
        .{ .early = true, .zero_duration = 15 },
        .{ .early = true, .zero_duration = 90 },
    }) |case| {
        var tree = try TestTree.init(a);
        defer tree.deinit();
        const log = try tree.path("s.jsonl");
        try writeTestFile(tree, "s.jsonl", "");
        record(io, a, tree.root, "s", log, .{ .total = 0, .duration_ms = 10 }, sessionFiles(io, a, log), &.{}, t);
        record(io, a, tree.root, "s", log, .{ .total = 0.10, .duration_ms = 110 }, sessionFiles(io, a, log), &.{}, last_paid);
        const path = statePath(a, tree.root, "s").?;
        // The next period starts while the paid observation is still scanning.
        try setTestMtime(io, path, start + 36);
        record(io, a, tree.root, "s", log, .{ .total = 0, .duration_ms = case.zero_duration }, sessionFiles(io, a, log), &.{}, zero);
        record(io, a, tree.root, "s", log, .{ .total = 0.25, .duration_ms = 98 }, sessionFiles(io, a, log), &.{}, start + 98);
        const report = Report{ .total = 0.25, .duration_ms = 99 };
        const prior = readLiveState(io, a, path, start + 99).?;
        for ([_]i64{ last_paid - 1, last_paid, zero, zero + 1 }, [_]bool{ false, true, true, false }) |at, valid| {
            const cp = scan.CostCheckpoint{ .startTime = at, .totalCostUSD = 0.25, .totalDuration = 100 };
            try std.testing.expectEqual(valid, assessCheckpoint(cp, report, prior, start + 99) == .period);
        }
        const ahead = scan.CostCheckpoint{ .startTime = start, .totalCostUSD = 0.26, .totalDuration = 100 };
        try std.testing.expect(assessCheckpoint(ahead, report, prior, start + 99) == .conflicting);
        const cp = try testCheckpoint(a, start, 0.25);
        if (case.early) try writeTestFile(tree, "s.jsonl", cp);
        record(io, a, tree.root, "s", log, report, sessionFiles(io, a, log), &.{}, start + 99);
        if (!case.early) try writeTestFile(tree, "s.jsonl", cp);
        markSessionStart(io, a, tree.root, "s");
        try setTestMtime(io, try tree.path(dir_name ++ "/s.bin.start"), start + 101);
        for ([_]i64{ 150, 151 }) |duration| {
            record(io, a, tree.root, "s", log, .{ .total = 0.50, .duration_ms = duration }, sessionFiles(io, a, log), &.{}, start + duration);
            try std.testing.expectApproxEqAbs(0.60, withUnlogged(io, a, tree.root, .{}, start + duration, t).today_cost, epsilon);
        }
    }
}

test "a zero checkpoint arriving on either side of a witnessed reset identifies the same period" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const t = realNowMs();
    const start = t + 70;
    for ([_]bool{ false, true }) |early| {
        var tree = try TestTree.init(a);
        defer tree.deinit();
        const log = try tree.path("s.jsonl");
        try writeTestFile(tree, "s.jsonl", "");
        record(io, a, tree.root, "s", log, .{ .total = 0, .duration_ms = 10 }, &.{}, &.{}, t);
        record(io, a, tree.root, "s", log, .{ .total = 0.10, .duration_ms = 60 }, &.{}, &.{}, t + 50);
        const cp = try testCheckpoint(a, start, 0);
        if (early) try writeTestFile(tree, "s.jsonl", cp);
        record(io, a, tree.root, "s", log, .{ .total = 0, .duration_ms = 99 }, &.{}, &.{}, start + 100);
        if (!early) try writeTestFile(tree, "s.jsonl", cp);
        markSessionStart(io, a, tree.root, "s");
        try setTestMtime(io, try tree.path(dir_name ++ "/s.bin.start"), start + 105);
        for ([_]i64{ 110, 120 }) |duration| {
            record(io, a, tree.root, "s", log, .{ .total = 0.25, .duration_ms = duration }, &.{}, &.{}, start + duration);
            try std.testing.expectApproxEqAbs(0.35, withUnlogged(io, a, tree.root, .{}, start + duration, t).today_cost, epsilon);
        }
    }
}

test "a zero checkpoint must start after the most recent paid receipt even when the total repeats" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const t = realNowMs();
    for ([_]i64{ -1, 0, 1 }) |offset| {
        for ([_]bool{ false, true }) |early| {
            var tree = try TestTree.init(a);
            defer tree.deinit();
            const log = try tree.path("s.jsonl");
            try writeTestFile(tree, "s.jsonl", "");
            record(io, a, tree.root, "s", log, .{ .total = 0, .duration_ms = 1 }, &.{}, &.{}, t);
            const paid = Report{ .total = 0.10, .duration_ms = 21 };
            for ([_]i64{ t + 20, t + 40 }) |at| record(io, a, tree.root, "s", log, paid, &.{}, &.{}, at);
            const cp = try testCheckpoint(a, t + 40 + offset, 0);
            if (early) try writeTestFile(tree, "s.jsonl", cp);
            record(io, a, tree.root, "s", log, .{ .total = 0, .duration_ms = 10 }, &.{}, &.{}, t + 60);
            if (!early) try writeTestFile(tree, "s.jsonl", cp);
            markSessionStart(io, a, tree.root, "s");
            try setTestMtime(io, try tree.path(dir_name ++ "/s.bin.start"), t + 100);
            for ([_]i64{ t + 160, t + 170 }) |at| {
                record(io, a, tree.root, "s", log, .{ .total = 0.25, .duration_ms = 120 }, &.{}, &.{}, at);
                const expected: f64 = if (offset > 0) 0.35 else 0.10;
                try std.testing.expectApproxEqAbs(expected, withUnlogged(io, a, tree.root, .{}, at, t).today_cost, epsilon);
            }
        }
    }
}

test "new requests in a restored unscoped file reconcile in either observation order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const day = fixture_midnight;
    const noon = day + 12 * 3600000;
    const before =
        \\{"timestamp":"2025-06-14T23:00:00Z","requestId":"old","message":{"id":"a","model":"claude-sonnet-4-6","usage":{"input_tokens":100000}}}
    ;
    const after =
        \\{"timestamp":"2025-06-15T12:01:00Z","requestId":"new","message":{"id":"b","model":"claude-sonnet-4-6","usage":{"input_tokens":100000}}}
    ;
    const Order = enum { together, report_first, log_first };
    for ([_]Order{ .together, .report_first, .log_first }) |order| {
        var tree = try TestTree.init(a);
        defer tree.deinit();
        const child = try writeUnscopedLogState(tree, day, noon, .{ .paid = 2.50, .saved = 0.30, .correction = 0.50 });
        try setTestMtime(io, statePath(a, tree.root, "s").?, noon);
        try std.testing.expectApproxEqAbs(0.50, try testReportedToday(tree, 2.50, noon, day), epsilon);
        if (order == .report_first)
            try std.testing.expectApproxEqAbs(0.80, try testReportedToday(tree, 2.80, noon + 600000, day), epsilon);
        try writeTestFile(tree, child, before ++ "\n" ++ after ++ "\n");
        if (order == .log_first)
            try std.testing.expectApproxEqAbs(0.50, try testReportedToday(tree, 2.50, noon + 600000, day), epsilon);
        for ([_]i64{ noon + 1200000, noon + 1800000 }) |at|
            try std.testing.expectApproxEqAbs(0.80, try testReportedToday(tree, 2.80, at, day), epsilon);
        try std.testing.expectApproxEqAbs(0.90, try testReportedToday(tree, 2.90, noon + 2400000, day), epsilon);
    }
}

test "restoring an unscoped subagent charges a newly appended request only once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const day = fixture_midnight;
    const now = day + 12 * 3600000;
    const before =
        \\{"timestamp":"2025-06-14T23:00:00Z","requestId":"old","message":{"id":"a","model":"claude-sonnet-4-6","usage":{"input_tokens":100000}}}
    ;
    const inside =
        \\{"timestamp":"2025-06-15T01:00:00Z","requestId":"in","message":{"id":"b","model":"claude-sonnet-4-6","usage":{"input_tokens":100000}}}
    ;
    const extra =
        \\{"timestamp":"2025-06-15T11:00:00Z","requestId":"new","message":{"id":"c","model":"claude-sonnet-4-6","usage":{"input_tokens":50000}}}
    ;
    const equal_price = try mem.replaceOwned(u8, a, extra, "50000", "100000");
    const Case = struct { original: []const u8, saved: f64, expected: f64, added: []const u8 = extra, paid: f64 = 2.65 };
    for ([_]Case{
        .{ .original = before ++ "\n", .saved = 0.30, .expected = 0.65 },
        .{ .original = inside ++ "\n", .saved = 0.30, .expected = 0.95 },
        .{ .original = before ++ "\n" ++ inside ++ "\n", .saved = 0.60, .expected = 0.95 },
        .{ .original = before ++ "\n" ++ inside ++ "\n", .saved = 0.30, .expected = 0.95 },
        .{ .original = inside ++ "\n" ++ before ++ "\n", .saved = 0.30, .expected = 0.95 },
        .{ .original = before ++ "\n", .saved = 0.30, .added = equal_price, .paid = 2.80, .expected = 0.80 },
        .{ .original = before ++ "\n" ++ inside ++ "\n", .saved = 0.30, .paid = 2.75, .expected = 1.05 },
    }) |case| {
        var tree = try TestTree.init(a);
        defer tree.deinit();
        const child = try writeUnscopedLogState(tree, day, now, .{ .paid = 2.50, .saved = case.saved, .correction = 0.50 });
        try std.testing.expectApproxEqAbs(0.50, try testReportedToday(tree, 2.50, now, day), epsilon);
        const late = try mem.replaceOwned(u8, a, before, "\"old\"", "\"late\"");
        try writeTestFile(tree, child, try mem.concat(a, u8, &.{ case.original, case.added, "\n", late, "\n" }));
        for ([_]i64{ now + 600000, now + 1200000 }) |at|
            try std.testing.expectApproxEqAbs(case.expected, try testReportedToday(tree, case.paid, at, day), epsilon);
        try std.testing.expectApproxEqAbs(case.expected + 0.10, try testReportedToday(tree, case.paid + 0.10, now + 1800000, day), epsilon);
    }
}

test "a rewritten unscoped price excludes later charges in either transcript" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const day = fixture_midnight;
    const noon = day + 12 * 3600000;
    const repriced =
        \\{"timestamp":"2025-06-14T23:00:00Z","requestId":"old","message":{"id":"a","model":"claude-sonnet-4-6","usage":{"input_tokens":200000}}}
    ;
    const earlier =
        \\{"timestamp":"2025-06-15T11:00:00Z","requestId":"inside","message":{"id":"b","model":"claude-sonnet-4-6","usage":{"input_tokens":50000}}}
    ;
    const fresh =
        \\{"timestamp":"2025-06-15T12:01:00Z","requestId":"fresh","message":{"id":"c","model":"claude-sonnet-4-6","usage":{"input_tokens":100000}}}
    ;
    for ([_]bool{ false, true }) |in_child| {
        for ([_]bool{ false, true }) |mixed| {
            var tree = try TestTree.init(a);
            defer tree.deinit();
            const old_inside: f64 = if (mixed) 0.15 else 0;
            const child = try writeUnscopedLogState(tree, day, noon, .{ .paid = 2.50, .saved = 0.30 + old_inside, .correction = 0.50 });
            try setTestMtime(io, statePath(a, tree.root, "s").?, noon);
            try std.testing.expectApproxEqAbs(0.50, try testReportedToday(tree, 2.50, noon, day), epsilon);
            try writeTestFile(tree, child, try mem.concat(a, u8, &.{
                repriced ++ "\n", if (in_child) fresh ++ "\n" else "", if (mixed) earlier ++ "\n" else "",
            }));
            if (!in_child) try writeTestFile(tree, "projects/p/s.jsonl", try mem.concat(a, u8, &.{ try testCheckpoint(a, day, 2.50), fresh ++ "\n" }));
            for ([_]i64{ noon + 600000, noon + 1200000 }) |at|
                try std.testing.expectApproxEqAbs(0.80 + old_inside, try testReportedToday(tree, 2.80, at, day), epsilon);
            try std.testing.expectApproxEqAbs(0.90 + old_inside, try testReportedToday(tree, 2.90, noon + 1800000, day), epsilon);
        }
    }
}

test "confirming a period after a mixed log rewrite gives the same today regardless of message length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const day = fixture_midnight;
    const early =
        \\{"timestamp":"2025-06-15T09:00:00Z","requestId":"before","message":{"id":"a","content":"","model":"claude-sonnet-4-6","usage":{"input_tokens":10000}}}
    ;
    const late =
        \\{"timestamp":"2025-06-15T11:00:00Z","requestId":"after","message":{"id":"b","model":"claude-sonnet-4-6","usage":{"input_tokens":10000}}}
    ;
    var padding: [500]u8 = undefined;
    @memset(&padding, 'x');
    const Case = struct { body: []const u8, replay: bool = false };
    for ([_]Case{ .{ .body = "" }, .{ .body = &padding }, .{ .body = &padding, .replay = true } }) |case| {
        var tree = try TestTree.init(a);
        defer tree.deinit();
        const rel = "projects/p/s.jsonl";
        try tree.tmp.dir.createDirPath(io, "projects/p");
        try writeTestFile(tree, rel, early ++ "\n" ++ late ++ "\n");
        for ([_]f64{ 2, 2.25, 2.49, 2.59, 2.59 }, [_]f64{ 0.06, 0.31, 0.55, 0.65, 0.65 }, 0..) |paid, expected, i| {
            if (i == 2) {
                const padded = try mem.replaceOwned(u8, a, early, "\"\"", try a.print("\"{s}\"", .{case.body}));
                const repriced = try mem.replaceOwned(u8, a, late, "10000", "90000");
                const replay = if (case.replay) try mem.concat(a, u8, &.{ late ++ "\n", try mem.replaceOwned(u8, a, early ++ "\n", "10000", "110000") }) else "";
                try writeTestFile(tree, rel, try mem.concat(a, u8, &.{ padded, "\n", replay, repriced, "\n", try testCheckpoint(a, day + 10 * 3600000, paid) }));
            }
            const now = day + 12 * 3600000 + @as(i64, @intCast(i)) * 600000;
            const history_growth: f64 = if (case.replay and i >= 2) 0.30 else 0;
            try std.testing.expectApproxEqAbs(expected + history_growth, try testReportedToday(tree, paid, now, day), 1e-12);
        }
    }
}

test "resume refines an estimated start without losing the outstanding charge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const t = @import("time.zig").parseIso8601ToMs("2025-06-15T10:01:00Z").?;
    for ([_][]const u8{ "", line_b ++ "\n" }, [_]f64{ 2.50, 2.25 }) |log, saved| {
        var tree = try TestTree.init(a);
        defer tree.deinit();
        const transcript = try tree.path("s.jsonl");
        const marker = try tree.path(dir_name ++ "/s.bin.start");
        try writeTestFile(tree, "s.jsonl", log);
        markSessionStart(io, a, tree.root, "s");
        try setTestMtime(io, marker, t + 50);
        record(io, a, tree.root, "s", transcript, .{ .total = 0, .duration_ms = 80 }, sessionFiles(io, a, transcript), &.{}, t + 100);
        const path = statePath(a, tree.root, "s").?;
        try std.testing.expectEqual(t + 20, readState(io, a, path).?.start_ms);
        record(io, a, tree.root, "s", transcript, .{ .total = 2.25 }, sessionFiles(io, a, transcript), &.{}, t + 200);
        try setTestMtime(io, path, t + 200);
        try writeTestFile(tree, "s.jsonl", try mem.concat(a, u8, &.{ log, try testCheckpoint(a, t - 1, saved) }));
        try setTestMtime(io, marker, t + 500);
        for ([_]i64{ t + 600, t + 700 }) |now| {
            record(io, a, tree.root, "s", transcript, .{ .total = 2.50, .duration_ms = 500 }, sessionFiles(io, a, transcript), &.{}, now);
            const state = readState(io, a, path).?;
            try std.testing.expectEqual(t - 1, state.start_ms);
            const logged: f64 = if (log.len == 0) 0 else 0.009;
            const sum = withUnlogged(io, a, tree.root, .{ .today_cost = logged }, now, t - 1000);
            try std.testing.expectApproxEqAbs(@as(f64, 2.50), sum.today_cost, 1e-12);
        }
    }
}

test "a new checkpoint below the first paid report protects the previous period without a hook" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tree = try TestTree.init(a);
    defer tree.deinit();
    const transcript = try tree.path("s.jsonl");
    const path = statePath(a, tree.root, "s").?;
    const t = realNowMs();
    try writeTestFile(tree, "s.jsonl", try testCheckpoint(a, t - 5000, 10));
    for ([_]f64{ 10, 11, 2.25, 2.50 }, [_]f64{ 0, 1, 1, 1.25 }, 0..) |total, expected, i| {
        if (i == 2) {
            try setTestMtime(io, path, t + 100);
            try writeTestFile(tree, "s.jsonl", try testCheckpoint(a, t + 150, 2));
        }
        const now = t + @as(i64, @intCast(i)) * 100;
        record(io, a, tree.root, "s", transcript, .{ .total = total, .duration_ms = 500 }, sessionFiles(io, a, transcript), &.{}, now);
        const today = withUnlogged(io, a, tree.root, .{}, now, t - 1000);
        try std.testing.expectEqual(expected, today.today_cost);
        try std.testing.expectEqual(@as(f64, 0), readState(io, a, path).?.pending_negative);
    }
}

test "an appended checkpoint starts a new paid period even when the counter grows without a hook" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tree = try TestTree.init(a);
    defer tree.deinit();
    try tree.tmp.dir.createDirPath(io, "projects/p");
    const rel = "projects/p/s.jsonl";
    const transcript = try tree.path(rel);
    var env: std.process.Environ.Map = .init(a);
    try env.put("CLAUDE_CONFIG_DIR", tree.root);
    const t = realNowMs();
    const old = try testCheckpoint(a, t - 5000, 1);
    try writeTestFile(tree, rel, old);
    for ([_]f64{ 1, 2, 5, 5.25 }, [_]f64{ 0, 1, 1, 1.25 }, 0..) |total, expected, i| {
        if (i == 2) {
            try setTestMtime(io, statePath(a, tree.root, "s").?, t + 100);
            const foreign = try mem.replaceOwned(u8, a, try testCheckpoint(a, t + 180, 5), "\"s\"", "\"foreign\"");
            const summary = try a.alloc(u8, 65536);
            @memset(summary, 'x');
            try writeTestFile(tree, rel, try mem.concat(a, u8, &.{ old, try testCheckpoint(a, t + 150, 5), foreign, "{\"summary\":\"", summary, "\"}\n" }));
        }
        const now = t + @as(i64, @intCast(i)) * 100;
        const files = sessionFiles(io, a, transcript);
        const output = scan.scanTranscripts(io, &env, a, now, t - 1000, null, files).?;
        record(io, a, tree.root, "s", transcript, .{ .total = total, .duration_ms = 500 }, files, output.files, now);
        try std.testing.expectEqual(expected, reconciledCost(io, a, tree.root, output, now, t - 1000).today_cost);
        try std.testing.expectEqual(if (i < 2) t - 5000 else t + 150, readState(io, a, statePath(a, tree.root, "s").?).?.start_ms);
    }
}

test "a checkpoint confirms the period of an already paid first observation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const start = @import("time.zig").parseIso8601ToMs("2025-06-15T10:00:30Z").?;
    const expensive_history = try mem.replaceOwned(u8, a, line_a ++ "\n", "\"input_tokens\":1000", "\"input_tokens\":1000000");
    const Case = struct { history: []const u8, saved: f64, interim: f64 = 0.25, late_log: bool = false };
    for ([_]Case{
        .{ .history = "", .saved = 2.5 },
        .{ .history = line_a ++ "\n", .saved = 2.25, .late_log = true },
        .{ .history = expensive_history, .saved = 2.5, .interim = 0, .late_log = true },
    }) |case| {
        var tree = try TestTree.init(a);
        defer tree.deinit();
        const transcript = try tree.path("s.jsonl");
        const marker = try tree.path(dir_name ++ "/s.bin.start");
        try writeTestFile(tree, "s.jsonl", case.history);
        markSessionStart(io, a, tree.root, "s");
        try setTestMtime(io, marker, start + 5);
        const resumed: f64 = if (case.late_log) 2.509 else 2.50;
        for ([_]f64{ 2, 2.25, resumed, resumed }, [_]f64{ 0, case.interim, 0.50, 0.50 }, 0..) |total, expected, i| {
            if (i == 2) {
                try writeTestFile(tree, "s.jsonl", try mem.concat(a, u8, &.{ case.history, try testCheckpoint(a, start, case.saved), if (case.late_log) line_b ++ "\n" else "" }));
                try setTestMtime(io, marker, start + 30000);
            }
            const now = start + 100 + 20000 * @as(i64, @intCast(i));
            record(io, a, tree.root, "s", transcript, .{ .total = total, .duration_ms = 500 }, sessionFiles(io, a, transcript), &.{}, now);
            try std.testing.expectApproxEqAbs(expected, withUnlogged(io, a, tree.root, .{}, now, start).today_cost, 1e-12);
        }
    }
}

test "equal logged growth followed by a zero reset keeps the next hook charge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = try TestTree.init(a);
    defer tree.deinit();
    const io = std.testing.io;
    const when = @import("time.zig").parseIso8601ToMs("2025-06-15T10:01:00Z").?;
    try tree.tmp.dir.createDirPath(io, "s/subagents");
    const transcript = try tree.path("s.jsonl");
    const path = statePath(a, tree.root, "s").?;
    try writeTestFile(tree, "s.jsonl", "");
    record(io, a, tree.root, "s", transcript, .{ .total = 0 }, sessionFiles(io, a, transcript), &.{}, when);
    try writeTestFile(tree, "s/subagents/old.jsonl", line_b ++ "\n");
    record(io, a, tree.root, "s", transcript, .{ .total = 0.009 }, sessionFiles(io, a, transcript), &.{}, when + 1);
    try std.testing.expectApproxEqAbs(@as(f64, 0.009), readState(io, a, path).?.last_total, 1e-12);
    try setTestMtime(io, path, when + 1);
    try tree.tmp.dir.deleteFile(io, "s/subagents/old.jsonl");
    record(io, a, tree.root, "s", transcript, .{ .total = 0, .duration_ms = 10 }, sessionFiles(io, a, transcript), &.{}, when + 1000);
    try std.testing.expectEqual(@as(f64, 0), readState(io, a, path).?.pending_negative);
    record(io, a, tree.root, "s", transcript, .{ .total = 0.2 }, sessionFiles(io, a, transcript), &.{}, when + 2000);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), incrementSum(readState(io, a, path).?), 1e-12);
}

test "paid resume consumes the same-period delta and a later paid reset protects it without a hook" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = try TestTree.init(a);
    defer tree.deinit();
    const io = std.testing.io;
    const t = realNowMs();
    const transcript = try tree.path("s.jsonl");
    const path = statePath(a, tree.root, "s").?;
    const start = t - 10000;
    for ([_]f64{ 2.25, 2.50, 2.0, 2.2 }, 0..) |total, i| {
        const this_start = if (i < 2) start else t + 1500;
        const saved_total = if (i == 1) 2.25 else total;
        const row = try a.print("{{\"type\":\"cost-state\",\"sessionId\":\"s\",\"startTime\":{d},\"totalCostUSD\":{d},\"totalDuration\":100}}\n", .{ this_start, saved_total });
        try writeTestFile(tree, "s.jsonl", row);
        if (i == 1) {
            markSessionStart(io, a, tree.root, "s");
            try setTestMtime(io, try tree.path(dir_name ++ "/s.bin.start"), t + 500);
        }
        record(io, a, tree.root, "s", transcript, .{ .total = total, .duration_ms = 200 }, sessionFiles(io, a, transcript), &.{}, t + @as(i64, @intCast(i)) * 1000);
        const s = readState(io, a, path).?;
        try std.testing.expectEqual(this_start, s.start_ms);
        try std.testing.expectApproxEqAbs(([_]f64{ 0, 0.25, 0.25, 0.45 })[i], incrementSum(s), 1e-12);
        try std.testing.expectEqual(@as(f64, 0), s.pending_negative);
    }
}

test "hook-only traffic expires abandoned startup markers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = try TestTree.init(a);
    defer tree.deinit();
    const io = std.testing.io;
    markSessionStart(io, a, tree.root, "old");
    const old = try tree.path(dir_name ++ "/old.bin.start");
    try setTestMtime(io, old, realNowMs() - retention_ms - 1000);
    markSessionStart(io, a, tree.root, "new");
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, old, .{}));
    _ = try Io.Dir.cwd().statFile(io, try tree.path(dir_name ++ "/new.bin.start"), .{});
}

test "a fresh full scan of a same-size rewrite does not also charge the increase as unlogged" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = try TestTree.init(a);
    defer tree.deinit();
    const io = std.testing.io;
    try tree.tmp.dir.createDirPath(io, "projects/p");
    const transcript = try tree.path("projects/p/s.jsonl");
    const rel = "projects/p/s.jsonl";
    const old =
        \\{"timestamp":"2025-06-15T10:01:00Z","requestId":"r","message":{"id":"m","model":"claude-sonnet-4-6","usage":{"input_tokens":10000}}}
    ;
    const day = fixture_midnight;
    const now = day + 12 * 3600000;
    const checkpoint = try a.print("{{\"type\":\"cost-state\",\"sessionId\":\"s\",\"startTime\":{d},\"totalCostUSD\":0.03,\"totalDuration\":100}}\n", .{day});
    const first = try mem.concat(a, u8, &.{ old ++ "\n", checkpoint });
    const second = try mem.replaceOwned(u8, a, first, "10000}}}", "90000}}}");
    try std.testing.expect(!mem.eql(u8, first, second) and first.len == second.len);
    var env: std.process.Environ.Map = .init(a);
    try env.put("CLAUDE_CONFIG_DIR", tree.root);
    for ([_][]const u8{ first, second }, [_]f64{ 0.03, 0.27 }, 0..) |contents, total, i| {
        try writeTestFile(tree, rel, contents);
        const files = sessionFiles(io, a, transcript);
        const at = now + @as(i64, @intCast(i)) * 600000;
        const output = scan.scanTranscripts(io, &env, a, at, day, null, files).?;
        record(io, a, tree.root, "s", transcript, .{ .total = total, .duration_ms = 1000 }, files, output.files, at);
        const result = reconciledCost(io, a, tree.root, output, at, day);
        try std.testing.expectApproxEqAbs(total, result.today_cost, 1e-12);
    }
}

test "a session cache hit after a standalone full scan uses its rewritten scoped cost" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tree = try TestTree.init(a);
    defer tree.deinit();
    try tree.tmp.dir.createDirPath(io, "projects/p");
    const rel = "projects/p/s.jsonl";
    const transcript = try tree.path(rel);
    const day = fixture_midnight;
    const start = day + 10 * 3600000 + 30000;
    const now = start + 60000;
    const rows = try mem.concat(a, u8, &.{ line_a ++ "\n" ++ line_b ++ "\n", try testCheckpoint(a, start, 2) });
    const rewrite = try mem.replaceOwned(u8, a, rows, "\"input_tokens\":2000", "\"input_tokens\":9000");
    try std.testing.expectEqual(rows.len, rewrite.len);
    var env: std.process.Environ.Map = .init(a);
    try env.put("CLAUDE_CONFIG_DIR", tree.root);
    try writeTestFile(tree, rel, rows);
    const files = sessionFiles(io, a, transcript);
    const first = scan.scanTranscripts(io, &env, a, now, day, null, files).?;
    record(io, a, tree.root, "s", transcript, .{ .total = 2, .duration_ms = 500 }, files, first.files, now);
    try writeTestFile(tree, rel, rewrite);
    const standalone = scan.scanTranscripts(io, &env, a, now + 600000, day, null, &.{}).?;
    try std.testing.expectApproxEqAbs(0.021, standalone.scan.today_cost - first.scan.today_cost, 1e-12);
    var cached = standalone.files[0];
    cached.snapshots = null;
    for (0..2) |i| {
        const at = now + 600100 + @as(i64, @intCast(i));
        record(io, a, tree.root, "s", transcript, .{ .total = 2.021, .duration_ms = 600 }, files, &.{cached}, at);
        try std.testing.expectApproxEqAbs(standalone.scan.today_cost, reconciledCost(io, a, tree.root, standalone, at, day).today_cost, 1e-12);
    }
}

fn testRequest(a: mem.Allocator, id: []const u8, clock: []const u8, tokens: u32) ![]const u8 {
    return a.print("{{\"timestamp\":\"2025-06-15T{s}Z\",\"requestId\":\"{s}\",\"message\":{{\"id\":\"{s}\",\"model\":\"claude-sonnet-4-6\",\"usage\":{{\"input_tokens\":{d}}}}}}}\n", .{ clock, id, id, tokens });
}

test "a new period's report arriving before its checkpoint leaves the old period's corrections intact in every order" {
    const io = std.testing.io;
    const noon = fixture_midnight + 12 * 3600000;
    const s = std.time.ms_per_s;
    const day = fixture_midnight;
    const end = noon + 3600000;
    const main = "projects/p/s.jsonl";
    const copy = "projects/p/s/subagents/copy.jsonl";
    const successor = "projects/p/s/subagents/successor.jsonl";
    const orders = [_]*const [4]u8{
        "CLNR", "CLRN", "CNLR", "CNRL", "CRLN", "CRNL", "LCNR", "LCRN", "LNCR", "LNRC", "LRCN", "LRNC",
        "NCLR", "NCRL", "NLCR", "NLRC", "NRCL", "NRLC", "RCLN", "RCNL", "RLCN", "RLNC", "RNCL", "RNLC",
    };
    for ([_]bool{ false, true }) |hook| {
        for ([_]f64{ 0.30, 0.60, 0.90 }) |paid| {
            for (orders) |order| {
                var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer arena.deinit();
                const a = arena.allocator();
                var tree = try TestTree.init(a);
                defer tree.deinit();
                try tree.tmp.dir.createDirPath(io, "projects/p/s/subagents");
                for ([_][]const u8{ main, copy, successor, "projects/p/b.jsonl" }) |f| try writeTestFile(tree, f, "");
                _ = try testDisplay(tree, "s", 0, noon - 120 * s, day, end);
                const old_cp = try testCheckpoint(a, noon - 130 * s, 0.60);
                const old = try testRequest(a, "old", "11:58:30", 100000);
                try writeTestFile(tree, main, old_cp);
                try writeTestFile(tree, copy, old);
                try expectWindows(try testDisplay(tree, "s", 0.60, noon - 80 * s, day, end), 0.60, 0.60);
                if (hook) {
                    markSessionStart(io, a, tree.root, "s");
                    try setTestMtime(io, try tree.path(dir_name ++ "/s.bin.start"), noon - 45 * s);
                }
                var main_log = old_cp;
                var copy_log = old;
                var others: []const u8 = "";
                for (order, 0..) |op, step| {
                    const now = noon - 30 * s + @as(i64, @intCast(step)) * s;
                    switch (op) {
                        'C' => {
                            main_log = try mem.concat(a, u8, &.{ main_log, try testCheckpoint(a, noon - 50 * s, paid) });
                            try writeTestFile(tree, main, main_log);
                        },
                        'L' => {
                            copy_log = try mem.concat(a, u8, &.{ copy_log, try testRequest(a, "old-late", "11:58:35", 50000) });
                            try writeTestFile(tree, copy, copy_log);
                        },
                        'N' => try writeTestFile(tree, successor, try testRequest(a, "new", "11:59:20", @intFromFloat(@round(paid / 0.000003)))),
                        'R' => _ = try testDisplay(tree, "s", paid, now, day, end),
                        else => unreachable,
                    }
                    others = try mem.concat(a, u8, &.{ others, "{}\n" });
                    try writeTestFile(tree, "projects/p/b.jsonl", others);
                    _ = try testDisplay(tree, "b", 0, now + 500, day, end);
                }
                const expected = 0.60 + paid;
                for ([_]?[]const u8{ "s", "b", null }) |id|
                    try expectWindows(try testDisplay(tree, id, if (id != null and id.?[0] == 's') paid else 0, noon, day, end), expected, expected);
            }
        }
    }
}

test "a replayed request that moves between receipts keeps the closed period's total in either direction and order" {
    const io = std.testing.io;
    const noon = fixture_midnight + 12 * 3600000;
    const s = std.time.ms_per_s;
    const day = fixture_midnight;
    const end = noon + 3600000;
    const main = "projects/p/s.jsonl";
    const copy = "projects/p/s/subagents/copy.jsonl";
    const Replay = enum { before_close, after_close, removed_before_close, removed_after_close };
    for ([_]Replay{ .before_close, .after_close, .removed_before_close, .removed_after_close }) |replay| {
        const early = replay != .after_close;
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tree = try TestTree.init(a);
        defer tree.deinit();
        try tree.tmp.dir.createDirPath(io, "projects/p/s/subagents");
        for ([_][]const u8{ main, copy, "projects/p/b.jsonl" }) |f| try writeTestFile(tree, f, "");
        _ = try testDisplay(tree, "s", 0, noon - 120 * s, day, end);
        const old_cp = try testCheckpoint(a, noon - 130 * s, 0.40);
        const original = try testRequest(a, "one", "11:58:30", 100000);
        const replayed = try mem.concat(a, u8, &.{ original, try testRequest(a, "one", "11:58:45", 100000) });
        try writeTestFile(tree, main, old_cp);
        try writeTestFile(tree, copy, original);
        try expectWindows(try testDisplay(tree, "s", 0.40, noon - 80 * s, day, end), 0.40, 0.40);
        if (early) try writeTestFile(tree, copy, replayed);
        try expectWindows(try testDisplay(tree, "s", 0.60, noon - 70 * s, day, end), 0.60, 0.60);
        // A rewrite that drops the newer copy moves the request back to the earlier receipt.
        if (replay == .removed_before_close) try writeTestFile(tree, copy, original);
        try writeTestFile(tree, main, try mem.concat(a, u8, &.{ old_cp, try testCheckpoint(a, noon - 50 * s, 0.30), try testRequest(a, "new", "11:59:20", 100000) }));
        try expectWindows(try testDisplay(tree, "s", 0.30, noon - 30 * s, day, end), 0.90, 0.90);
        if (replay == .after_close) try writeTestFile(tree, copy, replayed);
        if (replay == .removed_after_close) try writeTestFile(tree, copy, original);
        try writeTestFile(tree, "projects/p/b.jsonl", "{}\n");
        for ([_]?[]const u8{ "b", "s", null }) |id|
            try expectWindows(try testDisplay(tree, id, if (id != null and id.?[0] == 's') 0.30 else 0, noon, day, end), 0.90, 0.90);
    }
}

test "an older report admitted after a newer one corrects only temporarily" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tree = try TestTree.init(a);
    defer tree.deinit();
    const t = realNowMs();
    const path = try tree.path("s.jsonl");
    try writeTestFile(tree, "s.jsonl", "");
    const files = [_]scan.FileInfo{.{ .path = path, .size = 0 }};
    for ([_]f64{ 0, 0.30, 0.10, 0.30 }, 0..) |paid, i|
        record(io, a, tree.root, "s", path, .{ .total = paid, .duration_ms = 200 }, &files, &.{}, t + @as(i64, @intCast(i)) * 100);
    try std.testing.expectApproxEqAbs(@as(f64, 0.30), withUnlogged(io, a, tree.root, .{}, t + 400, t - 1000).today_cost, epsilon);
    // The fall can only hide what was charged before it, not a later day's spend.
    record(io, a, tree.root, "s", path, .{ .total = 0.80, .duration_ms = 200 }, &files, &.{}, t + 600);
    try std.testing.expectApproxEqAbs(@as(f64, 0.80), withUnlogged(io, a, tree.root, .{}, t + 600, t - 1000).today_cost, epsilon);
    try std.testing.expectApproxEqAbs(@as(f64, 0.50), withUnlogged(io, a, tree.root, .{}, t + 600, t + 500).today_cost, epsilon);
}

test "reports after the successor's first one stay charged when its checkpoint arrives late" {
    const io = std.testing.io;
    const noon = fixture_midnight + 12 * 3600000;
    const s = std.time.ms_per_s;
    const day = fixture_midnight;
    const end = noon + 3600000;
    const main = "projects/p/s.jsonl";
    const copy = "projects/p/s/subagents/copy.jsonl";
    for ([_]f64{ 0.60, 0.30 }) |opening| {
        for ([_]bool{ true, false }) |checkpoint_first| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var tree = try TestTree.init(a);
            defer tree.deinit();
            try tree.tmp.dir.createDirPath(io, "projects/p/s/subagents");
            for ([_][]const u8{ main, copy, "projects/p/b.jsonl" }) |f| try writeTestFile(tree, f, "");
            _ = try testDisplay(tree, "s", 0, noon - 120 * s, day, end);
            const old_cp = try testCheckpoint(a, noon - 130 * s, 0.60);
            try writeTestFile(tree, main, old_cp);
            try writeTestFile(tree, copy, try testRequest(a, "old", "11:58:30", 100000));
            try expectWindows(try testDisplay(tree, "s", 0.60, noon - 80 * s, day, end), 0.60, 0.60);
            const opened = try mem.concat(a, u8, &.{ old_cp, try testCheckpoint(a, noon - 50 * s, opening) });
            if (checkpoint_first) try writeTestFile(tree, main, opened);
            _ = try testDisplay(tree, "s", opening, noon - 40 * s, day, end);
            _ = try testDisplay(tree, "s", opening + 0.10, noon - 30 * s, day, end);
            if (!checkpoint_first) try writeTestFile(tree, main, opened);
            try writeTestFile(tree, "projects/p/b.jsonl", "{}\n");
            _ = try testDisplay(tree, "b", 0, noon - 20 * s, day, end);
            try writeTestFile(tree, main, try mem.concat(a, u8, &.{ opened, try testCheckpoint(a, noon - 50 * s, opening + 0.10) }));
            for ([_]?[]const u8{ "s", null }) |id|
                try expectWindows(try testDisplay(tree, id, if (id != null) opening + 0.10 else 0, noon, day, end), 0.70, 0.70);
        }
    }
}

test "a confirmed boundary drops only what spans it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const saved: State = .{
        .transcript_path = "/p/s.jsonl",
        .start_ms = 50,
        .baseline_ms = 100,
        .last_total = 1,
        .last_transcript_cost = 0,
        .pending_negative = 0,
        .files = &.{},
        .increments = &.{
            .{ .timestamp_ms = 120, .amount = 0.30 },
            .{ .timestamp_ms = 200, .amount = 0.20, .since_ms = 140 },
            .{ .timestamp_ms = 250, .amount = 0.10, .since_ms = 210 },
        },
        .drops = &.{
            .{ .timestamp_ms = 220, .since_ms = 120, .amount = 0.25 },
            .{ .timestamp_ms = 260, .since_ms = 250, .amount = 0.04 },
        },
    };
    var state = saved;
    try state.closePeriod(a, 150, 300, true);
    try std.testing.expectEqual(@as(i64, 250), state.baseline_ms);
    try std.testing.expectEqual(@as(usize, 0), state.drops.len);
    try std.testing.expectEqual(@as(usize, 2), state.increments.len);
    try std.testing.expectEqual(@as(?Period, .{ .start_ms = 50, .end_ms = 150 }), state.increments[0].period);
    try std.testing.expectApproxEqAbs(@as(f64, 0.06), state.increments[1].amount, epsilon);
    try std.testing.expectEqual(@as(?Period, null), state.increments[1].period);
}

/// Format version 2.
const V2TestState = struct {
    total: f64,
    transcript_cost: f64 = 0,
    pending: f64 = 0,
    files: []const FileRecord = &.{},
    increments: []const Increment = &.{},
};

fn writeV2TestState(tree: TestTree, transcript: []const u8, v2_state: V2TestState) !void {
    var v2: Io.Writer.Allocating = .init(tree.allocator);
    try v2.writer.writeAll(&magic);
    try writeVal(&v2.writer, @as(u32, 2));
    try writeBytes(&v2.writer, transcript);
    for ([_]f64{ v2_state.total, v2_state.transcript_cost, v2_state.pending }) |v| try writeVal(&v2.writer, v);
    try writeVal(&v2.writer, @as(u32, @intCast(v2_state.files.len)));
    for (v2_state.files) |f| {
        try writeBytes(&v2.writer, f.path);
        try writeVal(&v2.writer, f.size);
        try writeVal(&v2.writer, f.cost);
    }
    try writeVal(&v2.writer, @as(u32, @intCast(v2_state.increments.len)));
    for (v2_state.increments) |inc| {
        try writeVal(&v2.writer, inc.timestamp_ms);
        try writeVal(&v2.writer, inc.amount);
    }
    try tree.tmp.dir.createDirPath(std.testing.io, dir_name);
    try writeTestFile(tree, dir_name ++ "/s.bin", v2.written());
}

test "a v2 ledger closes its period on the first switch, even if it is the first run or an old log arrives with it" {
    const io = std.testing.io;
    const noon = fixture_midnight + 12 * 3600000;
    const s = std.time.ms_per_s;
    const day = fixture_midnight;
    const end = noon + 3600000;
    const main = "projects/p/s.jsonl";
    const copy = "projects/p/s/subagents/copy.jsonl";
    for ([_][2]bool{ .{ true, true }, .{ true, false }, .{ false, true }, .{ false, false } }) |variant| {
        const upgraded_before, const with_switch = variant;
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tree = try TestTree.init(a);
        defer tree.deinit();
        try tree.tmp.dir.createDirPath(io, "projects/p/s/subagents");
        for ([_][]const u8{ main, copy, "projects/p/b.jsonl" }) |f| try writeTestFile(tree, f, "");
        try writeV2TestState(tree, try tree.path(main), .{ .total = 0.60, .increments = &.{.{ .timestamp_ms = noon - 80 * s, .amount = 0.60 }} });
        try setTestMtime(io, try tree.path(dir_name ++ "/s.bin"), noon - 80 * s);
        const old_cp = try testCheckpoint(a, noon - 130 * s, 0.60);
        try writeTestFile(tree, main, old_cp);
        if (upgraded_before) try std.testing.expectApproxEqAbs(@as(f64, 0.60), (try testDisplay(tree, "s", 0.60, noon - 70 * s, day, end)).today_cost, epsilon);
        const old = try testRequest(a, "old", "11:58:35", 100000);
        const new = try testRequest(a, "new", "11:59:20", 100000);
        try writeTestFile(tree, main, try mem.concat(a, u8, &.{ old_cp, try testCheckpoint(a, noon - 50 * s, 0.30) }));
        try writeTestFile(tree, copy, try mem.concat(a, u8, &.{ new, if (with_switch) old else "" }));
        try expectWindows(try testDisplay(tree, "s", 0.30, noon - 30 * s, day, end), 0.90, 0.90);
        try expectWindows(try testDisplay(tree, null, 0, noon - 25 * s, day, end), 0.90, 0.90);
        if (!with_switch) try writeTestFile(tree, copy, try mem.concat(a, u8, &.{ new, old }));
        try writeTestFile(tree, "projects/p/b.jsonl", "{}\n");
        for ([_]?[]const u8{ "s", null }) |id|
            try expectWindows(try testDisplay(tree, id, if (id != null) 0.30 else 0, noon, day, end), 0.90, 0.90);
    }
}

test "a v2 receipt from an earlier period matches a log that arrives after the upgrade, even if the checkpoints were away at first" {
    const io = std.testing.io;
    const noon = fixture_midnight + 12 * 3600000;
    const s = std.time.ms_per_s;
    const day = fixture_midnight;
    const end = noon + 3600000;
    const main = "projects/p/s.jsonl";
    const copy = "projects/p/s/subagents/copy.jsonl";
    for ([_][3]bool{ .{ true, false, false }, .{ true, false, true }, .{ false, false, false }, .{ false, true, false } }) |variant| {
        const early_log, const checkpoints_away, const log_away = variant;
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tree = try TestTree.init(a);
        defer tree.deinit();
        try tree.tmp.dir.createDirPath(io, "projects/p/s/subagents");
        for ([_][]const u8{ main, copy, "projects/p/b.jsonl" }) |f| try writeTestFile(tree, f, "");
        const oldest = try testRequest(a, "oldest", "11:58:10", 50000);
        if (early_log) try writeTestFile(tree, copy, oldest);
        const first: f64 = if (early_log) 0.05 else 0.20;
        const listed = [_]FileRecord{.{ .path = try tree.path(copy), .size = @intCast(oldest.len), .cost = 0.15 }};
        try writeV2TestState(tree, try tree.path(main), .{
            .total = 0.60,
            .transcript_cost = if (early_log) 0.15 else 0,
            .files = if (early_log) &listed else &.{},
            .increments = &.{
                .{ .timestamp_ms = noon - 100 * s, .amount = first },
                .{ .timestamp_ms = noon - 70 * s, .amount = 0.40 },
            },
        });
        try setTestMtime(io, try tree.path(dir_name ++ "/s.bin"), noon - 70 * s);
        const checkpoints = try mem.concat(a, u8, &.{ try testCheckpoint(a, noon - 130 * s, 0.20), try testCheckpoint(a, noon - 90 * s, 0.60) });
        if (!checkpoints_away) try writeTestFile(tree, main, checkpoints);
        // A period placed at the upgrade can still learn of a v2 log that was away then.
        if (log_away) try tree.tmp.dir.deleteFile(io, copy);
        _ = try testDisplay(tree, "s", 0.60, noon - 60 * s, day, end);
        if (log_away) try writeTestFile(tree, copy, oldest);
        if (checkpoints_away) {
            try writeTestFile(tree, main, checkpoints);
            _ = try testDisplay(tree, "s", 0.60, noon - 55 * s, day, end);
        }
        const new = try testRequest(a, "new", "11:59:20", 100000);
        try writeTestFile(tree, main, try mem.concat(a, u8, &.{ checkpoints, try testCheckpoint(a, noon - 50 * s, 0.30) }));
        try writeTestFile(tree, copy, try mem.concat(a, u8, &.{ if (early_log) oldest else "", new }));
        _ = try testDisplay(tree, "s", 0.30, noon - 30 * s, day, end);
        if (!early_log) try writeTestFile(tree, copy, try mem.concat(a, u8, &.{ new, oldest }));
        try writeTestFile(tree, "projects/p/b.jsonl", "{}\n");
        for ([_]?[]const u8{ "b", "s", null }) |id|
            try expectWindows(try testDisplay(tree, id, if (id != null and id.?[0] == 's') 0.30 else 0, noon, day, end), 0.90, 0.90);
    }
}

test "a request in two logs before the upgrade is not charged again by the upgraded deduplication" {
    const io = std.testing.io;
    const noon = fixture_midnight + 12 * 3600000;
    const s = std.time.ms_per_s;
    const day = fixture_midnight;
    const end = noon + 3600000;
    const main = "projects/p/s.jsonl";
    const copy = "projects/p/s/subagents/copy.jsonl";
    const When = enum { before_upgrade, away_at_upgrade, appended_while_away, restored_in_steps, at_upgrade, later };
    for ([_]bool{ false, true }) |with_checkpoint| for ([_]When{ .before_upgrade, .away_at_upgrade, .appended_while_away, .restored_in_steps, .at_upgrade, .later }) |when| {
        const away = when == .away_at_upgrade or when == .appended_while_away or when == .restored_in_steps;
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tree = try TestTree.init(a);
        defer tree.deinit();
        try tree.tmp.dir.createDirPath(io, "projects/p/s/subagents");
        const request = try testRequest(a, "one", "11:58:30", 100000);
        try writeTestFile(tree, main, try mem.concat(a, u8, &.{ request, if (with_checkpoint) try testCheckpoint(a, noon - 130 * s, 2.25) else "" }));
        const summary = "{\"type\":\"summary\",\"summary\":\"s\"}\n";
        const copied = try mem.concat(a, u8, &.{ summary, request });
        try writeTestFile(tree, copy, if (when == .before_upgrade or away) copied else "");
        try writeTestFile(tree, "projects/p/b.jsonl", "");
        var saved: [2]FileRecord = undefined;
        for ([_][]const u8{ main, copy }, &saved) |rel, *f| {
            const parsed = scan.parseFileCostSince(io, a, try tree.path(rel), 0).?;
            f.* = .{ .path = try tree.path(rel), .size = parsed.size, .cost = parsed.cost };
        }
        try writeV2TestState(tree, try tree.path(main), .{ .total = 2.25, .transcript_cost = saved[0].cost + saved[1].cost, .files = &saved, .increments = &.{.{ .timestamp_ms = noon - 80 * s, .amount = 0.25 }} });
        try setTestMtime(io, try tree.path(dir_name ++ "/s.bin"), noon - 80 * s);
        if (when == .at_upgrade) try writeTestFile(tree, copy, request);
        if (away) try tree.tmp.dir.rename(copy, tree.tmp.dir, "away", io);
        try expectWindows(try testDisplay(tree, "s", 2.25, noon - 60 * s, day, end), 0.55, 0.55);
        if (when == .later) try writeTestFile(tree, copy, request);
        // Only the bytes v2 had read can hold its duplicate. A request appended while away is new.
        if (when == .appended_while_away) try writeTestFile(tree, "away", try mem.concat(a, u8, &.{ copied, try testRequest(a, "new", "11:59:10", 50000) }));
        // Until the file again holds what v2 had read, its saved record still stands for it.
        if (when == .restored_in_steps) {
            try tree.tmp.dir.deleteFile(io, "away");
            try writeTestFile(tree, copy, summary);
            try expectWindows(try testDisplay(tree, "s", 2.25, noon - 45 * s, day, end), 0.55, 0.55);
            try writeTestFile(tree, copy, copied);
        } else if (away) try tree.tmp.dir.rename("away", tree.tmp.dir, copy, io);
        try writeTestFile(tree, "projects/p/b.jsonl", "{}\n");
        const paid: f64 = if (when == .appended_while_away) 2.40 else 2.25;
        const expected: f64 = if (when == .appended_while_away) 0.70 else 0.55;
        for ([_]?[]const u8{ "s", null }) |id|
            try expectWindows(try testDisplay(tree, id, if (id != null) paid else 0, noon - 30 * s, day, end), expected, expected);
    };
}

test "states from other formats are ignored rather than misread" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes: Io.Writer.Allocating = .init(a);
    try serializeState(&bytes, .{ .transcript_path = "/p/s.jsonl", .last_total = 1, .last_transcript_cost = 0, .pending_negative = 0, .files = &.{}, .increments = &.{} });
    const content = bytes.written();
    try std.testing.expect(parseState(a, content, content.len) != null);
    for ([_]u32{ 1, version + 1, 21 }) |v| {
        mem.writeInt(u32, content[4..8], v, .little);
        try std.testing.expect(parseState(a, content, content.len) == null);
    }
}

test "a v2 ledger's pending credit from a duplicated request shrinks with the deduplicated total" {
    const io = std.testing.io;
    const noon = fixture_midnight + 12 * 3600000;
    const s = std.time.ms_per_s;
    const day = fixture_midnight;
    const end = noon + 3600000;
    const main = "projects/p/s.jsonl";
    const copy = "projects/p/s/subagents/copy.jsonl";
    for ([_]bool{ true, false }) |duplicate| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tree = try TestTree.init(a);
        defer tree.deinit();
        try tree.tmp.dir.createDirPath(io, "projects/p/s/subagents");
        try writeTestFile(tree, main, try testRequest(a, "one", "11:58:30", 100000));
        try writeTestFile(tree, copy, try testRequest(a, if (duplicate) "one" else "two", "11:58:30", 100000));
        try writeTestFile(tree, "projects/p/b.jsonl", "");
        var saved: [2]FileRecord = undefined;
        for ([_][]const u8{ main, copy }, &saved) |rel, *f| {
            const parsed = scan.parseFileCostSince(io, a, try tree.path(rel), 0).?;
            f.* = .{ .path = try tree.path(rel), .size = parsed.size, .cost = parsed.cost };
        }
        try writeV2TestState(tree, try tree.path(main), .{ .total = 0.30, .transcript_cost = 0.60, .pending = 0.30, .files = &saved });
        try setTestMtime(io, try tree.path(dir_name ++ "/s.bin"), noon - 80 * s);
        const logged: f64 = if (duplicate) 0.30 else 0.60;
        try std.testing.expectApproxEqAbs(logged, (try testDisplay(tree, "s", 0.30, noon - 60 * s, day, end)).today_cost, epsilon);
        for ([_]?[]const u8{ "s", null }) |id|
            try std.testing.expectApproxEqAbs(@max(logged, 0.50), (try testDisplay(tree, id, if (id != null) 0.50 else 0, noon - 30 * s, day, end)).today_cost, epsilon);
    }
}

test "a v2 file away when its period closes still counts as logged in that period once restored" {
    const io = std.testing.io;
    const noon = fixture_midnight + 12 * 3600000;
    const s = std.time.ms_per_s;
    const day = fixture_midnight;
    const end = noon + 3600000;
    const main = "projects/p/s.jsonl";
    const copy = "projects/p/s/subagents/copy.jsonl";
    const peer = "projects/p/s/subagents/peer.jsonl";
    const Copy = enum {
        duplicate,
        distinct,
        replayed_before_restore,
        replayed_after_restore,
        replayed_in_new_file,
        replayed_between_closes,
        replayed_in_restored_peer,
        replayed_in_empty_file,
        replay_target_away,
        comparison_rewritten,
        cheaper_replay,
        moved_into_period,
    };
    for (std.enums.values(Copy)) |kind| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tree = try TestTree.init(a);
        defer tree.deinit();
        try tree.tmp.dir.createDirPath(io, "projects/p/s/subagents");
        // The main log's copy may predate the period that the away copy places it in.
        const request = try testRequest(a, "one", if (kind == .moved_into_period) "11:57:40" else "11:58:30", 100000);
        const old_cp = try testCheckpoint(a, noon - 130 * s, 2.25);
        try writeTestFile(tree, main, try mem.concat(a, u8, &.{ request, old_cp }));
        // A newer copy of the same request sets its price, even when it is cheaper.
        const copy_log = switch (kind) {
            .duplicate => request,
            .cheaper_replay => try testRequest(a, "one", "11:58:31", 50000),
            .moved_into_period => try testRequest(a, "one", "11:58:31", 100000),
            else => try testRequest(a, "two", "11:58:30", 100000),
        };
        try writeTestFile(tree, copy, copy_log);
        const with_peer = switch (kind) {
            .replayed_in_restored_peer, .replayed_in_empty_file, .replay_target_away, .comparison_rewritten => true,
            else => false,
        };
        const peer_log: []const u8 = switch (kind) {
            .replayed_in_empty_file => "",
            .replay_target_away => try testRequest(a, "three", "11:58:20", 100000),
            // An unpriced line exactly as long as the copy, so a rewrite keeps the file's size.
            .comparison_rewritten => blk: {
                const line = try a.alloc(u8, copy_log.len);
                @memset(line, ' ');
                const summary = "{\"type\":\"summary\",\"summary\":\"s\"}";
                @memcpy(line[0..summary.len], summary);
                line[line.len - 1] = '\n';
                break :blk line;
            },
            else => request,
        };
        if (with_peer) try writeTestFile(tree, peer, peer_log);
        try writeTestFile(tree, "projects/p/b.jsonl", "");
        var saved: std.ArrayList(FileRecord) = .empty;
        var logged_before: f64 = 0;
        for ([_][]const u8{ main, copy, peer }) |rel| {
            if (mem.eql(u8, rel, peer) and !with_peer) continue;
            const parsed = scan.parseFileCostSince(io, a, try tree.path(rel), 0) orelse scan.FileCost{ .size = 0, .cost = 0, .index_hash = 0, .rows = &.{} };
            try saved.append(a, .{ .path = try tree.path(rel), .size = parsed.size, .cost = parsed.cost });
            logged_before += parsed.cost;
        }
        try writeV2TestState(tree, try tree.path(main), .{ .total = 2.25, .transcript_cost = logged_before, .files = saved.items, .increments = &.{.{ .timestamp_ms = noon - 80 * s, .amount = 0.25 }} });
        try setTestMtime(io, try tree.path(dir_name ++ "/s.bin"), noon - 80 * s);
        const copied = try tree.tmp.dir.readFileAlloc(io, copy, a, .unlimited);
        try tree.tmp.dir.deleteFile(io, copy);
        if (kind == .replayed_in_restored_peer) try tree.tmp.dir.deleteFile(io, peer);
        const opening: f64 = if (kind == .replay_target_away) 0.85 else 0.55;
        try expectWindows(try testDisplay(tree, "s", 2.25, noon - 60 * s, day, end), opening, opening);
        var main_log = try mem.concat(a, u8, &.{ request, old_cp, try testCheckpoint(a, noon - 50 * s, 0.30), try testRequest(a, "next", "11:59:20", 100000) });
        try writeTestFile(tree, main, main_log);
        _ = try testDisplay(tree, "s", 0.30, noon - 30 * s, day, end);
        // A copy of the away request elsewhere is the same charge, whichever arrives first.
        switch (kind) {
            .replayed_before_restore, .replayed_between_closes => {
                main_log = try mem.concat(a, u8, &.{ main_log, copied });
                try writeTestFile(tree, main, main_log);
            },
            .replayed_in_new_file => try writeTestFile(tree, "projects/p/s/subagents/late.jsonl", copied),
            .replayed_in_restored_peer, .replayed_in_empty_file, .replay_target_away => try writeTestFile(tree, peer, try mem.concat(a, u8, &.{ peer_log, copied })),
            // What the closed basis counted cannot be read back from a log rewritten in place.
            .comparison_rewritten => try writeTestFile(tree, peer, copied),
            else => {},
        }
        _ = try testDisplay(tree, "s", 0.30, noon - 25 * s, day, end);
        // Until the logs a closed period counted can be read again, its comparison waits.
        const peer_now = if (kind == .replay_target_away) try tree.tmp.dir.readFileAlloc(io, peer, a, .unlimited) else "";
        if (kind == .replay_target_away) {
            try tree.tmp.dir.deleteFile(io, peer);
            _ = try testDisplay(tree, "s", 0.30, noon - 22 * s, day, end);
        }
        // Each closed period is compared with the logs as they were when it closed.
        if (kind == .replayed_between_closes) {
            main_log = try mem.concat(a, u8, &.{ main_log, try testCheckpoint(a, noon - 20 * s, 0.30), try testRequest(a, "third", "11:59:42", 100000) });
            try writeTestFile(tree, main, main_log);
            _ = try testDisplay(tree, "s", 0.30, noon - 15 * s, day, end);
        }
        try writeTestFile(tree, copy, copied);
        if (kind == .replay_target_away) {
            _ = try testDisplay(tree, "s", 0.30, noon - 12 * s, day, end);
            try writeTestFile(tree, peer, peer_now);
        }
        if (kind == .replayed_after_restore) {
            _ = try testDisplay(tree, "s", 0.30, noon - 10 * s, day, end);
            try writeTestFile(tree, main, try mem.concat(a, u8, &.{ main_log, copied }));
        }
        // An already paid request priced against the lowered basis now explains part of the old correction.
        if (kind == .cheaper_replay) try writeTestFile(tree, main, try mem.concat(a, u8, &.{ main_log, try testRequest(a, "late", "11:58:34", 50000) }));
        // Another session's view finds a restored subagent log only once the shared scan is rebuilt.
        try tree.tmp.dir.deleteFile(io, "statusline-cache.bin");
        const expected: f64 = switch (kind) {
            .duplicate, .moved_into_period => 0.85,
            .cheaper_replay => 0.70,
            .replayed_between_closes, .replay_target_away => 1.45,
            else => 1.15,
        };
        for ([_]?[]const u8{ "b", "s", null }) |id|
            try expectWindows(try testDisplay(tree, id, if (id != null and id.?[0] == 's') 0.30 else 0, noon, day, end), expected, expected);
    }
}

test "only a closed period with receipts keeps the logs it counted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const away: FileRecord = .{ .path = "/p/s/subagents/away.jsonl", .size = 50, .cost = 0.30, .v2_size = 50 };
    var state: State = .{
        .transcript_path = "/p/s.jsonl",
        .start_ms = 50,
        .baseline_ms = 100,
        .last_total = 1,
        .last_transcript_cost = 0,
        .pending_negative = 0,
        .files = &.{away},
        .increments = &.{},
    };
    for (0..3) |i| try state.closePeriod(a, 200 + @as(i64, @intCast(i)), 300 + @as(i64, @intCast(i)), true);
    try std.testing.expectEqual(@as(usize, 0), state.closed_logs.len);
    state.increments = &.{.{ .timestamp_ms = state.baseline_ms, .amount = 0.25 }};
    try state.closePeriod(a, 400, 500, true);
    try std.testing.expectEqual(@as(usize, 1), state.closed_logs.len);
}
