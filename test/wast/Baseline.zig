//! Recorded pass and skip counts for every script the default run executes.
//!
//! A conformance run that checks less than it used to still reports zero
//! failures. The baseline turns that into an error: each script must reach
//! exactly its recorded counts, so a new skip, a lost command, or a script that
//! disappears has to be written down in `expected.txt` to pass.

const std = @import("std");
const fmt = std.fmt;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const Baseline = @This();

pub const Counts = struct {
    passed: usize,
    skipped: usize,
};

pub const Verdict = union(enum) {
    match,
    /// The script is recorded with other counts.
    mismatch: Counts,
    /// The script is not recorded.
    unrecorded,
};

const Entry = struct {
    counts: Counts,
    seen: bool = false,
};

/// Keys borrow the text passed to `parse`.
entries: std.array_hash_map.String(Entry),

/// Parses `path<TAB>passed<TAB>skipped` lines. Blank lines and lines that start
/// with `#` are ignored.
pub fn parse(gpa: Allocator, text: []const u8) !Baseline {
    var self: Baseline = .{ .entries = .empty };
    errdefer self.deinit(gpa);
    var lines = mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        var fields = mem.splitScalar(u8, line, '\t');
        const path = fields.first();
        const passed = fields.next() orelse return error.BadBaselineLine;
        const skipped = fields.next() orelse return error.BadBaselineLine;
        if (path.len == 0 or fields.next() != null) return error.BadBaselineLine;
        const slot = try self.entries.getOrPut(gpa, path);
        if (slot.found_existing) return error.DuplicateBaselineEntry;
        // A bad number leaves the slot unset, but `errdefer` drops the map.
        slot.value_ptr.* = .{ .counts = .{
            .passed = fmt.parseInt(usize, passed, 10) catch return error.BadBaselineLine,
            .skipped = fmt.parseInt(usize, skipped, 10) catch return error.BadBaselineLine,
        } };
    }
    return self;
}

pub fn deinit(self: *Baseline, gpa: Allocator) void {
    self.entries.deinit(gpa);
    self.* = undefined;
}

/// Compares one finished script with its record and marks the record as seen.
pub fn check(self: *Baseline, path: []const u8, counts: Counts) Verdict {
    const entry = self.entries.getPtr(path) orelse return .unrecorded;
    entry.seen = true;
    if (entry.counts.passed == counts.passed and entry.counts.skipped == counts.skipped) {
        return .match;
    }
    return .{ .mismatch = entry.counts };
}

/// Returns the next recorded script that `check` never saw, starting at `from`,
/// and advances `from` past it.
pub fn nextUnseen(self: *const Baseline, from: *usize) ?[]const u8 {
    const values = self.entries.values();
    while (from.* < values.len) {
        const index = from.*;
        from.* += 1;
        if (!values[index].seen) return self.entries.keys()[index];
    }
    return null;
}

test "check compares both counts and reports unrecorded scripts" {
    const gpa = testing.allocator;
    var baseline: Baseline = try .parse(gpa, "# note\n\na.wast\t3\t1\nb.wast\t5\t0\n");
    defer baseline.deinit(gpa);

    try testing.expectEqual(
        Verdict.match,
        baseline.check("a.wast", .{ .passed = 3, .skipped = 1 }),
    );
    // Fewer passes, more passes, and a moved skip are all differences.
    const recorded: Verdict = .{ .mismatch = .{ .passed = 3, .skipped = 1 } };
    for ([_]Counts{
        .{ .passed = 2, .skipped = 1 },
        .{ .passed = 4, .skipped = 1 },
        .{ .passed = 3, .skipped = 2 },
    }) |counts| {
        try testing.expectEqual(recorded, baseline.check("a.wast", counts));
    }
    try testing.expectEqual(
        Verdict.unrecorded,
        baseline.check("c.wast", .{ .passed = 0, .skipped = 0 }),
    );
}

test "nextUnseen lists the scripts a run did not reach" {
    const gpa = testing.allocator;
    var baseline: Baseline = try .parse(gpa, "a.wast\t1\t0\nb.wast\t1\t0\nc.wast\t1\t0\n");
    defer baseline.deinit(gpa);
    _ = baseline.check("b.wast", .{ .passed = 1, .skipped = 0 });

    var from: usize = 0;
    try testing.expectEqualStrings("a.wast", baseline.nextUnseen(&from).?);
    try testing.expectEqualStrings("c.wast", baseline.nextUnseen(&from).?);
    try testing.expect(baseline.nextUnseen(&from) == null);
}

test "parse rejects malformed and duplicate lines" {
    const gpa = testing.allocator;
    const bad = [_][]const u8{ "a.wast", "a.wast\t1", "a.wast\t1\tx", "\t1\t1", "a.wast\t1\t1\t1" };
    for (bad) |text| {
        try testing.expectError(error.BadBaselineLine, Baseline.parse(gpa, text));
    }
    try testing.expectError(
        error.DuplicateBaselineEntry,
        Baseline.parse(gpa, "a.wast\t1\t0\na.wast\t1\t0\n"),
    );
}
