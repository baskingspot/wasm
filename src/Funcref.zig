// ziglint-ignore: Z040
//! Funcref identity: a reference points at the `Obj` its owning instance
//! allocated for the function, so it names the same function in every instance
//! and on the host.
//!
//! Tables, globals, and the value stack hold a `Handle`, the reference widened
//! to a 64-bit slot. Zero is the null funcref.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

pub const Handle = u64;

pub const Collector = *const fn () void;

/// Open `hold` scopes on this thread.
threadlocal var hold_depth: u32 = 0;
/// Collector to run when the last scope closes.
threadlocal var scheduled: ?Collector = null;

/// Defers collection until the matching `unhold`. A caller that releases
/// several references, or releases one before it overwrites the slot, holds
/// so the collector never reads a stale slot. Scopes nest.
pub fn hold() void {
    hold_depth += 1;
}

/// Closes a `hold` scope. The outermost one runs a scheduled collector once.
pub fn unhold() void {
    assert(hold_depth > 0);
    hold_depth -= 1;
    if (hold_depth != 0) return;
    const collector = scheduled orelse return;
    scheduled = null;
    collector();
}

/// Runs `collector` now, or once at the outermost `unhold`.
pub fn schedule(collector: Collector) void {
    if (hold_depth == 0) return collector();
    scheduled = collector;
}

/// Retain/release hooks supplied by the owning instance so tables and globals
/// can keep a Core alive without importing Instance.
pub const Ops = struct {
    /// `external` is true for roots owned outside any Core (instances and
    /// host-created tables/globals) and false for Core-owned references.
    retain: *const fn (context: *anyopaque, external: bool) void,
    release: *const fn (context: *anyopaque, external: bool) void,
};

/// One function of one instance. `func_index` is in the index space of the
/// owning `instance`.
pub const Obj = struct {
    instance: *anyopaque,
    func_index: u32,
    ops: *const Ops,
};

/// Widens a reference to a slot handle; null becomes 0.
pub fn toHandle(ref: ?*const Obj) Handle {
    return @intFromPtr(ref);
}

/// Reads a slot handle back into a reference; 0 becomes null.
pub fn fromHandle(handle: Handle) ?*const Obj {
    return @ptrFromInt(@as(usize, @intCast(handle)));
}

/// Returns the owning instance context, or null for the null funcref.
pub fn owner(handle: Handle) ?*anyopaque {
    const object = fromHandle(handle) orelse return null;
    return object.instance;
}

/// Retains the owning instance. `external` marks a root reference; null is a
/// no-op.
pub fn retain(handle: Handle, external: bool) void {
    const object = fromHandle(handle) orelse return;
    object.ops.retain(object.instance, external);
}

/// Releases the owning instance. `external` must match the flag passed to
/// `retain`; null is a no-op.
pub fn release(handle: Handle, external: bool) void {
    const object = fromHandle(handle) orelse return;
    object.ops.release(object.instance, external);
}

const TestProbe = struct {
    retains: u32 = 0,
    releases: u32 = 0,
};

fn probeRetain(context: *anyopaque, external: bool) void {
    _ = external;
    const probe: *TestProbe = @ptrCast(@alignCast(context));
    probe.retains += 1;
}

fn probeRelease(context: *anyopaque, external: bool) void {
    _ = external;
    const probe: *TestProbe = @ptrCast(@alignCast(context));
    probe.releases += 1;
}

const test_ops: Ops = .{ .retain = &probeRetain, .release = &probeRelease };

var test_collections: u32 = 0;

fn countCollection() void {
    test_collections += 1;
}

test "schedule runs once when the outermost hold closes" {
    test_collections = 0;
    schedule(&countCollection);
    try testing.expectEqual(@as(u32, 1), test_collections);

    hold();
    schedule(&countCollection);
    hold();
    schedule(&countCollection);
    unhold();
    try testing.expectEqual(@as(u32, 1), test_collections);
    unhold();
    try testing.expectEqual(@as(u32, 2), test_collections);

    hold();
    unhold();
    try testing.expectEqual(@as(u32, 2), test_collections);
}

test "null is handle zero and has no owner" {
    try testing.expectEqual(@as(Handle, 0), toHandle(null));
    try testing.expectEqual(@as(?*const Obj, null), fromHandle(0));
    try testing.expectEqual(@as(?*anyopaque, null), owner(0));
    retain(0, true);
    release(0, true);
}

test "handles round-trip identity and reach the owner" {
    var probe: TestProbe = .{};
    const objects = [_]Obj{
        .{ .instance = &probe, .func_index = 0, .ops = &test_ops },
        .{ .instance = &probe, .func_index = 5, .ops = &test_ops },
    };
    const first = toHandle(&objects[0]);
    const second = toHandle(&objects[1]);

    try testing.expect(first != 0);
    try testing.expect(first != second);
    try testing.expectEqual(@as(?*const Obj, &objects[0]), fromHandle(first));
    try testing.expectEqual(@as(?*const Obj, &objects[1]), fromHandle(second));
    try testing.expectEqual(@as(?*anyopaque, &probe), owner(first));

    retain(first, true);
    retain(second, false);
    release(first, true);
    try testing.expectEqual(@as(u32, 2), probe.retains);
    try testing.expectEqual(@as(u32, 1), probe.releases);
}
