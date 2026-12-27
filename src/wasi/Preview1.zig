//! WASI snapshot preview1 host functions and their import table.
//!
//! Every entry in `imports_table` pairs one `wasi_snapshot_preview1` name from
//! `abi.funcs` with its implementation; `init` builds the table and `imports`
//! binds each entry's context to this `Preview1`. Host I/O goes through the
//! capability set's optional `std.Io`; without it host operations return
//! `NOSYS` while args, env, prestat, clock, random, and scheduling still work.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const testing = std.testing;

const wasm = @import("wasm");
const Call = wasm.Call;
const Import = wasm.Import;
const HostFn = Import.HostFn;
const Imports = wasm.Imports;
const Memory = wasm.Memory;
const Trap = wasm.Trap;

const abi = @import("abi.zig");
const Capabilities = @import("Capabilities.zig");
const Fd = @import("Fd.zig");

const Preview1 = @This();
const func_count = 45;
const module_name = "wasi_snapshot_preview1";

caps: *Capabilities,
imports_table: [func_count]Import,

/// One implementation per `abi.funcs` entry, in the same order.
const impls = [_]HostFn{
    &argsGet,
    &argsSizesGet,
    &clockResGet,
    &clockTimeGet,
    &environGet,
    &environSizesGet,
    &fdAdvise,
    &fdAllocate,
    &fdClose,
    &fdDatasync,
    &fdPread,
    &fdPwrite,
    &fdRead,
    &fdReaddir,
    &fdRenumber,
    &fdSeek,
    &fdSync,
    &fdTell,
    &fdWrite,
    &fdFdstatGet,
    &fdFdstatSetFlags,
    &fdFdstatSetRights,
    &fdFilestatGet,
    &fdFilestatSetSize,
    &fdFilestatSetTimes,
    &fdPrestatGet,
    &fdPrestatDirName,
    &pathCreateDirectory,
    &pathFilestatGet,
    &pathFilestatSetTimes,
    &pathLink,
    &pathOpen,
    &pathReadlink,
    &pathRemoveDirectory,
    &pathRename,
    &pathSymlink,
    &pathUnlinkFile,
    &pollOneoff,
    &procExit,
    &randomGet,
    &schedYield,
    &sockAccept,
    &sockRecv,
    &sockSend,
    &sockShutdown,
};

pub fn init(caps: *Capabilities) Preview1 {
    comptime assert(abi.funcs.len == func_count);
    comptime assert(impls.len == func_count);
    var self: Preview1 = .{ .caps = caps, .imports_table = undefined };
    for (impls, 0..) |func, index| {
        self.imports_table[index] = .{
            .module = module_name,
            .name = abi.funcs[index].name,
            .func = func,
        };
    }
    return self;
}

/// Returns a slice into `self` after pointing every entry's context back at
/// `self`, so host functions can reach the capability set.
pub fn imports(self: *Preview1) Imports {
    for (&self.imports_table) |*entry| entry.context = self;
    return &self.imports_table;
}

// ---------------------------------------------------------------------------
// args and environment
// ---------------------------------------------------------------------------

fn argsGet(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const argv_ptr = argU32(call, 0);
    const buf_ptr = argU32(call, 1);
    writeStrings(mem, argv_ptr, buf_ptr, self.caps.args.items) catch |err| {
        return fail(call, err);
    };
    return returnErrno(call, .SUCCESS);
}

fn argsSizesGet(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const strings = self.caps.args.items;
    const count = std.math.cast(u32, strings.len) orelse return returnErrno(call, .OVERFLOW);
    const bytes = stringsByteSize(strings) catch |err| return fail(call, err);
    writeU32(mem, argU32(call, 0), count) catch |err| return fail(call, err);
    writeU32(mem, argU32(call, 1), bytes) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn environGet(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const env_ptr = argU32(call, 0);
    const buf_ptr = argU32(call, 1);
    writeStrings(mem, env_ptr, buf_ptr, self.caps.env.items) catch |err| {
        return fail(call, err);
    };
    return returnErrno(call, .SUCCESS);
}

fn environSizesGet(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const strings = self.caps.env.items;
    const count = std.math.cast(u32, strings.len) orelse return returnErrno(call, .OVERFLOW);
    const bytes = stringsByteSize(strings) catch |err| return fail(call, err);
    writeU32(mem, argU32(call, 0), count) catch |err| return fail(call, err);
    writeU32(mem, argU32(call, 1), bytes) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

// ---------------------------------------------------------------------------
// clocks, random, and scheduling
// ---------------------------------------------------------------------------

fn clockResGet(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const clock_id = argU32(call, 0);
    if (!validClock(clock_id)) return returnErrno(call, .INVAL);
    const resolution = self.caps.clockResolution(clock_id);
    writeU64(mem, argU32(call, 1), resolution) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn clockTimeGet(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const clock_id = argU32(call, 0);
    if (!validClock(clock_id)) return returnErrno(call, .INVAL);
    const now = self.caps.clockNow(clock_id);
    writeU64(mem, argU32(call, 2), now) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn randomGet(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const dest = mutableBytes(mem, argU32(call, 0), argU32(call, 1)) catch |err| {
        return fail(call, err);
    };
    self.caps.randomFill(dest);
    return returnErrno(call, .SUCCESS);
}

fn schedYield(call: *Call) Trap!void {
    if (call.memory() == null) return returnErrno(call, .FAULT);
    return returnErrno(call, .SUCCESS);
}

fn procExit(call: *Call) Trap!void {
    const code: u32 = @bitCast(call.arg(0).i32);
    call.requestExit(code);
}

// ---------------------------------------------------------------------------
// fd operations
// ---------------------------------------------------------------------------

fn fdAdvise(call: *Call) Trap!void {
    const self = call.context(Preview1);
    if (call.memory() == null) return returnErrno(call, .FAULT);
    if (self.caps.io == null) return returnErrno(call, .NOSYS);
    const entry = self.caps.fdAt(argU32(call, 0)) orelse return returnErrno(call, .BADF);
    if (!entry.hasRight(abi.RIGHTS_FD_ADVISE)) return returnErrno(call, .NOTCAPABLE);
    if (argU32(call, 3) > abi.ADVICE_NOREUSE) return returnErrno(call, .INVAL);
    return returnErrno(call, .SUCCESS);
}

fn fdAllocate(call: *Call) Trap!void {
    const self = call.context(Preview1);
    if (call.memory() == null) return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const entry = self.caps.fdAt(argU32(call, 0)) orelse return returnErrno(call, .BADF);
    if (!entry.hasRight(abi.RIGHTS_FD_ALLOCATE)) return returnErrno(call, .NOTCAPABLE);
    const file = fileOf(entry) orelse return returnErrno(call, .BADF);
    const end = std.math.add(u64, argU64(call, 1), argU64(call, 2)) catch {
        return returnErrno(call, .FBIG);
    };
    allocateTo(file, io, end) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn fdClose(call: *Call) Trap!void {
    const self = call.context(Preview1);
    if (call.memory() == null) return returnErrno(call, .FAULT);
    if (self.caps.io == null) return returnErrno(call, .NOSYS);
    const fd = argU32(call, 0);
    if (!self.caps.closeFd(fd)) return returnErrno(call, .BADF);
    return returnErrno(call, .SUCCESS);
}

fn fdDatasync(call: *Call) Trap!void {
    const self = call.context(Preview1);
    if (call.memory() == null) return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const entry = self.caps.fdAt(argU32(call, 0)) orelse return returnErrno(call, .BADF);
    if (!entry.hasRight(abi.RIGHTS_FD_DATASYNC)) return returnErrno(call, .NOTCAPABLE);
    if (fileOf(entry)) |file| file.sync(io) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn fdPread(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const entry = self.caps.fdAt(argU32(call, 0)) orelse return returnErrno(call, .BADF);
    if (!entry.hasRight(abi.RIGHTS_FD_READ)) return returnErrno(call, .NOTCAPABLE);
    const file = fileOf(entry) orelse return returnErrno(call, .SPIPE);
    const total = preadInto(
        mem,
        file,
        io,
        argU32(call, 1),
        argU32(call, 2),
        argU64(call, 3),
    ) catch |err| {
        return fail(call, err);
    };
    const count = std.math.cast(u32, total) orelse return returnErrno(call, .OVERFLOW);
    writeU32(mem, argU32(call, 4), count) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn fdPwrite(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const entry = self.caps.fdAt(argU32(call, 0)) orelse return returnErrno(call, .BADF);
    if (!entry.hasRight(abi.RIGHTS_FD_WRITE)) return returnErrno(call, .NOTCAPABLE);
    const file = fileOf(entry) orelse return returnErrno(call, .SPIPE);
    const total = pwriteFrom(
        mem,
        file,
        io,
        argU32(call, 1),
        argU32(call, 2),
        argU64(call, 3),
    ) catch |err| {
        return fail(call, err);
    };
    const count = std.math.cast(u32, total) orelse return returnErrno(call, .OVERFLOW);
    writeU32(mem, argU32(call, 4), count) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn fdRead(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const entry = self.caps.fdAt(argU32(call, 0)) orelse return returnErrno(call, .BADF);
    if (!entry.hasRight(abi.RIGHTS_FD_READ)) return returnErrno(call, .NOTCAPABLE);
    const total = doFdRead(entry, mem, io, argU32(call, 1), argU32(call, 2)) catch |err| {
        return fail(call, err);
    };
    const count = std.math.cast(u32, total) orelse return returnErrno(call, .OVERFLOW);
    writeU32(mem, argU32(call, 3), count) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn fdWrite(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const entry = self.caps.fdAt(argU32(call, 0)) orelse return returnErrno(call, .BADF);
    if (!entry.hasRight(abi.RIGHTS_FD_WRITE)) return returnErrno(call, .NOTCAPABLE);
    const total = doFdWrite(entry, mem, io, argU32(call, 1), argU32(call, 2)) catch |err| {
        return fail(call, err);
    };
    const count = std.math.cast(u32, total) orelse return returnErrno(call, .OVERFLOW);
    writeU32(mem, argU32(call, 3), count) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn fdReaddir(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const used = doReaddir(
        self,
        io,
        mem,
        argU32(call, 0),
        argU32(call, 1),
        argU32(call, 2),
        argU64(call, 3),
    ) catch |err| return fail(call, err);
    writeU32(mem, argU32(call, 4), used) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn fdRenumber(call: *Call) Trap!void {
    const self = call.context(Preview1);
    if (call.memory() == null) return returnErrno(call, .FAULT);
    if (self.caps.io == null) return returnErrno(call, .NOSYS);
    self.caps.renumberFd(argU32(call, 0), argU32(call, 1)) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn fdSeek(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const entry = self.caps.fdAt(argU32(call, 0)) orelse return returnErrno(call, .BADF);
    if (!entry.hasRight(abi.RIGHTS_FD_SEEK)) return returnErrno(call, .NOTCAPABLE);
    const offset = argI64(call, 1);
    const whence = argU32(call, 2);
    const position = doSeek(entry, io, offset, whence) catch |err| return fail(call, err);
    writeU64(mem, argU32(call, 3), position) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn fdSync(call: *Call) Trap!void {
    const self = call.context(Preview1);
    if (call.memory() == null) return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const entry = self.caps.fdAt(argU32(call, 0)) orelse return returnErrno(call, .BADF);
    if (!entry.hasRight(abi.RIGHTS_FD_SYNC)) return returnErrno(call, .NOTCAPABLE);
    if (fileOf(entry)) |file| file.sync(io) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn fdTell(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    if (self.caps.io == null) return returnErrno(call, .NOSYS);
    const entry = self.caps.fdAt(argU32(call, 0)) orelse return returnErrno(call, .BADF);
    if (!entry.hasRight(abi.RIGHTS_FD_TELL)) return returnErrno(call, .NOTCAPABLE);
    if (fileOf(entry) == null) return returnErrno(call, .SPIPE);
    writeU64(mem, argU32(call, 1), entry.offset) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn fdFdstatGet(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    if (self.caps.io == null) return returnErrno(call, .NOSYS);
    const entry = self.caps.fdAt(argU32(call, 0)) orelse return returnErrno(call, .BADF);
    var buf: [24]u8 = undefined;
    abi.encodeFdstat(&buf, entry.fdstat());
    mem.write(argU32(call, 1), &buf) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn fdFdstatSetFlags(call: *Call) Trap!void {
    const self = call.context(Preview1);
    if (call.memory() == null) return returnErrno(call, .FAULT);
    if (self.caps.io == null) return returnErrno(call, .NOSYS);
    const entry = self.caps.fdAt(argU32(call, 0)) orelse return returnErrno(call, .BADF);
    if (!entry.hasRight(abi.RIGHTS_FD_FDSTAT_SET_FLAGS)) return returnErrno(call, .NOTCAPABLE);
    entry.flags = @truncate(argU32(call, 1));
    return returnErrno(call, .SUCCESS);
}

fn fdFdstatSetRights(call: *Call) Trap!void {
    const self = call.context(Preview1);
    if (call.memory() == null) return returnErrno(call, .FAULT);
    if (self.caps.io == null) return returnErrno(call, .NOSYS);
    const entry = self.caps.fdAt(argU32(call, 0)) orelse return returnErrno(call, .BADF);
    const base = argU64(call, 1);
    const inheriting = argU64(call, 2);
    if (base & ~entry.rights != 0 or inheriting & ~entry.inheriting != 0) {
        return returnErrno(call, .NOTCAPABLE);
    }
    entry.rights = base;
    entry.inheriting = inheriting;
    return returnErrno(call, .SUCCESS);
}

fn fdFilestatGet(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const fd = argU32(call, 0);
    const entry = self.caps.fdAt(fd) orelse return returnErrno(call, .BADF);
    if (!entry.hasRight(abi.RIGHTS_FD_FILESTAT_GET)) return returnErrno(call, .NOTCAPABLE);
    const stat = statForFd(self, io, fd) catch |err| return fail(call, err);
    writeFilestat(mem, argU32(call, 1), stat) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn fdFilestatSetSize(call: *Call) Trap!void {
    const self = call.context(Preview1);
    if (call.memory() == null) return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const entry = self.caps.fdAt(argU32(call, 0)) orelse return returnErrno(call, .BADF);
    if (!entry.hasRight(abi.RIGHTS_FD_FILESTAT_SET_SIZE)) return returnErrno(call, .NOTCAPABLE);
    switch (entry.kind) {
        .file => |file| file.setLength(io, argU64(call, 1)) catch |err| return fail(call, err),
        .dir, .preopen => return returnErrno(call, .ISDIR),
        .stdio => return returnErrno(call, .BADF),
    }
    return returnErrno(call, .SUCCESS);
}

fn fdFilestatSetTimes(call: *Call) Trap!void {
    const self = call.context(Preview1);
    if (call.memory() == null) return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const entry = self.caps.fdAt(argU32(call, 0)) orelse return returnErrno(call, .BADF);
    if (!entry.hasRight(abi.RIGHTS_FD_FILESTAT_SET_TIMES)) return returnErrno(call, .NOTCAPABLE);
    const times = timesFromFlags(
        argU64(call, 1),
        argU64(call, 2),
        @truncate(argU32(call, 3)),
    ) catch |err| {
        return fail(call, err);
    };
    switch (entry.kind) {
        .file => |file| file.setTimestamps(io, .{
            .access_timestamp = times.access,
            .modify_timestamp = times.modify,
        }) catch |err| return fail(call, err),
        .dir => |dir| dir.setTimestamps(io, ".", .{
            .follow_symlinks = true,
            .access_timestamp = times.access,
            .modify_timestamp = times.modify,
        }) catch |err| return fail(call, err),
        .preopen => setPreopenTimes(
            self,
            io,
            argU32(call, 0),
            times,
        ) catch |err| return fail(call, err),
        .stdio => return returnErrno(call, .BADF),
    }
    return returnErrno(call, .SUCCESS);
}

fn fdPrestatGet(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const entry = self.caps.fdAt(argU32(call, 0)) orelse return returnErrno(call, .BADF);
    const preopen_index = switch (entry.kind) {
        .preopen => |index| index,
        else => return returnErrno(call, .BADF),
    };
    const path = self.caps.preopens.items[preopen_index].path;
    const name_len = std.math.cast(u32, path.len) orelse return returnErrno(call, .OVERFLOW);
    var buf: [8]u8 = undefined;
    abi.encodePrestat(&buf, .{ .tag = abi.PREOPENTYPE_DIR, .name_len = name_len });
    mem.write(argU32(call, 1), &buf) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn fdPrestatDirName(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const entry = self.caps.fdAt(argU32(call, 0)) orelse return returnErrno(call, .BADF);
    const preopen_index = switch (entry.kind) {
        .preopen => |index| index,
        else => return returnErrno(call, .BADF),
    };
    const path = self.caps.preopens.items[preopen_index].path;
    if (argU32(call, 2) < path.len) return returnErrno(call, .NAMETOOLONG);
    mem.write(argU32(call, 1), path) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

// ---------------------------------------------------------------------------
// path operations
// ---------------------------------------------------------------------------

fn pathCreateDirectory(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const fd = argU32(call, 0);
    const entry = self.caps.fdAt(fd) orelse return returnErrno(call, .BADF);
    if (!entry.hasRight(abi.RIGHTS_PATH_CREATE_DIRECTORY)) return returnErrno(call, .NOTCAPABLE);
    const path = resolveGuest(mem, argU32(call, 1), argU32(call, 2)) catch |err| {
        return fail(call, err);
    };
    doMkdir(self, io, fd, path) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn pathFilestatGet(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const fd = argU32(call, 0);
    const entry = self.caps.fdAt(fd) orelse return returnErrno(call, .BADF);
    if (!entry.hasRight(abi.RIGHTS_PATH_FILESTAT_GET)) return returnErrno(call, .NOTCAPABLE);
    const path = resolveGuest(mem, argU32(call, 2), argU32(call, 3)) catch |err| {
        return fail(call, err);
    };
    const stat = doPathStat(self, io, fd, path, argU32(call, 1)) catch |err| return fail(call, err);
    writeFilestat(mem, argU32(call, 4), stat) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn pathFilestatSetTimes(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const fd = argU32(call, 0);
    const entry = self.caps.fdAt(fd) orelse return returnErrno(call, .BADF);
    if (!entry.hasRight(abi.RIGHTS_PATH_FILESTAT_SET_TIMES)) {
        return returnErrno(call, .NOTCAPABLE);
    }
    const path = resolveGuest(mem, argU32(call, 2), argU32(call, 3)) catch |err| {
        return fail(call, err);
    };
    const times = timesFromFlags(
        argU64(call, 4),
        argU64(call, 5),
        @truncate(argU32(call, 6)),
    ) catch |err| {
        return fail(call, err);
    };
    doPathSetTimes(self, io, fd, path, argU32(call, 1), times) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn pathLink(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const old_fd = argU32(call, 0);
    const old_entry = self.caps.fdAt(old_fd) orelse return returnErrno(call, .BADF);
    if (!old_entry.hasRight(abi.RIGHTS_PATH_LINK_SOURCE)) return returnErrno(call, .NOTCAPABLE);
    const new_fd = argU32(call, 4);
    const new_entry = self.caps.fdAt(new_fd) orelse return returnErrno(call, .BADF);
    if (!new_entry.hasRight(abi.RIGHTS_PATH_LINK_TARGET)) return returnErrno(call, .NOTCAPABLE);
    const old_path = resolveGuest(mem, argU32(call, 2), argU32(call, 3)) catch |err| {
        return fail(call, err);
    };
    const new_path = resolveGuest(mem, argU32(call, 5), argU32(call, 6)) catch |err| {
        return fail(call, err);
    };
    doLink(self, io, old_fd, old_path, new_fd, new_path, argU32(call, 1)) catch |err| {
        return fail(call, err);
    };
    return returnErrno(call, .SUCCESS);
}

fn pathOpen(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const dir_fd = argU32(call, 0);
    const dir_entry = self.caps.fdAt(dir_fd) orelse return returnErrno(call, .BADF);
    if (!dir_entry.hasRight(abi.RIGHTS_PATH_OPEN)) return returnErrno(call, .NOTCAPABLE);
    const path = resolveGuest(mem, argU32(call, 2), argU32(call, 3)) catch |err| {
        return fail(call, err);
    };
    const request: OpenRequest = .{
        .oflags = @truncate(argU32(call, 4)),
        .base = argU64(call, 5),
        .inheriting = argU64(call, 6),
        .fdflags = @truncate(argU32(call, 7)),
        .follow = argU32(call, 1) & abi.LOOKUPFLAGS_SYMLINK_FOLLOW != 0,
    };
    const entry = openEntry(self, io, dir_fd, dir_entry, path, request) catch |err| {
        return fail(call, err);
    };
    const new_fd = self.caps.allocFd(entry) catch |err| return fail(call, err);
    errdefer _ = self.caps.closeFd(new_fd);
    writeU32(mem, argU32(call, 8), new_fd) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn pathReadlink(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const fd = argU32(call, 0);
    const entry = self.caps.fdAt(fd) orelse return returnErrno(call, .BADF);
    if (!entry.hasRight(abi.RIGHTS_PATH_READLINK)) return returnErrno(call, .NOTCAPABLE);
    const path = resolveGuest(mem, argU32(call, 1), argU32(call, 2)) catch |err| {
        return fail(call, err);
    };
    const used = doReadlink(self, io, fd, path, mem, argU32(call, 3), argU32(call, 4)) catch |err| {
        return fail(call, err);
    };
    writeU32(mem, argU32(call, 5), used) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn pathRemoveDirectory(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const fd = argU32(call, 0);
    const entry = self.caps.fdAt(fd) orelse return returnErrno(call, .BADF);
    if (!entry.hasRight(abi.RIGHTS_PATH_REMOVE_DIRECTORY)) return returnErrno(call, .NOTCAPABLE);
    const path = resolveGuest(mem, argU32(call, 1), argU32(call, 2)) catch |err| {
        return fail(call, err);
    };
    doDeleteDir(self, io, fd, path) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn pathRename(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const old_fd = argU32(call, 0);
    const old_entry = self.caps.fdAt(old_fd) orelse return returnErrno(call, .BADF);
    if (!old_entry.hasRight(abi.RIGHTS_PATH_RENAME_SOURCE)) return returnErrno(call, .NOTCAPABLE);
    const new_fd = argU32(call, 3);
    const new_entry = self.caps.fdAt(new_fd) orelse return returnErrno(call, .BADF);
    if (!new_entry.hasRight(abi.RIGHTS_PATH_RENAME_TARGET)) return returnErrno(call, .NOTCAPABLE);
    const old_path = resolveGuest(mem, argU32(call, 1), argU32(call, 2)) catch |err| {
        return fail(call, err);
    };
    const new_path = resolveGuest(mem, argU32(call, 4), argU32(call, 5)) catch |err| {
        return fail(call, err);
    };
    doRename(self, io, old_fd, old_path, new_fd, new_path) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn pathSymlink(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const target = mem.read(argU32(call, 0), argU32(call, 1)) catch |err| return fail(call, err);
    const fd = argU32(call, 2);
    const entry = self.caps.fdAt(fd) orelse return returnErrno(call, .BADF);
    if (!entry.hasRight(abi.RIGHTS_PATH_SYMLINK)) return returnErrno(call, .NOTCAPABLE);
    const new_path = resolveGuest(mem, argU32(call, 3), argU32(call, 4)) catch |err| {
        return fail(call, err);
    };
    validateLinkTarget(target) catch |err| return fail(call, err);
    doSymlink(self, io, fd, target, new_path) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn pathUnlinkFile(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const fd = argU32(call, 0);
    const entry = self.caps.fdAt(fd) orelse return returnErrno(call, .BADF);
    if (!entry.hasRight(abi.RIGHTS_PATH_UNLINK_FILE)) return returnErrno(call, .NOTCAPABLE);
    const path = resolveGuest(mem, argU32(call, 1), argU32(call, 2)) catch |err| {
        return fail(call, err);
    };
    doUnlink(self, io, fd, path) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

// ---------------------------------------------------------------------------
// poll and sockets
// ---------------------------------------------------------------------------

fn pollOneoff(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const events = doPoll(
        self,
        io,
        mem,
        argU32(call, 0),
        argU32(call, 1),
        argU32(call, 2),
    ) catch |err| return fail(call, err);
    writeU32(mem, argU32(call, 3), events) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn sockAccept(call: *Call) Trap!void {
    if (call.memory() == null) return returnErrno(call, .FAULT);
    return returnErrno(call, .OPNOTSUPP);
}

fn sockRecv(call: *Call) Trap!void {
    if (call.memory() == null) return returnErrno(call, .FAULT);
    return returnErrno(call, .OPNOTSUPP);
}

fn sockSend(call: *Call) Trap!void {
    if (call.memory() == null) return returnErrno(call, .FAULT);
    return returnErrno(call, .OPNOTSUPP);
}

fn sockShutdown(call: *Call) Trap!void {
    if (call.memory() == null) return returnErrno(call, .FAULT);
    return returnErrno(call, .OPNOTSUPP);
}

// ---------------------------------------------------------------------------
// argument and memory helpers
// ---------------------------------------------------------------------------

fn argU32(call: *Call, index: u32) u32 {
    return @bitCast(call.arg(index).i32);
}

fn argU64(call: *Call, index: u32) u64 {
    return @bitCast(call.arg(index).i64);
}

fn argI64(call: *Call, index: u32) i64 {
    return call.arg(index).i64;
}

fn returnErrno(call: *Call, code: abi.Errno) Trap!void {
    if (call.resultCount() == 0) return;
    const value: i32 = @intCast(@backingInt(code));
    call.setResult(0, .{ .i32 = value });
}

/// Guest memory faults stay traps; every other failure becomes a WASI errno.
fn fail(call: *Call, err: anyerror) Trap!void {
    if (err == error.MemoryOutOfBounds) return error.MemoryOutOfBounds;
    return returnErrno(call, errnoFor(err));
}

fn errnoFor(err: anyerror) abi.Errno {
    return switch (err) {
        error.BadFd => .BADF,
        error.NotCapable => .NOTCAPABLE,
        error.FileNotFound => .NOENT,
        error.AccessDenied, error.PermissionDenied => .ACCES,
        error.IsDir => .ISDIR,
        error.NotDir => .NOTDIR,
        error.PathAlreadyExists => .EXIST,
        error.DirNotEmpty => .NOTEMPTY,
        error.NotLink => .INVAL,
        error.SymLinkLoop => .LOOP,
        error.NameTooLong => .NAMETOOLONG,
        error.BadPathName => .INVAL,
        error.NoSpaceLeft => .NOSPC,
        error.ReadOnlyFileSystem => .ROFS,
        error.DiskQuota => .DQUOT,
        error.CrossDevice => .XDEV,
        error.FileTooBig => .FBIG,
        error.WouldBlock, error.LockViolation => .AGAIN,
        error.Unseekable, error.Streaming => .SPIPE,
        error.UnsupportedOperation, error.OperationUnsupported, error.NonResizable => .OPNOTSUPP,
        error.SystemResources, error.OutOfMemory => .NOMEM,
        error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => .MFILE,
        error.DeviceBusy, error.FileBusy => .BUSY,
        error.NoDevice => .NODEV,
        error.BrokenPipe => .PIPE,
        error.NotOpenForReading, error.NotOpenForWriting => .BADF,
        error.Canceled => .INTR,
        error.Inval => .INVAL,
        error.Overflow => .OVERFLOW,
        error.InputOutput => .IO,
        else => .IO,
    };
}

fn readU32(mem: *Memory, ptr: u32) Trap!u32 {
    return abi.readU32(try mem.read(ptr, 4));
}

fn writeU32(mem: *Memory, ptr: u32, value: u32) Trap!void {
    var buf: [4]u8 = undefined;
    abi.writeU32(&buf, value);
    try mem.write(ptr, &buf);
}

fn writeU64(mem: *Memory, ptr: u32, value: u64) Trap!void {
    var buf: [8]u8 = undefined;
    abi.writeU64(&buf, value);
    try mem.write(ptr, &buf);
}

fn writeFilestat(mem: *Memory, ptr: u32, value: abi.Filestat) Trap!void {
    var buf: [64]u8 = undefined;
    abi.encodeFilestat(&buf, value);
    try mem.write(ptr, &buf);
}

fn mutableBytes(mem: *Memory, ptr: u32, len: u32) error{MemoryOutOfBounds}![]u8 {
    const end: u64 = @as(u64, ptr) + len;
    if (end > mem.bytes.len) return error.MemoryOutOfBounds;
    return mem.bytes[@intCast(ptr)..@intCast(end)];
}

fn checkGuest(mem: *Memory, ptr: u32, len: u64) error{MemoryOutOfBounds}!void {
    const end: u64 = @as(u64, ptr) + len;
    if (end > mem.bytes.len) return error.MemoryOutOfBounds;
}

fn offset32(base: u32, delta: u64) error{MemoryOutOfBounds}!u32 {
    const sum: u64 = @as(u64, base) + delta;
    if (sum > std.math.maxInt(u32)) return error.MemoryOutOfBounds;
    return @intCast(sum);
}

fn iovecBytes(mem: *Memory, table_ptr: u32, index: u32) error{MemoryOutOfBounds}![]const u8 {
    const delta = std.math.mul(u32, index, 8) catch return error.MemoryOutOfBounds;
    const at = std.math.add(u32, table_ptr, delta) catch return error.MemoryOutOfBounds;
    return mem.read(at, 8);
}

fn stringsByteSize(strings: []const []u8) !u32 {
    var total: u32 = 0;
    for (strings) |text| {
        const size = std.math.cast(u32, text.len + 1) orelse return error.Overflow;
        total = try std.math.add(u32, total, size);
    }
    return total;
}

fn writeStrings(
    mem: *Memory,
    ptrs_ptr: u32,
    buf_ptr: u32,
    strings: []const []u8,
) !void {
    var cursor = buf_ptr;
    for (strings, 0..) |text, index| {
        const entry_delta = std.math.mul(u32, @intCast(index), 4) catch return error.Overflow;
        const entry_ptr = try std.math.add(u32, ptrs_ptr, entry_delta);
        try writeU32(mem, entry_ptr, cursor);
        try mem.write(cursor, text);
        const end = try std.math.add(u32, cursor, @intCast(text.len));
        try mem.write(end, &.{0});
        cursor = try std.math.add(u32, end, 1);
    }
}

// ---------------------------------------------------------------------------
// descriptor and path helpers
// ---------------------------------------------------------------------------

const DirHandle = struct {
    dir: Io.Dir,
    ownership: enum { borrowed, owned },

    fn deinit(self: *DirHandle, io: Io) void {
        if (self.ownership == .owned) self.dir.close(io);
        self.* = undefined;
    }
};

const OpenRequest = struct {
    oflags: u16,
    base: u64,
    inheriting: u64,
    fdflags: u16,
    follow: bool,
};

const TimesOptions = struct {
    access: Io.File.SetTimestamp,
    modify: Io.File.SetTimestamp,
};

fn validClock(clock_id: u32) bool {
    return clock_id <= abi.CLOCKID_THREAD_CPUTIME_ID;
}

fn fileOf(entry: *Fd) ?Io.File {
    return switch (entry.kind) {
        .file => |file| file,
        else => null,
    };
}

fn openDirFd(self: *Preview1, io: Io, fd_index: u32) !DirHandle {
    const entry = self.caps.fdAt(fd_index) orelse return error.BadFd;
    return switch (entry.kind) {
        .preopen => |preopen_index| blk: {
            const preopen = self.caps.preopens.items[preopen_index];
            const dir = try Io.Dir.cwd().openDir(io, preopen.path, .{ .iterate = true });
            break :blk .{ .dir = dir, .ownership = .owned };
        },
        .dir => |dir| .{ .dir = dir, .ownership = .borrowed },
        .file, .stdio => return error.NotDir,
    };
}

/// Resolves a guest path relative to a preopen directory, rejecting absolute
/// paths, `..` components, and embedded NUL bytes.
fn resolveGuest(mem: *Memory, ptr: u32, len: u32) ![]const u8 {
    const raw = try mem.read(ptr, len);
    if (raw.len == 0) return error.FileNotFound;
    if (raw[0] == '/' or raw[0] == '\\') return error.NotCapable;
    var parts = std.mem.splitScalar(u8, raw, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.NotCapable;
        if (std.mem.findScalar(u8, part, 0) != null) return error.BadPathName;
    }
    return raw;
}

fn validateLinkTarget(target: []const u8) !void {
    if (target.len == 0) return error.Inval;
    if (target[0] == '/' or target[0] == '\\') return error.NotCapable;
    var parts = std.mem.splitScalar(u8, target, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.NotCapable;
        if (std.mem.findScalar(u8, part, 0) != null) return error.BadPathName;
    }
}

fn allocateTo(file: Io.File, io: Io, end: u64) !void {
    const size = try file.length(io);
    if (end > size) try file.setLength(io, end);
}

fn preadInto(
    mem: *Memory,
    file: Io.File,
    io: Io,
    iovs_ptr: u32,
    count: u32,
    start: u64,
) !u64 {
    var total: u64 = 0;
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const vec = abi.decodeIovec(try iovecBytes(mem, iovs_ptr, index));
        if (vec.len == 0) continue;
        const dest = try mutableBytes(mem, vec.ptr, vec.len);
        const offset = std.math.add(u64, start, total) catch return error.Inval;
        const n = try file.readPositional(io, &.{dest}, offset);
        total += n;
        if (n < dest.len) break;
    }
    return total;
}

fn readStreamInto(
    mem: *Memory,
    file: Io.File,
    io: Io,
    iovs_ptr: u32,
    count: u32,
) !u64 {
    var total: u64 = 0;
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const vec = abi.decodeIovec(try iovecBytes(mem, iovs_ptr, index));
        if (vec.len == 0) continue;
        const dest = try mutableBytes(mem, vec.ptr, vec.len);
        const n = file.readStreaming(io, &.{dest}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        total += n;
        if (n < dest.len) break;
    }
    return total;
}

fn pwriteFrom(
    mem: *Memory,
    file: Io.File,
    io: Io,
    iovs_ptr: u32,
    count: u32,
    start: u64,
) !u64 {
    var total: u64 = 0;
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const vec = abi.decodeCiovec(try iovecBytes(mem, iovs_ptr, index));
        if (vec.len == 0) continue;
        const bytes = try mem.read(vec.ptr, vec.len);
        var written: usize = 0;
        while (written < bytes.len) {
            const offset = std.math.add(u64, start, total) catch return error.FileTooBig;
            const n = try file.writePositional(io, &.{bytes[written..]}, offset);
            if (n == 0) return error.InputOutput;
            written += n;
            total += n;
        }
    }
    return total;
}

fn writeStreamFrom(
    mem: *Memory,
    file: Io.File,
    io: Io,
    iovs_ptr: u32,
    count: u32,
) !u64 {
    var total: u64 = 0;
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const vec = abi.decodeCiovec(try iovecBytes(mem, iovs_ptr, index));
        if (vec.len == 0) continue;
        const bytes = try mem.read(vec.ptr, vec.len);
        var written: usize = 0;
        while (written < bytes.len) {
            const n = try file.writeStreaming(io, &.{}, &.{bytes[written..]}, 1);
            if (n == 0) return error.InputOutput;
            written += n;
            total += n;
        }
    }
    return total;
}

fn doFdRead(entry: *Fd, mem: *Memory, io: Io, iovs_ptr: u32, count: u32) !u64 {
    return switch (entry.kind) {
        .file => |file| blk: {
            const total = try preadInto(mem, file, io, iovs_ptr, count, entry.offset);
            entry.offset += total;
            break :blk total;
        },
        .stdio => |which| switch (which) {
            .stdin => readStreamInto(mem, Io.File.stdin(), io, iovs_ptr, count),
            else => error.BadFd,
        },
        .dir, .preopen => error.IsDir,
    };
}

fn doFdWrite(entry: *Fd, mem: *Memory, io: Io, iovs_ptr: u32, count: u32) !u64 {
    return switch (entry.kind) {
        .file => |file| blk: {
            const base = if (entry.flags & abi.FDFLAGS_APPEND != 0)
                try file.length(io)
            else
                entry.offset;
            const total = try pwriteFrom(mem, file, io, iovs_ptr, count, base);
            entry.offset = base + total;
            break :blk total;
        },
        .stdio => |which| switch (which) {
            .stdout => writeStreamFrom(mem, Io.File.stdout(), io, iovs_ptr, count),
            .stderr => writeStreamFrom(mem, Io.File.stderr(), io, iovs_ptr, count),
            .stdin => error.BadFd,
        },
        .dir, .preopen => error.IsDir,
    };
}

fn doSeek(entry: *Fd, io: Io, offset: i64, whence: u32) !u64 {
    const file = switch (entry.kind) {
        .file => |file| file,
        else => return error.Unseekable,
    };
    const base: i128 = switch (whence) {
        abi.WHENCE_SET => 0,
        abi.WHENCE_CUR => entry.offset,
        abi.WHENCE_END => try file.length(io),
        else => return error.Inval,
    };
    const next = base + offset;
    if (next < 0 or next > std.math.maxInt(u64)) return error.Inval;
    entry.offset = @intCast(next);
    return entry.offset;
}

fn doReaddir(
    self: *Preview1,
    io: Io,
    mem: *Memory,
    fd: u32,
    buf_ptr: u32,
    buf_len: u32,
    cookie: u64,
) !u32 {
    const entry = self.caps.fdAt(fd) orelse return error.BadFd;
    if (!entry.hasRight(abi.RIGHTS_FD_READDIR)) return error.NotCapable;
    var handle = try openDirFd(self, io, fd);
    defer handle.deinit(io);
    const dest = try mutableBytes(mem, buf_ptr, buf_len);
    var used: usize = 0;
    var index: u64 = 0;
    var iter = handle.dir.iterate();
    while (try iter.next(io)) |item| : (index += 1) {
        if (index < cookie) continue;
        if (used + 24 > dest.len) break;
        const name = item.name;
        const entry_bytes = dest[used..][0..24];
        abi.encodeDirent(entry_bytes, .{
            .next = index + 1,
            .ino = @intCast(item.inode),
            .namlen = std.math.cast(u32, name.len) orelse return error.Overflow,
            .filetype = filetypeOfKind(item.kind),
        });
        used += 24;
        const room = @min(name.len, dest.len - used);
        @memcpy(dest[used..][0..room], name[0..room]);
        used += room;
        if (room < name.len) break;
    }
    return std.math.cast(u32, used) orelse return error.Overflow;
}

fn filetypeOfKind(kind: Io.File.Kind) u8 {
    return switch (kind) {
        .block_device => abi.FILETYPE_BLOCK_DEVICE,
        .character_device => abi.FILETYPE_CHARACTER_DEVICE,
        .directory => abi.FILETYPE_DIRECTORY,
        .file => abi.FILETYPE_REGULAR_FILE,
        .sym_link => abi.FILETYPE_SYMBOLIC_LINK,
        .unix_domain_socket => abi.FILETYPE_SOCKET_STREAM,
        .named_pipe, .whiteout, .door, .event_port, .unknown => abi.FILETYPE_UNKNOWN,
    };
}

fn statForFd(self: *Preview1, io: Io, fd: u32) !abi.Filestat {
    const entry = self.caps.fdAt(fd) orelse return error.BadFd;
    return switch (entry.kind) {
        .file => |file| filestatFromStat(try file.stat(io), abi.FILETYPE_REGULAR_FILE),
        .dir => |dir| filestatFromStat(try dir.stat(io), abi.FILETYPE_DIRECTORY),
        .preopen => blk: {
            var handle = try openDirFd(self, io, fd);
            defer handle.deinit(io);
            break :blk filestatFromStat(try handle.dir.stat(io), abi.FILETYPE_DIRECTORY);
        },
        .stdio => .{
            .dev = 0,
            .ino = 0,
            .filetype = abi.FILETYPE_CHARACTER_DEVICE,
            .nlink = 1,
            .size = 0,
            .atim = 0,
            .mtim = 0,
            .ctim = 0,
        },
    };
}

fn filestatFromStat(stat: Io.File.Stat, filetype: u8) abi.Filestat {
    return .{
        .dev = 0,
        .ino = @intCast(stat.inode),
        .filetype = filetype,
        .nlink = @intCast(stat.nlink),
        .size = stat.size,
        .atim = timestampToU64(stat.atime),
        .mtim = timestampToU64(stat.mtime),
        .ctim = timestampToU64(stat.ctime),
    };
}

fn timestampToU64(stamp: ?Io.Timestamp) u64 {
    const value = stamp orelse return 0;
    if (value.nanoseconds <= 0) return 0;
    return std.math.cast(u64, value.nanoseconds) orelse std.math.maxInt(u64);
}

fn timesFromFlags(atim: u64, mtim: u64, flags: u16) !TimesOptions {
    return .{
        .access = try setTimeValue(
            atim,
            flags & abi.FSTFLAGS_ATIM != 0,
            flags & abi.FSTFLAGS_ATIM_NOW != 0,
        ),
        .modify = try setTimeValue(
            mtim,
            flags & abi.FSTFLAGS_MTIM != 0,
            flags & abi.FSTFLAGS_MTIM_NOW != 0,
        ),
    };
}

fn setTimeValue(raw: u64, explicit: bool, now: bool) !Io.File.SetTimestamp {
    if (explicit and now) return error.Inval;
    if (explicit) return .{ .new = .{ .nanoseconds = @intCast(raw) } };
    if (now) return .now;
    return .unchanged;
}

fn setPreopenTimes(self: *Preview1, io: Io, fd: u32, times: TimesOptions) !void {
    var handle = try openDirFd(self, io, fd);
    defer handle.deinit(io);
    try handle.dir.setTimestamps(io, ".", .{
        .follow_symlinks = true,
        .access_timestamp = times.access,
        .modify_timestamp = times.modify,
    });
}

fn openEntry(
    self: *Preview1,
    io: Io,
    dir_fd: u32,
    dir_entry: *Fd,
    path: []const u8,
    request: OpenRequest,
) !Fd {
    const wants_read = request.base & abi.RIGHTS_FD_READ != 0;
    const wants_write = request.base & abi.RIGHTS_FD_WRITE != 0 or
        request.oflags & (abi.OFLAGS_CREAT | abi.OFLAGS_TRUNC) != 0;
    if (wants_read and dir_entry.inheriting & abi.RIGHTS_FD_READ == 0) return error.NotCapable;
    if (wants_write and dir_entry.inheriting & abi.RIGHTS_FD_WRITE == 0) return error.NotCapable;
    const rights = request.base & dir_entry.inheriting;
    const inheriting = request.inheriting & dir_entry.inheriting;
    const flags = request.fdflags & (abi.FDFLAGS_APPEND | abi.FDFLAGS_DSYNC |
        abi.FDFLAGS_NONBLOCK | abi.FDFLAGS_RSYNC | abi.FDFLAGS_SYNC);
    var handle = try openDirFd(self, io, dir_fd);
    defer handle.deinit(io);
    if (request.oflags & abi.OFLAGS_DIRECTORY != 0) {
        const dir_options: Io.Dir.OpenOptions = .{
            .iterate = true,
            .follow_symlinks = request.follow,
        };
        const dir = try handle.dir.openDir(io, path, dir_options);
        return .{
            .kind = .{ .dir = dir },
            .flags = flags,
            .rights = rights,
            .inheriting = inheriting,
        };
    }
    const file = try openFileWithin(handle.dir, io, path, wants_read, wants_write, request);
    const stat = file.stat(io) catch |err| {
        file.close(io);
        return err;
    };
    if (stat.kind == .directory) {
        file.close(io);
        const dir = try handle.dir.openDir(
            io,
            path,
            .{ .iterate = true, .follow_symlinks = request.follow },
        );
        return .{
            .kind = .{ .dir = dir },
            .flags = flags,
            .rights = rights,
            .inheriting = inheriting,
        };
    }
    return .{
        .kind = .{ .file = file },
        .flags = flags,
        .rights = rights,
        .inheriting = inheriting,
    };
}

fn openFileWithin(
    dir: Io.Dir,
    io: Io,
    path: []const u8,
    wants_read: bool,
    wants_write: bool,
    request: OpenRequest,
) !Io.File {
    const creat = request.oflags & abi.OFLAGS_CREAT != 0;
    if (creat) {
        return dir.createFile(io, path, .{
            .read = wants_read,
            .truncate = request.oflags & abi.OFLAGS_TRUNC != 0,
            .exclusive = request.oflags & abi.OFLAGS_EXCL != 0,
        });
    }
    const mode: Io.Dir.OpenFileOptions.Mode = if (wants_read and wants_write)
        .read_write
    else if (wants_write)
        .write_only
    else
        .read_only;
    const file = try dir.openFile(io, path, .{
        .mode = mode,
        .allow_directory = true,
        .follow_symlinks = request.follow,
    });
    if (request.oflags & abi.OFLAGS_TRUNC != 0 and wants_write) try file.setLength(io, 0);
    return file;
}

fn doMkdir(self: *Preview1, io: Io, fd: u32, path: []const u8) !void {
    var handle = try openDirFd(self, io, fd);
    defer handle.deinit(io);
    try handle.dir.createDir(io, path, .default_dir);
}

fn doPathStat(self: *Preview1, io: Io, fd: u32, path: []const u8, flags: u32) !abi.Filestat {
    var handle = try openDirFd(self, io, fd);
    defer handle.deinit(io);
    const stat = try handle.dir.statFile(io, path, .{
        .follow_symlinks = flags & abi.LOOKUPFLAGS_SYMLINK_FOLLOW != 0,
    });
    return filestatFromStat(stat, filetypeOfKind(stat.kind));
}

fn doPathSetTimes(
    self: *Preview1,
    io: Io,
    fd: u32,
    path: []const u8,
    flags: u32,
    times: TimesOptions,
) !void {
    var handle = try openDirFd(self, io, fd);
    defer handle.deinit(io);
    try handle.dir.setTimestamps(io, path, .{
        .follow_symlinks = flags & abi.LOOKUPFLAGS_SYMLINK_FOLLOW != 0,
        .access_timestamp = times.access,
        .modify_timestamp = times.modify,
    });
}

fn doLink(
    self: *Preview1,
    io: Io,
    old_fd: u32,
    old_path: []const u8,
    new_fd: u32,
    new_path: []const u8,
    old_flags: u32,
) !void {
    var old_handle = try openDirFd(self, io, old_fd);
    defer old_handle.deinit(io);
    var new_handle = try openDirFd(self, io, new_fd);
    defer new_handle.deinit(io);
    try old_handle.dir.hardLink(old_path, new_handle.dir, new_path, io, .{
        .follow_symlinks = old_flags & abi.LOOKUPFLAGS_SYMLINK_FOLLOW != 0,
    });
}

fn doReadlink(
    self: *Preview1,
    io: Io,
    fd: u32,
    path: []const u8,
    mem: *Memory,
    buf_ptr: u32,
    buf_len: u32,
) !u32 {
    const dest = try mutableBytes(mem, buf_ptr, buf_len);
    var handle = try openDirFd(self, io, fd);
    defer handle.deinit(io);
    const n = try handle.dir.readLink(io, path, dest);
    return std.math.cast(u32, n) orelse return error.Overflow;
}

fn doDeleteDir(self: *Preview1, io: Io, fd: u32, path: []const u8) !void {
    var handle = try openDirFd(self, io, fd);
    defer handle.deinit(io);
    try handle.dir.deleteDir(io, path);
}

fn doUnlink(self: *Preview1, io: Io, fd: u32, path: []const u8) !void {
    var handle = try openDirFd(self, io, fd);
    defer handle.deinit(io);
    try handle.dir.deleteFile(io, path);
}

fn doRename(
    self: *Preview1,
    io: Io,
    old_fd: u32,
    old_path: []const u8,
    new_fd: u32,
    new_path: []const u8,
) !void {
    var old_handle = try openDirFd(self, io, old_fd);
    defer old_handle.deinit(io);
    var new_handle = try openDirFd(self, io, new_fd);
    defer new_handle.deinit(io);
    try old_handle.dir.rename(old_path, new_handle.dir, new_path, io);
}

fn doSymlink(
    self: *Preview1,
    io: Io,
    fd: u32,
    target: []const u8,
    new_path: []const u8,
) !void {
    var handle = try openDirFd(self, io, fd);
    defer handle.deinit(io);
    try handle.dir.symLink(io, target, new_path, .{});
}

fn doPoll(
    self: *Preview1,
    io: Io,
    mem: *Memory,
    in_ptr: u32,
    out_ptr: u32,
    count: u32,
) !u32 {
    if (count == 0) return error.Inval;
    try checkGuest(mem, in_ptr, @as(u64, count) * 48);
    try checkGuest(mem, out_ptr, @as(u64, count) * 32);
    var wait_ns: u64 = 0;
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const sub = try readSubscription(mem, in_ptr, index);
        if (sub.tag != abi.EVENTTYPE_CLOCK) continue;
        const remaining = clockWait(self, sub.u.clock) orelse return error.Inval;
        wait_ns = @max(wait_ns, remaining);
    }
    if (wait_ns > 0) {
        const duration: Io.Duration = .{ .nanoseconds = @intCast(wait_ns) };
        try io.sleep(duration, .awake);
    }
    index = 0;
    while (index < count) : (index += 1) {
        const sub = try readSubscription(mem, in_ptr, index);
        var buf: [32]u8 = undefined;
        abi.encodeEvent(&buf, pollEvent(sub));
        try mem.write(try offset32(out_ptr, @as(u64, index) * 32), &buf);
    }
    return count;
}

fn readSubscription(mem: *Memory, in_ptr: u32, index: u32) !abi.Subscription {
    const at = try offset32(in_ptr, @as(u64, index) * 48);
    return abi.decodeSubscription(try mem.read(at, 48));
}

fn clockWait(self: *Preview1, clock: abi.SubscriptionClock) ?u64 {
    if (!validClock(clock.id)) return null;
    if (clock.flags & abi.SUBSCRIPTION_CLOCK_ABSTIME == 0) return clock.timeout;
    const now = self.caps.clockNow(clock.id);
    return if (clock.timeout <= now) 0 else clock.timeout - now;
}

fn pollEvent(sub: abi.Subscription) abi.Event {
    const errno_value: u16 = switch (sub.tag) {
        abi.EVENTTYPE_CLOCK => 0,
        abi.EVENTTYPE_FD_READ, abi.EVENTTYPE_FD_WRITE => abi.ERRNO_NOTSUP,
        else => @backingInt(abi.Errno.INVAL),
    };
    return .{
        .userdata = sub.userdata,
        .@"error" = errno_value,
        .type = sub.tag,
        .fd_readwrite = .{ .nbytes = 0, .flags = 0 },
    };
}
// ---------------------------------------------------------------------------
// tests
// ---------------------------------------------------------------------------

const invocation_capacity = 9;

fn findImport(table: Imports, name: []const u8) ?*const Import {
    for (table) |*entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

fn findSig(name: []const u8) ?abi.FuncSig {
    for (abi.funcs) |sig| {
        if (std.mem.eql(u8, sig.name, name)) return sig;
    }
    return null;
}

/// Builds a typed call from raw 64-bit argument slots and returns the errno.
fn invoke(
    table: Imports,
    name: []const u8,
    raw_args: []const u64,
    memory: *Memory,
    context: *anyopaque,
) !i32 {
    const sig = findSig(name) orelse return error.MissingImport;
    const entry = findImport(table, name) orelse return error.MissingImport;
    if (sig.results.len != 1) return error.NotErrnoFunction;
    if (raw_args.len != sig.params.len) return error.ArgumentCountMismatch;

    var params: [invocation_capacity]wasm.Valtype = undefined;
    var arg_values: [invocation_capacity]wasm.Value = undefined;
    for (sig.params, 0..) |param, index| {
        const raw = raw_args[index];
        switch (param) {
            .i32 => {
                params[index] = .i32;
                arg_values[index] = .{ .i32 = @bitCast(@as(u32, @truncate(raw))) };
            },
            .i64 => {
                params[index] = .i64;
                arg_values[index] = .{ .i64 = @bitCast(raw) };
            },
        }
    }
    const result_types = [_]wasm.Valtype{.i32};
    const func_type: wasm.FuncType = .{
        .params = params[0..sig.params.len],
        .results = &result_types,
    };
    var call: Call = .init(&func_type, arg_values[0..sig.params.len], memory, context, null);
    try entry.func.?(&call);
    const produced = call.results()[0];
    if (produced.valtype() != .i32) return error.WrongResultType;
    return produced.i32;
}

fn expectErrno(actual: i32, expected: abi.Errno) !void {
    try testing.expectEqual(@as(i32, @intCast(@backingInt(expected))), actual);
}

test "import table exposes all 45 preview1 functions" {
    var caps: Capabilities = try .init(testing.allocator);
    defer caps.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    try testing.expectEqual(@as(usize, 45), table.len);
    try testing.expectEqual(@as(usize, func_count), abi.funcs.len);
    for (table, 0..) |entry, index| {
        try testing.expectEqualStrings(module_name, entry.module);
        try testing.expectEqualStrings(abi.funcs[index].name, entry.name);
        try testing.expect(entry.func != null);
        try testing.expect(entry.context != null);
        try testing.expectEqual(@as(*anyopaque, @ptrCast(&preview)), entry.context.?);
        try testing.expect(entry.global == null);
        try testing.expect(entry.memory == null);
        try testing.expect(entry.table == null);
    }
    try testing.expect(findImport(table, "proc_exit") != null);
    try testing.expect(findImport(table, "sock_shutdown") != null);
    try testing.expect(findImport(table, "missing") == null);
}

test "args_sizes_get and args_get round trip through guest memory" {
    var caps: Capabilities = try .init(testing.allocator);
    defer caps.deinit();
    try caps.setArgs(&.{ "prog", "arg" });
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    const size_args = [_]u64{ 0, 4 };
    try expectErrno(
        try invoke(table, "args_sizes_get", &size_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    try testing.expectEqual(@as(u32, 2), abi.readU32(try memory.read(0, 4)));
    try testing.expectEqual(@as(u32, 9), abi.readU32(try memory.read(4, 4)));

    const get_args = [_]u64{ 16, 64 };
    try expectErrno(
        try invoke(table, "args_get", &get_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    const first = abi.readU32(try memory.read(16, 4));
    const second = abi.readU32(try memory.read(20, 4));
    try testing.expectEqual(@as(u32, 64), first);
    try testing.expectEqual(@as(u32, 69), second);
    try testing.expectEqualStrings("prog", try memory.read(first, 4));
    try testing.expectEqual(@as(u8, 0), (try memory.read(first + 4, 1))[0]);
    try testing.expectEqualStrings("arg", try memory.read(second, 3));
    try testing.expectEqual(@as(u8, 0), (try memory.read(second + 3, 1))[0]);
}

test "environ_sizes_get and environ_get expose setEnv strings" {
    var caps: Capabilities = try .init(testing.allocator);
    defer caps.deinit();
    try caps.setEnv(&.{ "A=1", "BB=22" });
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    const size_args = [_]u64{ 0, 4 };
    try expectErrno(
        try invoke(table, "environ_sizes_get", &size_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    try testing.expectEqual(@as(u32, 2), abi.readU32(try memory.read(0, 4)));
    try testing.expectEqual(@as(u32, 10), abi.readU32(try memory.read(4, 4)));

    const get_args = [_]u64{ 16, 48 };
    try expectErrno(
        try invoke(table, "environ_get", &get_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    try testing.expectEqualStrings("A=1", try memory.read(48, 3));
    try testing.expectEqualStrings("BB=22", try memory.read(52, 5));
}

test "clock_time_get and clock_res_get write guest memory" {
    var caps: Capabilities = try .init(testing.allocator);
    defer caps.deinit();
    caps.setClock(777);
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    const time_args = [_]u64{ abi.CLOCKID_MONOTONIC, 0, 8 };
    try expectErrno(
        try invoke(table, "clock_time_get", &time_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    try testing.expectEqual(@as(u64, 777), abi.readU64(try memory.read(8, 8)));

    const res_args = [_]u64{ abi.CLOCKID_REALTIME, 16 };
    try expectErrno(
        try invoke(table, "clock_res_get", &res_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    try testing.expectEqual(@as(u64, 1), abi.readU64(try memory.read(16, 8)));

    const bad_args = [_]u64{ 9, 0, 24 };
    try expectErrno(
        try invoke(table, "clock_time_get", &bad_args, &memory, @ptrCast(&preview)),
        .INVAL,
    );
    try testing.expectEqual(@as(u64, 0), abi.readU64(try memory.read(24, 8)));
}

test "random_get fills guest memory deterministically" {
    var caps: Capabilities = try .init(testing.allocator);
    defer caps.deinit();
    caps.setRandomSeed(7);
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    const first_args = [_]u64{ 0, 16 };
    try expectErrno(
        try invoke(table, "random_get", &first_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    var first: [16]u8 = undefined;
    @memcpy(&first, try memory.read(0, 16));

    const next_args = [_]u64{ 16, 16 };
    try expectErrno(
        try invoke(table, "random_get", &next_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    try testing.expect(!std.mem.eql(u8, &first, try memory.read(16, 16)));

    var replay_caps: Capabilities = try .init(testing.allocator);
    defer replay_caps.deinit();
    replay_caps.setRandomSeed(7);
    var replay_memory: Memory = try .init(testing.allocator, 1, 1);
    defer replay_memory.deinit();
    var replay_preview: Preview1 = .init(&replay_caps);
    const replay_table = replay_preview.imports();
    const replay_code = try invoke(
        replay_table,
        "random_get",
        &first_args,
        &replay_memory,
        @ptrCast(&replay_preview),
    );
    try expectErrno(replay_code, .SUCCESS);
    try testing.expectEqualSlices(u8, &first, try replay_memory.read(0, 16));
}

test "host io operations return NOSYS without a bound io" {
    var caps: Capabilities = try .init(testing.allocator);
    defer caps.deinit();
    try caps.addPreopen("work", .{ .read = true });
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    const read_args = [_]u64{ 0, 0, 0, 0 };
    try expectErrno(
        try invoke(table, "fd_read", &read_args, &memory, @ptrCast(&preview)),
        .NOSYS,
    );

    const open_args = [_]u64{ 3, 0, 0, 0, 0, 0, 0, 0, 0 };
    try expectErrno(
        try invoke(table, "path_open", &open_args, &memory, @ptrCast(&preview)),
        .NOSYS,
    );

    const poll_args = [_]u64{ 0, 0, 1, 0 };
    try expectErrno(
        try invoke(table, "poll_oneoff", &poll_args, &memory, @ptrCast(&preview)),
        .NOSYS,
    );

    const close_args = [_]u64{0};
    try expectErrno(
        try invoke(table, "fd_close", &close_args, &memory, @ptrCast(&preview)),
        .NOSYS,
    );
}

test "prestat works without io and reports preopen directories" {
    var caps: Capabilities = try .init(testing.allocator);
    defer caps.deinit();
    try caps.addPreopen("work", .{ .read = true });
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    const get_args = [_]u64{ 3, 0 };
    try expectErrno(
        try invoke(table, "fd_prestat_get", &get_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    const prestat = abi.decodePrestat(try memory.read(0, 8));
    try testing.expectEqual(@as(u8, abi.PREOPENTYPE_DIR), prestat.tag);
    try testing.expectEqual(@as(u32, 4), prestat.name_len);

    const name_args = [_]u64{ 3, 16, 4 };
    try expectErrno(
        try invoke(table, "fd_prestat_dir_name", &name_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    try testing.expectEqualStrings("work", try memory.read(16, 4));

    const short_args = [_]u64{ 3, 16, 2 };
    try expectErrno(
        try invoke(table, "fd_prestat_dir_name", &short_args, &memory, @ptrCast(&preview)),
        .NAMETOOLONG,
    );

    const stdio_args = [_]u64{ 0, 0 };
    try expectErrno(
        try invoke(table, "fd_prestat_get", &stdio_args, &memory, @ptrCast(&preview)),
        .BADF,
    );
}

test "proc_exit sets the exit code and sched_yield succeeds" {
    var caps: Capabilities = try .init(testing.allocator);
    defer caps.deinit();
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    const yield_args: [0]u64 = .{};
    try expectErrno(
        try invoke(table, "sched_yield", &yield_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );

    var exit_code: ?u32 = null;
    const exit_params = [_]wasm.Valtype{.i32};
    const no_results: [0]wasm.Valtype = .{};
    const exit_type: wasm.FuncType = .{ .params = &exit_params, .results = &no_results };
    const exit_values = [_]wasm.Value{.{ .i32 = 7 }};
    var call: Call = .init(&exit_type, &exit_values, &memory, @ptrCast(&preview), &exit_code);
    const exit_entry = findImport(table, "proc_exit").?;
    try exit_entry.func.?(&call);
    try testing.expectEqual(@as(?u32, 7), exit_code);
}

test "fd_fdstat_get reports stdio rights when io is bound" {
    var caps: Capabilities = try .initIo(testing.allocator, testing.io);
    defer caps.deinit();
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    const args = [_]u64{ 0, 0 };
    try expectErrno(
        try invoke(table, "fd_fdstat_get", &args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    const stat = abi.decodeFdstat(try memory.read(0, 24));
    try testing.expectEqual(abi.FILETYPE_CHARACTER_DEVICE, stat.filetype);
    try testing.expect((stat.rights_base & abi.RIGHTS_FD_READ) != 0);
    try testing.expect((stat.rights_base & abi.RIGHTS_FD_WRITE) == 0);

    const missing_args = [_]u64{ 42, 0 };
    try expectErrno(
        try invoke(table, "fd_fdstat_get", &missing_args, &memory, @ptrCast(&preview)),
        .BADF,
    );
}

test "sock functions return OPNOTSUPP" {
    var caps: Capabilities = try .init(testing.allocator);
    defer caps.deinit();
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();
    const args = [_]u64{ 0, 0 };
    try expectErrno(
        try invoke(table, "sock_shutdown", &args, &memory, @ptrCast(&preview)),
        .OPNOTSUPP,
    );
}

test "out of bounds guest pointers trap instead of returning errno" {
    var caps: Capabilities = try .init(testing.allocator);
    defer caps.deinit();
    try caps.setArgs(&.{"prog"});
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();
    const args = [_]u64{ 0x1_0000, 0 };
    try testing.expectError(
        error.MemoryOutOfBounds,
        invoke(table, "args_sizes_get", &args, &memory, @ptrCast(&preview)),
    );
}

test "call without memory returns FAULT" {
    var caps: Capabilities = try .init(testing.allocator);
    defer caps.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();
    const params = [_]wasm.Valtype{ .i32, .i32 };
    const results = [_]wasm.Valtype{.i32};
    const func_type: wasm.FuncType = .{ .params = &params, .results = &results };
    const values = [_]wasm.Value{ .{ .i32 = 0 }, .{ .i32 = 0 } };
    var call: Call = .init(&func_type, &values, null, @ptrCast(&preview), null);
    const entry = findImport(table, "args_sizes_get").?;
    try entry.func.?(&call);
    try expectErrno(call.results()[0].i32, .FAULT);
}

test "resolveGuest rejects escapes and absolute paths" {
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    try memory.write(0, "a/b.txt");
    try memory.write(16, "/etc/passwd");
    try memory.write(48, "../escape");
    try memory.write(80, "a/../b");
    try memory.write(112, "a\x00b");

    try testing.expectEqualStrings("a/b.txt", try resolveGuest(&memory, 0, 7));
    try testing.expectError(error.NotCapable, resolveGuest(&memory, 16, 11));
    try testing.expectError(error.NotCapable, resolveGuest(&memory, 48, 9));
    try testing.expectError(error.NotCapable, resolveGuest(&memory, 80, 6));
    try testing.expectError(error.BadPathName, resolveGuest(&memory, 112, 3));
    try testing.expectError(error.FileNotFound, resolveGuest(&memory, 0, 0));
}

test "path_open writes and reads through a preopen" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    const preopen_path = try std.mem.print(&path_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    var caps: Capabilities = try .initIo(testing.allocator, testing.io);
    defer caps.deinit();
    try caps.addPreopen(preopen_path, .{ .read = true, .write = true });
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    try memory.write(0, "hello.txt");
    const open_args = [_]u64{
        3,
        abi.LOOKUPFLAGS_SYMLINK_FOLLOW,
        0,
        9,
        abi.OFLAGS_CREAT,
        abi.RIGHTS_FD_READ | abi.RIGHTS_FD_WRITE | abi.RIGHTS_FD_SEEK |
            abi.RIGHTS_FD_TELL | abi.RIGHTS_FD_FILESTAT_GET,
        0,
        0,
        32,
    };
    try expectErrno(
        try invoke(table, "path_open", &open_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    const fd = abi.readU32(try memory.read(32, 4));
    try testing.expectEqual(@as(u32, 4), fd);

    try memory.write(48, "hi");
    var iov_buf: [8]u8 = undefined;
    abi.encodeIovec(&iov_buf, .{ .ptr = 48, .len = 2 });
    try memory.write(16, &iov_buf);
    const write_args = [_]u64{ fd, 16, 1, 24 };
    try expectErrno(
        try invoke(table, "fd_write", &write_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    try testing.expectEqual(@as(u32, 2), abi.readU32(try memory.read(24, 4)));

    const seek_args = [_]u64{ fd, 0, abi.WHENCE_SET, 40 };
    try expectErrno(
        try invoke(table, "fd_seek", &seek_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    try testing.expectEqual(@as(u64, 0), abi.readU64(try memory.read(40, 8)));

    abi.encodeIovec(&iov_buf, .{ .ptr = 96, .len = 2 });
    try memory.write(16, &iov_buf);
    const read_args = [_]u64{ fd, 16, 1, 24 };
    try expectErrno(
        try invoke(table, "fd_read", &read_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    try testing.expectEqual(@as(u32, 2), abi.readU32(try memory.read(24, 4)));
    try testing.expectEqualStrings("hi", try memory.read(96, 2));

    const stat_args = [_]u64{ fd, 112 };
    try expectErrno(
        try invoke(table, "fd_filestat_get", &stat_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    const stat = abi.decodeFilestat(try memory.read(112, 64));
    try testing.expectEqual(@as(u64, 2), stat.size);
    try testing.expectEqual(abi.FILETYPE_REGULAR_FILE, stat.filetype);

    const tell_args = [_]u64{ fd, 40 };
    try expectErrno(
        try invoke(table, "fd_tell", &tell_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    try testing.expectEqual(@as(u64, 2), abi.readU64(try memory.read(40, 8)));

    const close_args = [_]u64{fd};
    try expectErrno(
        try invoke(table, "fd_close", &close_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    try expectErrno(
        try invoke(table, "fd_close", &close_args, &memory, @ptrCast(&preview)),
        .BADF,
    );
}
