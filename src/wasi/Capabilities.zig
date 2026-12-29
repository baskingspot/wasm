//! WASI capability set: guest arguments, environment, descriptor table,
//! preopened directories, and deterministic PRNG/clock defaults.
//!
//! `init` performs no host I/O so tests and embedders get a deterministic
//! sandbox; `initIo`/`bindIo` attach a `std.Io` for files, stdio, clock, and
//! host randomness.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const abi = @import("abi.zig");
const Fd = @import("Fd.zig");

pub const Access = Fd.Access;

const Capabilities = @This();

pub const Preopen = struct {
    path: []u8,
    access: Access,
};

/// Whether the clock and random sources follow the bound `Io` or the explicit
/// seeded values set through `setClock`/`setRandomSeed`.
const Source = enum { auto, forced };

const default_random_seed: u64 = 0;
const default_clock_ns: i64 = 0;
const default_resolution_ns: u64 = 1;

/// Upper bound on descriptor numbers so guest-controlled fds can never force an
/// unbounded table allocation or overflow fd arithmetic.
pub const max_fds: usize = 4096;

gpa: Allocator,
io: ?Io,
args: std.ArrayList([]u8),
env: std.ArrayList([]u8),
/// Descriptor table indexed by guest fd; `null` marks a closed slot.
fds: std.ArrayList(?Fd),
preopens: std.ArrayList(Preopen),
prng: std.Random.DefaultPrng,
clock_ns: i64,
random_source: Source,
clock_source: Source,

pub fn init(gpa: Allocator) !Capabilities {
    var self: Capabilities = .{
        .gpa = gpa,
        .io = null,
        .args = .empty,
        .env = .empty,
        .fds = .empty,
        .preopens = .empty,
        .prng = .init(default_random_seed),
        .clock_ns = default_clock_ns,
        .random_source = .auto,
        .clock_source = .auto,
    };
    errdefer self.deinit();
    try self.fds.append(gpa, Fd.standard(.stdin));
    try self.fds.append(gpa, Fd.standard(.stdout));
    try self.fds.append(gpa, Fd.standard(.stderr));
    return self;
}

pub fn initIo(gpa: Allocator, io: Io) !Capabilities {
    var self: Capabilities = try .init(gpa);
    self.io = io;
    return self;
}

pub fn deinit(self: *Capabilities) void {
    for (self.fds.items) |*slot| {
        if (slot.*) |*entry| entry.close(self.io);
    }
    self.fds.deinit(self.gpa);
    for (self.preopens.items) |pre| self.gpa.free(pre.path);
    self.preopens.deinit(self.gpa);
    self.freeStrings(&self.args);
    self.args.deinit(self.gpa);
    self.freeStrings(&self.env);
    self.env.deinit(self.gpa);
    self.* = undefined;
}

pub fn bindIo(self: *Capabilities, io: Io) void {
    self.io = io;
}

pub fn addPreopen(self: *Capabilities, path: []const u8, access: Access) !void {
    if (self.fds.items.len >= max_fds or self.preopens.items.len >= max_fds) {
        return error.ProcessFdQuotaExceeded;
    }
    const owned = try self.gpa.dupe(u8, path);
    errdefer self.gpa.free(owned);
    const index: u32 = @intCast(self.preopens.items.len);
    try self.preopens.append(self.gpa, .{ .path = owned, .access = access });
    errdefer _ = self.preopens.pop();
    try self.fds.append(self.gpa, Fd.preopen(index, access));
}

pub fn setArgs(self: *Capabilities, argv: []const []const u8) !void {
    const list = try self.copyStrings(argv);
    self.freeStrings(&self.args);
    self.args.deinit(self.gpa);
    self.args = list;
}

/// Copies `K=V` strings verbatim; the guest sees exactly what the embedder set.
pub fn setEnv(self: *Capabilities, env: []const []const u8) !void {
    const list = try self.copyStrings(env);
    self.freeStrings(&self.env);
    self.env.deinit(self.gpa);
    self.env = list;
}

pub fn setRandomSeed(self: *Capabilities, seed: u64) void {
    self.prng = .init(seed);
    self.random_source = .forced;
}

pub fn setClock(self: *Capabilities, ns: i64) void {
    self.clock_ns = ns;
    self.clock_source = .forced;
}

pub fn randomFill(self: *Capabilities, buf: []u8) void {
    if (self.random_source == .forced or self.io == null) {
        self.prng.random().bytes(buf);
        return;
    }
    self.io.?.random(buf);
}

pub fn clockNow(self: *Capabilities, clock_id: u32) u64 {
    if (self.clock_source == .auto) {
        if (self.io) |io| {
            const stamp = Io.Timestamp.now(io, clockFor(clock_id));
            return clampNanoseconds(stamp.nanoseconds);
        }
    }
    return if (self.clock_ns <= 0) 0 else @intCast(self.clock_ns);
}

pub fn clockResolution(self: *Capabilities, clock_id: u32) u64 {
    if (self.clock_source == .auto) {
        if (self.io) |io| {
            const duration = clockFor(clock_id).resolution(io) catch return default_resolution_ns;
            const ns = clampNanoseconds(duration.nanoseconds);
            return if (ns == 0) default_resolution_ns else ns;
        }
    }
    return default_resolution_ns;
}

pub fn fdAt(self: *Capabilities, index: u32) ?*Fd {
    if (index >= self.fds.items.len) return null;
    if (self.fds.items[index]) |*entry| return entry;
    return null;
}

/// Installs `entry` in the lowest closed slot, or appends; returns its fd.
/// Rejects allocation past `max_fds` with `ProcessFdQuotaExceeded` (MFILE).
pub fn allocFd(self: *Capabilities, entry: Fd) !u32 {
    for (self.fds.items, 0..) |slot, index| {
        if (slot == null) {
            self.fds.items[index] = entry;
            return @intCast(index);
        }
    }
    if (self.fds.items.len >= max_fds) return error.ProcessFdQuotaExceeded;
    try self.fds.append(self.gpa, entry);
    return @intCast(self.fds.items.len - 1);
}

pub fn closeFd(self: *Capabilities, index: u32) bool {
    if (index >= self.fds.items.len) return false;
    const slot = &self.fds.items[index];
    if (slot.* == null) return false;
    slot.*.?.close(self.io);
    slot.* = null;
    return true;
}

pub fn renumberFd(self: *Capabilities, from: u32, to: u32) !void {
    if (self.fdAt(from) == null) return error.BadFd;
    if (from == to) return;
    const target: usize = std.math.cast(usize, to) orelse return error.BadFd;
    if (target >= max_fds) return error.BadFd;
    if (target >= self.fds.items.len) {
        const old_len = self.fds.items.len;
        const new_len = std.math.add(usize, target, 1) catch return error.BadFd;
        if (new_len > max_fds) return error.BadFd;
        try self.fds.resize(self.gpa, new_len);
        for (self.fds.items[old_len..]) |*slot| slot.* = null;
    }
    _ = self.closeFd(to);
    self.fds.items[target] = self.fds.items[from];
    self.fds.items[from] = null;
}

fn copyStrings(self: *Capabilities, source: []const []const u8) !std.ArrayList([]u8) {
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        self.freeStrings(&list);
        list.deinit(self.gpa);
    }
    for (source) |text| {
        const copy = try self.gpa.dupe(u8, text);
        list.append(self.gpa, copy) catch |err| {
            self.gpa.free(copy);
            return err;
        };
    }
    return list;
}

fn freeStrings(self: *Capabilities, list: *std.ArrayList([]u8)) void {
    for (list.items) |text| self.gpa.free(text);
    list.clearRetainingCapacity();
}

fn clockFor(clock_id: u32) Io.Clock {
    return switch (clock_id) {
        abi.CLOCKID_REALTIME => .real,
        abi.CLOCKID_MONOTONIC => .awake,
        abi.CLOCKID_PROCESS_CPUTIME_ID => .cpu_process,
        abi.CLOCKID_THREAD_CPUTIME_ID => .cpu_thread,
        else => .awake,
    };
}

fn clampNanoseconds(ns: i96) u64 {
    if (ns <= 0) return 0;
    return std.math.cast(u64, ns) orelse std.math.maxInt(u64);
}

test "init is pure and installs stdio on fds 0-2" {
    var caps: Capabilities = try .init(testing.allocator);
    defer caps.deinit();

    try testing.expect(caps.io == null);
    try testing.expectEqual(@as(usize, 0), caps.args.items.len);
    try testing.expectEqual(@as(usize, 0), caps.env.items.len);
    try testing.expectEqual(@as(usize, 3), caps.fds.items.len);
    try testing.expect(caps.fdAt(0) != null);
    try testing.expect(caps.fdAt(1) != null);
    try testing.expect(caps.fdAt(2) != null);
    try testing.expect(caps.fdAt(3) == null);

    const input = caps.fdAt(0).?;
    try testing.expect(input.hasRight(abi.RIGHTS_FD_READ));
    try testing.expect(!input.hasRight(abi.RIGHTS_FD_WRITE));
    try testing.expect(caps.fdAt(1).?.hasRight(abi.RIGHTS_FD_WRITE));
    try testing.expect(caps.fdAt(2).?.hasRight(abi.RIGHTS_FD_WRITE));
}

test "addPreopen copies the path and assigns fds from 3" {
    var caps: Capabilities = try .init(testing.allocator);
    defer caps.deinit();

    var path_buf = [_]u8{ 'w', 'o', 'r', 'k' };
    try caps.addPreopen(&path_buf, .{ .read = true, .write = false });
    path_buf[0] = 'X';
    try caps.addPreopen("/tmp/data", .{ .read = true, .write = true });

    try testing.expectEqual(@as(usize, 2), caps.preopens.items.len);
    try testing.expectEqualStrings("work", caps.preopens.items[0].path);
    try testing.expectEqualStrings("/tmp/data", caps.preopens.items[1].path);

    const first = caps.fdAt(3).?;
    try testing.expectEqual(@as(u32, 0), first.kind.preopen);
    try testing.expect(first.hasRight(abi.RIGHTS_FD_READ));
    try testing.expect(!first.hasRight(abi.RIGHTS_FD_WRITE));

    const second = caps.fdAt(4).?;
    try testing.expectEqual(@as(u32, 1), second.kind.preopen);
    try testing.expect(second.hasRight(abi.RIGHTS_FD_WRITE));
    try testing.expectEqual(Access{ .read = true, .write = true }, caps.preopens.items[1].access);
}

test "setArgs and setEnv own copies" {
    var caps: Capabilities = try .init(testing.allocator);
    defer caps.deinit();

    var arg_buf = [_]u8{ 'a', 'b', 'c' };
    const argv = [_][]const u8{ &arg_buf, "second" };
    try caps.setArgs(&argv);
    arg_buf[0] = 'Z';
    try testing.expectEqual(@as(usize, 2), caps.args.items.len);
    try testing.expectEqualStrings("abc", caps.args.items[0]);
    try testing.expectEqualStrings("second", caps.args.items[1]);

    try caps.setArgs(&.{"only"});
    try testing.expectEqual(@as(usize, 1), caps.args.items.len);
    try testing.expectEqualStrings("only", caps.args.items[0]);

    const env = [_][]const u8{ "KEY=value", "EMPTY=" };
    try caps.setEnv(&env);
    try testing.expectEqualStrings("KEY=value", caps.env.items[0]);
    try testing.expectEqualStrings("EMPTY=", caps.env.items[1]);

    try caps.setEnv(&.{});
    try testing.expectEqual(@as(usize, 0), caps.env.items.len);
}

test "random fill is deterministic without io and reseeds" {
    var a: Capabilities = try .init(testing.allocator);
    defer a.deinit();
    var b: Capabilities = try .init(testing.allocator);
    defer b.deinit();

    var first: [32]u8 = undefined;
    var second: [32]u8 = undefined;
    a.randomFill(&first);
    b.randomFill(&second);
    try testing.expectEqualSlices(u8, &first, &second);

    a.setRandomSeed(42);
    b.setRandomSeed(42);
    var seeded_a: [16]u8 = undefined;
    var seeded_b: [16]u8 = undefined;
    a.randomFill(&seeded_a);
    b.randomFill(&seeded_b);
    try testing.expectEqualSlices(u8, &seeded_a, &seeded_b);

    var next_a: [16]u8 = undefined;
    var next_b: [16]u8 = undefined;
    a.randomFill(&next_a);
    b.randomFill(&next_b);
    try testing.expectEqualSlices(u8, &next_a, &next_b);
    try testing.expect(!std.mem.eql(u8, &seeded_a, &next_a));

    a.setRandomSeed(42);
    var replay: [16]u8 = undefined;
    a.randomFill(&replay);
    try testing.expectEqualSlices(u8, &seeded_a, &replay);

    b.setRandomSeed(43);
    var other: [16]u8 = undefined;
    b.randomFill(&other);
    try testing.expect(!std.mem.eql(u8, &seeded_a, &other));
}

test "clock is manual and deterministic without io" {
    var caps: Capabilities = try .init(testing.allocator);
    defer caps.deinit();

    try testing.expectEqual(@as(u64, 0), caps.clockNow(abi.CLOCKID_REALTIME));
    try testing.expectEqual(@as(u64, 0), caps.clockNow(abi.CLOCKID_MONOTONIC));
    try testing.expectEqual(default_resolution_ns, caps.clockResolution(abi.CLOCKID_REALTIME));

    caps.setClock(1_700_000_000);
    try testing.expectEqual(@as(u64, 1_700_000_000), caps.clockNow(abi.CLOCKID_REALTIME));
    try testing.expectEqual(@as(u64, 1_700_000_000), caps.clockNow(abi.CLOCKID_MONOTONIC));
    try testing.expectEqual(@as(u64, 1_700_000_000), caps.clockNow(abi.CLOCKID_PROCESS_CPUTIME_ID));
    try testing.expectEqual(@as(u64, 1_700_000_000), caps.clockNow(abi.CLOCKID_THREAD_CPUTIME_ID));
    try testing.expectEqual(default_resolution_ns, caps.clockResolution(abi.CLOCKID_MONOTONIC));

    caps.setClock(-5);
    try testing.expectEqual(@as(u64, 0), caps.clockNow(abi.CLOCKID_REALTIME));
}

test "fd allocation reuses closed slots and renumber moves entries" {
    var caps: Capabilities = try .init(testing.allocator);
    defer caps.deinit();

    try caps.addPreopen("/a", .{ .read = true, .write = false });
    try caps.addPreopen("/b", .{ .read = true, .write = false });

    try testing.expect(caps.closeFd(3));
    try testing.expect(caps.fdAt(3) == null);
    try testing.expect(!caps.closeFd(3));

    const reused = try caps.allocFd(Fd.preopen(9, .{ .read = false, .write = true }));
    try testing.expectEqual(@as(u32, 3), reused);
    try testing.expectEqual(@as(u32, 9), caps.fdAt(3).?.kind.preopen);

    try caps.renumberFd(3, 4);
    try testing.expect(caps.fdAt(3) == null);
    try testing.expectEqual(@as(u32, 9), caps.fdAt(4).?.kind.preopen);

    try caps.renumberFd(0, 7);
    try testing.expect(caps.fdAt(0) == null);
    try testing.expect(caps.fdAt(7) != null);
    try testing.expectEqual(Fd.Stdio.stdin, caps.fdAt(7).?.kind.stdio);

    try testing.expectError(error.BadFd, caps.renumberFd(0, 1));
    try caps.renumberFd(7, 7);
    try testing.expect(caps.fdAt(7) != null);
}

test "renumberFd rejects out-of-range and overflow targets" {
    var caps: Capabilities = try .init(testing.allocator);
    defer caps.deinit();
    try caps.addPreopen("/a", .{ .read = true, .write = false });

    try testing.expectError(error.BadFd, caps.renumberFd(0, 0xFFFF_FFFF));
    try testing.expectError(error.BadFd, caps.renumberFd(0, std.math.maxInt(u32)));
    try testing.expectError(error.BadFd, caps.renumberFd(0, @intCast(max_fds)));
    try testing.expectError(error.BadFd, caps.renumberFd(0xFFFF_FFFF, 1));
    try testing.expectError(error.BadFd, caps.renumberFd(@intCast(max_fds), 1));
    try testing.expect(caps.fdAt(0) != null);
    try testing.expect(caps.fdAt(3) != null);

    const highest: u32 = @intCast(max_fds - 1);
    try caps.renumberFd(3, highest);
    try testing.expect(caps.fdAt(3) == null);
    try testing.expectEqual(@as(u32, max_fds - 1), caps.fds.items.len - 1);
    try testing.expect(caps.fdAt(highest) != null);

    try testing.expectError(error.BadFd, caps.renumberFd(highest, 0xFFFF_FFFF));
    try testing.expectError(error.BadFd, caps.renumberFd(highest, @intCast(max_fds)));
    try testing.expect(caps.fdAt(highest) != null);

    // The closed slot left behind stays reusable without growing the table.
    const reused = try caps.allocFd(Fd.preopen(5, .{ .read = false, .write = true }));
    try testing.expectEqual(@as(u32, 3), reused);
}

test "allocFd enforces the descriptor table cap" {
    var caps: Capabilities = try .init(testing.allocator);
    defer caps.deinit();
    try caps.fds.ensureTotalCapacity(caps.gpa, max_fds);
    while (caps.fds.items.len < max_fds) try caps.fds.append(caps.gpa, Fd.standard(.stdin));

    try testing.expectError(error.ProcessFdQuotaExceeded, caps.allocFd(Fd.standard(.stdin)));
    try testing.expectEqual(@as(usize, max_fds), caps.fds.items.len);

    try testing.expect(caps.closeFd(max_fds - 1));
    const reused = try caps.allocFd(Fd.standard(.stdin));
    try testing.expectEqual(@as(u32, max_fds - 1), reused);
}

test "clockFor maps preview1 clocks to matching Io clocks" {
    try testing.expectEqual(Io.Clock.real, clockFor(abi.CLOCKID_REALTIME));
    try testing.expectEqual(Io.Clock.awake, clockFor(abi.CLOCKID_MONOTONIC));
    try testing.expectEqual(Io.Clock.cpu_process, clockFor(abi.CLOCKID_PROCESS_CPUTIME_ID));
    try testing.expectEqual(Io.Clock.cpu_thread, clockFor(abi.CLOCKID_THREAD_CPUTIME_ID));
}
