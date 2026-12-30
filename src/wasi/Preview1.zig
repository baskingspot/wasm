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
const Allocator = std.mem.Allocator;
const testing = std.testing;
const builtin = @import("builtin");

const wasm = @import("wasm");
const Call = wasm.Call;
const FuncType = wasm.FuncType;
const Import = wasm.Import;
const HostFn = Import.HostFn;
const Imports = wasm.Imports;
const Memory = wasm.Memory;
const Trap = wasm.Trap;
const Valtype = wasm.Valtype;

const abi = @import("abi.zig");
const Capabilities = @import("Capabilities.zig");
const Fd = @import("Fd.zig");

const Preview1 = @This();
const func_count = 45;
const module_name = "wasi_snapshot_preview1";
const max_symlink_depth = 40;
const valid_fdflags: u16 = abi.FDFLAGS_APPEND | abi.FDFLAGS_DSYNC |
    abi.FDFLAGS_NONBLOCK | abi.FDFLAGS_RSYNC | abi.FDFLAGS_SYNC;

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

fn valtypesOf(comptime vals: []const abi.Val) []const Valtype {
    comptime {
        var out: [vals.len]Valtype = undefined;
        for (vals, 0..) |val, i| {
            out[i] = switch (val) {
                .i32 => .i32,
                .i64 => .i64,
            };
        }
        const final = out;
        return &final;
    }
}

const func_types: [func_count]FuncType = blk: {
    var table: [func_count]FuncType = undefined;
    for (abi.funcs, 0..) |sig, i| {
        table[i] = .{
            .params = valtypesOf(sig.params),
            .results = valtypesOf(sig.results),
        };
    }
    break :blk table;
};

fn checkedHandler(comptime index: usize, comptime handler: HostFn) HostFn {
    return struct {
        fn entry(view: *Call) Trap!void {
            if (!view.func_type.eql(func_types[index])) return error.HostTrap;
            return handler(view);
        }
    }.entry;
}

pub fn init(caps: *Capabilities) Preview1 {
    comptime assert(abi.funcs.len == func_count);
    comptime assert(impls.len == func_count);
    var self: Preview1 = .{ .caps = caps, .imports_table = undefined };
    inline for (impls, 0..) |func, index| {
        self.imports_table[index] = .{
            .module = module_name,
            .name = abi.funcs[index].name,
            .func = checkedHandler(index, func),
            .func_type = func_types[index],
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
    switch (entry.kind) {
        .stdio => return returnErrno(call, .SPIPE),
        else => {},
    }
    if (!entry.hasRight(abi.RIGHTS_FD_SEEK)) return returnErrno(call, .NOTCAPABLE);
    const file = switch (entry.kind) {
        .file => |f| f,
        .dir, .preopen => return returnErrno(call, .ISDIR),
        .stdio => unreachable,
    };
    const total = preadInto(
        mem,
        file,
        io,
        argU32(call, 1),
        argU32(call, 2),
        std.math.maxInt(u32),
        argU64(call, 3),
    ) catch |err| {
        return fail(call, err);
    };
    writeU32(mem, argU32(call, 4), total) catch |err| return fail(call, err);
    return returnErrno(call, .SUCCESS);
}

fn fdPwrite(call: *Call) Trap!void {
    const self = call.context(Preview1);
    const mem = call.memory() orelse return returnErrno(call, .FAULT);
    const io = self.caps.io orelse return returnErrno(call, .NOSYS);
    const entry = self.caps.fdAt(argU32(call, 0)) orelse return returnErrno(call, .BADF);
    if (!entry.hasRight(abi.RIGHTS_FD_WRITE)) return returnErrno(call, .NOTCAPABLE);
    switch (entry.kind) {
        .stdio => return returnErrno(call, .SPIPE),
        else => {},
    }
    if (!entry.hasRight(abi.RIGHTS_FD_SEEK)) return returnErrno(call, .NOTCAPABLE);
    const file = switch (entry.kind) {
        .file => |f| f,
        .dir, .preopen => return returnErrno(call, .ISDIR),
        .stdio => unreachable,
    };
    const total = pwriteFrom(
        mem,
        file,
        io,
        argU32(call, 1),
        argU32(call, 2),
        std.math.maxInt(u32),
        argU64(call, 3),
    ) catch |err| {
        return fail(call, err);
    };
    writeU32(mem, argU32(call, 4), total) catch |err| return fail(call, err);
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
    writeU32(mem, argU32(call, 3), total) catch |err| return fail(call, err);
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
    writeU32(mem, argU32(call, 3), total) catch |err| return fail(call, err);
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
    const offset = argI64(call, 1);
    const whence = argU32(call, 2);
    const can_seek = entry.hasRight(abi.RIGHTS_FD_SEEK) or
        (offset == 0 and whence == abi.WHENCE_CUR and entry.hasRight(abi.RIGHTS_FD_TELL));
    if (!can_seek) return returnErrno(call, .NOTCAPABLE);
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
    if (!entry.hasRight(abi.RIGHTS_FD_TELL) and !entry.hasRight(abi.RIGHTS_FD_SEEK)) {
        return returnErrno(call, .NOTCAPABLE);
    }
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
    switch (entry.kind) {
        .dir, .preopen => return returnErrno(call, .ISDIR),
        .file, .stdio => {},
    }
    const raw = argU32(call, 1);
    if (raw & ~@as(u32, valid_fdflags) != 0) return returnErrno(call, .INVAL);
    entry.flags = @truncate(raw);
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
    checkGuest(mem, argU32(call, 8), 4) catch |err| return fail(call, err);
    var entry = openEntry(self, io, dir_fd, dir_entry, path, request) catch |err| {
        return fail(call, err);
    };
    const new_fd = self.caps.allocFd(entry) catch |err| {
        entry.close(io);
        return fail(call, err);
    };
    writeU32(mem, argU32(call, 8), new_fd) catch |err| {
        _ = self.caps.closeFd(new_fd);
        return fail(call, err);
    };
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
    _ = validateLinkTarget(target) catch |err| return fail(call, err);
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
    if (call.resultCount() != 1 or call.resultType(0) != .i32) return error.HostTrap;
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

fn writeU32(mem: *Memory, ptr: u32, value: u32) error{MemoryOutOfBounds}!void {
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
) error{MemoryOutOfBounds}!void {
    var cursor: u64 = buf_ptr;
    for (strings, 0..) |text, index| {
        const entry_ptr = try offset32(ptrs_ptr, @as(u64, index) * 4);
        const str_ptr = std.math.cast(u32, cursor) orelse return error.MemoryOutOfBounds;
        try writeU32(mem, entry_ptr, str_ptr);
        try mem.write(str_ptr, text);
        const nul_ptr = try offset32(str_ptr, text.len);
        try mem.write(nul_ptr, &.{0});
        cursor = @as(u64, nul_ptr) + 1;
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

/// Validated guest path or symlink target with trailing-slash intent kept so
/// file operations can reject trailing `/` on non-directories with `NOTDIR`.
const GuestPath = struct {
    path: []const u8,
    trailing_slash: bool,
};

/// A guest path resolved to an open parent directory plus one leaf name.
/// Intermediate components are walked without following symlinks so a link
/// inside a preopen cannot escape the sandbox.
const Resolved = struct {
    parent: DirHandle,
    leaf: []const u8,
    trailing_slash: bool,

    fn deinit(self: *Resolved, io: Io) void {
        self.parent.deinit(io);
        self.* = undefined;
    }
};

fn openDirFd(self: *Preview1, io: Io, fd_index: u32) !DirHandle {
    const entry = self.caps.fdAt(fd_index) orelse return error.BadFd;
    return switch (entry.kind) {
        .preopen => |preopen_index| blk: {
            const preopen = self.caps.preopens.items[preopen_index];
            const dir = try openPreopenRoot(io, preopen.path);
            break :blk .{ .dir = dir, .ownership = .owned };
        },
        .dir => |dir| .{ .dir = dir, .ownership = .borrowed },
        .file, .stdio => return error.NotDir,
    };
}

fn openPreopenRoot(io: Io, path: []const u8) !Io.Dir {
    if (Io.Dir.path.isAbsolute(path)) {
        return Io.Dir.openDirAbsolute(io, path, .{ .iterate = true });
    }
    return Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
}

/// Consumes `base`, walks every component except the last with
/// `follow_symlinks = false`, and copies the leaf name into `leaf_storage`.
fn splitParent(
    io: Io,
    base: DirHandle,
    path: []const u8,
    leaf_storage: *[Io.Dir.max_name_bytes]u8,
) !Resolved {
    var handle = base;
    errdefer handle.deinit(io);
    var parts = std.mem.splitScalar(u8, path, '/');
    var component = parts.next() orelse return error.FileNotFound;
    while (true) {
        const next = parts.next();
        if (next == null) {
            if (component.len == 0) return error.BadPathName;
            if (component.len > leaf_storage.len) return error.NameTooLong;
            @memcpy(leaf_storage[0..component.len], component);
            return .{
                .parent = handle,
                .leaf = leaf_storage[0..component.len],
                .trailing_slash = false,
            };
        }
        if (component.len != 0 and !std.mem.eql(u8, component, ".")) {
            const child = try openChildDir(io, handle.dir, component);
            handle.deinit(io);
            handle = .{ .dir = child, .ownership = .owned };
        }
        component = next.?;
    }
}

/// Opens an intermediate component without following symlinks. Some kernels
/// report ENOTDIR instead of ELOOP for a symlinked directory under NOFOLLOW, so
/// disambiguate with a no-follow stat and report LOOP for symlinks.
fn openChildDir(io: Io, dir: Io.Dir, component: []const u8) !Io.Dir {
    return dir.openDir(io, component, .{
        .iterate = true,
        .access_sub_paths = true,
        .follow_symlinks = false,
    }) catch |err| {
        if (err == error.NotDir) {
            const stat = try dir.statFile(io, component, .{ .follow_symlinks = false });
            if (stat.kind == .sym_link) return error.SymLinkLoop;
        }
        return err;
    };
}

/// Resolves `guest` under `fd` to its parent directory and leaf name. When
/// `follow` is set, a leaf symlink is expanded manually and its target must
/// stay inside the preopen (no absolute targets, no `..` components).
fn resolvePath(
    self: *Preview1,
    io: Io,
    fd: u32,
    guest: GuestPath,
    follow: bool,
    leaf_storage: *[Io.Dir.max_name_bytes]u8,
) !Resolved {
    var base = try openDirFd(self, io, fd);
    var current: []const u8 = guest.path;
    var trailing = guest.trailing_slash;
    var target_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    var depth: u32 = 0;
    while (true) {
        var resolved = try splitParent(io, base, current, leaf_storage);
        resolved.trailing_slash = trailing;
        if (!follow or std.mem.eql(u8, resolved.leaf, ".")) return resolved;
        const stat = resolved.parent.dir.statFile(io, resolved.leaf, .{
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.FileNotFound => return resolved,
            else => {
                resolved.deinit(io);
                return err;
            },
        };
        if (stat.kind != .sym_link) return resolved;
        if (depth >= max_symlink_depth) {
            resolved.deinit(io);
            return error.SymLinkLoop;
        }
        depth += 1;
        const n = resolved.parent.dir.readLink(io, resolved.leaf, &target_buffer) catch |err| {
            resolved.deinit(io);
            return err;
        };
        const target = validateLinkTarget(target_buffer[0..n]) catch |err| {
            resolved.deinit(io);
            return err;
        };
        // The link target is relative to the directory holding the link.
        base = resolved.parent;
        current = target.path;
        trailing = trailing or target.trailing_slash;
    }
}

/// Validates a guest-supplied or symlink-target path: non-empty, relative, no
/// `..` components, no embedded NUL. Trailing slashes are trimmed while
/// recording `trailing_slash` so callers enforce directory semantics. Windows
/// hosts return `UnsupportedOperation` for guest filesystem paths.
fn validatePathBytes(raw: []const u8) !GuestPath {
    return validatePathBytesOnHost(raw, builtin.os.tag);
}

fn validatePathBytesOnHost(raw: []const u8, comptime host_os: std.Target.Os.Tag) !GuestPath {
    // Zig's Windows conversion has unresolved device-name and trailing-dot semantics.
    if (host_os == .windows) return error.UnsupportedOperation;
    if (raw.len == 0) return error.FileNotFound;
    if (raw[0] == '/' or raw[0] == '\\') return error.NotCapable;
    const trailing_slash = raw[raw.len - 1] == '/';
    var end = raw.len;
    while (end > 0 and raw[end - 1] == '/') end -= 1;
    if (end == 0) return error.FileNotFound;
    const trimmed = raw[0..end];
    var parts = std.mem.splitScalar(u8, trimmed, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.NotCapable;
        if (std.mem.findScalar(u8, part, 0) != null) return error.BadPathName;
    }
    return .{ .path = trimmed, .trailing_slash = trailing_slash };
}

fn resolveGuest(mem: *Memory, ptr: u32, len: u32) !GuestPath {
    return validatePathBytes(try mem.read(ptr, len));
}

fn validateLinkTarget(target: []const u8) !GuestPath {
    if (target.len == 0) return error.Inval;
    return validatePathBytes(target);
}

fn allocateTo(file: Io.File, io: Io, end: u64) !void {
    const size = try file.length(io);
    if (end > size) try file.setLength(io, end);
}

// The preview1 `size` result bounds every aggregate vectored-I/O count.
// Reaching that bound is a successful short operation, so later vectors stay untouched.
fn preadInto(
    mem: *Memory,
    file: Io.File,
    io: Io,
    iovs_ptr: u32,
    count: u32,
    max_total: u32,
    start: u64,
) !u32 {
    if (start > std.math.maxInt(i64)) return error.Inval;
    var total: u32 = 0;
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        if (total == max_total) break;
        const vec = abi.decodeIovec(try iovecBytes(mem, iovs_ptr, index));
        if (vec.len == 0) continue;
        const len = @min(vec.len, max_total - total);
        const dest = try mutableBytes(mem, vec.ptr, len);
        const offset = std.math.add(u64, start, total) catch return error.Inval;
        if (offset > std.math.maxInt(i64)) return error.Inval;
        const n = try file.readPositional(io, &.{dest}, offset);
        const read_count: u32 = @intCast(n);
        total += read_count;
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
    max_total: u32,
) !u32 {
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        if (max_total == 0) return 0;
        const vec = abi.decodeIovec(try iovecBytes(mem, iovs_ptr, index));
        if (vec.len == 0) continue;
        const len = @min(vec.len, max_total);
        const dest = try mutableBytes(mem, vec.ptr, len);
        const n = file.readStreaming(io, &.{dest}) catch |err| switch (err) {
            error.EndOfStream => return 0,
            else => return err,
        };
        // A full vector still completes a short read and must not block on another vector.
        return @intCast(n);
    }
    return 0;
}

fn pwriteFrom(
    mem: *Memory,
    file: Io.File,
    io: Io,
    iovs_ptr: u32,
    count: u32,
    max_total: u32,
    start: u64,
) !u32 {
    if (start > std.math.maxInt(i64)) return error.Inval;
    var total: u32 = 0;
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        if (total == max_total) break;
        const vec = abi.decodeCiovec(try iovecBytes(mem, iovs_ptr, index));
        if (vec.len == 0) continue;
        const len = @min(vec.len, max_total - total);
        const bytes = try mem.read(vec.ptr, len);
        var written: usize = 0;
        while (written < bytes.len) {
            const offset = std.math.add(u64, start, total) catch return error.FileTooBig;
            if (offset > std.math.maxInt(i64)) return error.Inval;
            const n = try file.writePositional(io, &.{bytes[written..]}, offset);
            if (n == 0) return error.InputOutput;
            written += n;
            const write_count: u32 = @intCast(n);
            total += write_count;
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
    max_total: u32,
) !u32 {
    var total: u32 = 0;
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        if (total == max_total) break;
        const vec = abi.decodeCiovec(try iovecBytes(mem, iovs_ptr, index));
        if (vec.len == 0) continue;
        const len = @min(vec.len, max_total - total);
        const bytes = try mem.read(vec.ptr, len);
        var written: usize = 0;
        while (written < bytes.len) {
            const n = try file.writeStreaming(io, &.{}, &.{bytes[written..]}, 1);
            if (n == 0) return error.InputOutput;
            written += n;
            const write_count: u32 = @intCast(n);
            total += write_count;
        }
    }
    return total;
}

fn doFdRead(entry: *Fd, mem: *Memory, io: Io, iovs_ptr: u32, count: u32) !u32 {
    return switch (entry.kind) {
        .file => |file| blk: {
            const total = try preadInto(
                mem,
                file,
                io,
                iovs_ptr,
                count,
                std.math.maxInt(u32),
                entry.offset,
            );
            entry.offset += total;
            break :blk total;
        },
        .stdio => |which| switch (which) {
            .stdin => readStreamInto(
                mem,
                Io.File.stdin(),
                io,
                iovs_ptr,
                count,
                std.math.maxInt(u32),
            ),
            else => error.BadFd,
        },
        .dir, .preopen => error.IsDir,
    };
}

fn doFdWrite(entry: *Fd, mem: *Memory, io: Io, iovs_ptr: u32, count: u32) !u32 {
    return switch (entry.kind) {
        .file => |file| blk: {
            const base = if (entry.flags & abi.FDFLAGS_APPEND != 0)
                try file.length(io)
            else
                entry.offset;
            const total = try pwriteFrom(
                mem,
                file,
                io,
                iovs_ptr,
                count,
                std.math.maxInt(u32),
                base,
            );
            entry.offset = base + total;
            break :blk total;
        },
        .stdio => |which| switch (which) {
            .stdout => writeStreamFrom(
                mem,
                Io.File.stdout(),
                io,
                iovs_ptr,
                count,
                std.math.maxInt(u32),
            ),
            .stderr => writeStreamFrom(
                mem,
                Io.File.stderr(),
                io,
                iovs_ptr,
                count,
                std.math.maxInt(u32),
            ),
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
    while (used < dest.len) {
        const item = (try iter.next(io)) orelse break;
        defer index += 1;
        if (index < cookie) continue;
        const name = item.name;
        var header: [24]u8 = undefined;
        abi.encodeDirent(&header, .{
            .next = index + 1,
            .ino = @intCast(item.inode),
            .namlen = std.math.cast(u32, name.len) orelse return error.Overflow,
            .filetype = filetypeOfKind(item.kind),
        });
        const header_room = @min(header.len, dest.len - used);
        @memcpy(dest[used..][0..header_room], header[0..header_room]);
        used += header_room;
        if (header_room < header.len) break;
        const name_room = @min(name.len, dest.len - used);
        @memcpy(dest[used..][0..name_room], name[0..name_room]);
        used += name_room;
        if (name_room < name.len) break;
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

fn checkOpenRights(dir_entry: *const Fd, request: OpenRequest) !void {
    if (request.oflags & abi.OFLAGS_CREAT != 0 and
        !dir_entry.hasRight(abi.RIGHTS_PATH_CREATE_FILE))
    {
        return error.NotCapable;
    }
    if (request.oflags & abi.OFLAGS_TRUNC != 0 and
        !dir_entry.hasRight(abi.RIGHTS_PATH_FILESTAT_SET_SIZE))
    {
        return error.NotCapable;
    }
    if (request.fdflags & abi.FDFLAGS_DSYNC != 0 and
        !dir_entry.hasRight(abi.RIGHTS_FD_DATASYNC) and
        !dir_entry.hasRight(abi.RIGHTS_FD_SYNC))
    {
        return error.NotCapable;
    }
    if (request.fdflags & (abi.FDFLAGS_SYNC | abi.FDFLAGS_RSYNC) != 0 and
        !dir_entry.hasRight(abi.RIGHTS_FD_SYNC))
    {
        return error.NotCapable;
    }
}

fn openEntry(
    self: *Preview1,
    io: Io,
    dir_fd: u32,
    dir_entry: *Fd,
    path: GuestPath,
    request: OpenRequest,
) !Fd {
    try checkOpenRights(dir_entry, request);
    const wants_read = request.base & abi.RIGHTS_FD_READ != 0;
    const wants_write = request.base & abi.RIGHTS_FD_WRITE != 0 or
        request.oflags & (abi.OFLAGS_CREAT | abi.OFLAGS_TRUNC) != 0;
    if (wants_read and dir_entry.inheriting & abi.RIGHTS_FD_READ == 0) return error.NotCapable;
    if (wants_write and dir_entry.inheriting & abi.RIGHTS_FD_WRITE == 0) return error.NotCapable;
    const rights = request.base & dir_entry.inheriting;
    const inheriting = request.inheriting & dir_entry.inheriting;
    const flags = request.fdflags & valid_fdflags;
    const effective_follow = request.follow or path.trailing_slash;
    var leaf_storage: [Io.Dir.max_name_bytes]u8 = undefined;
    var resolved = try resolvePath(self, io, dir_fd, path, effective_follow, &leaf_storage);
    defer resolved.deinit(io);
    const parent = resolved.parent.dir;
    const leaf = resolved.leaf;
    const wants_dir = request.oflags & abi.OFLAGS_DIRECTORY != 0 or resolved.trailing_slash;
    if (wants_dir) {
        if (request.oflags & (abi.OFLAGS_CREAT | abi.OFLAGS_EXCL | abi.OFLAGS_TRUNC) != 0) {
            if (resolved.trailing_slash and request.oflags & abi.OFLAGS_DIRECTORY == 0) {
                const existing = parent.statFile(io, leaf, .{
                    .follow_symlinks = false,
                }) catch |err| switch (err) {
                    error.FileNotFound => return error.IsDir,
                    else => return err,
                };
                return if (existing.kind == .directory) error.IsDir else error.NotDir;
            }
            return error.IsDir;
        }
        const dir = try parent.openDir(io, leaf, .{
            .iterate = true,
            .follow_symlinks = effective_follow,
        });
        return .{
            .kind = .{ .dir = dir },
            .flags = flags,
            .rights = rights,
            .inheriting = inheriting,
            .offset = 0,
        };
    }
    try guardCreateSymlink(parent, io, leaf, request);
    const file = try openFileWithin(parent, io, leaf, wants_read, wants_write, request);
    const stat = file.stat(io) catch |err| {
        file.close(io);
        return err;
    };
    if (stat.kind == .directory) {
        file.close(io);
        const dir = try parent.openDir(io, leaf, .{
            .iterate = true,
            .follow_symlinks = request.follow,
        });
        return .{
            .kind = .{ .dir = dir },
            .flags = flags,
            .rights = rights,
            .inheriting = inheriting,
            .offset = 0,
        };
    }
    return .{
        .kind = .{ .file = file },
        .flags = flags,
        .rights = rights,
        .inheriting = inheriting,
        .offset = 0,
    };
}

/// `createFile` has no no-follow option, so refuse to create through a leaf
/// symlink when the guest did not ask to follow it.
fn guardCreateSymlink(
    parent: Io.Dir,
    io: Io,
    leaf: []const u8,
    request: OpenRequest,
) !void {
    if (request.oflags & abi.OFLAGS_CREAT == 0 or request.follow) return;
    const stat = parent.statFile(io, leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (stat.kind == .sym_link) return error.SymLinkLoop;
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
    errdefer file.close(io);
    if (request.oflags & abi.OFLAGS_TRUNC != 0 and wants_write) try file.setLength(io, 0);
    return file;
}

fn doMkdir(self: *Preview1, io: Io, fd: u32, path: GuestPath) !void {
    var leaf_storage: [Io.Dir.max_name_bytes]u8 = undefined;
    var resolved = try resolvePath(self, io, fd, path, false, &leaf_storage);
    defer resolved.deinit(io);
    try resolved.parent.dir.createDir(io, resolved.leaf, .default_dir);
}

fn doPathStat(self: *Preview1, io: Io, fd: u32, path: GuestPath, flags: u32) !abi.Filestat {
    const follow = flags & abi.LOOKUPFLAGS_SYMLINK_FOLLOW != 0 or path.trailing_slash;
    var leaf_storage: [Io.Dir.max_name_bytes]u8 = undefined;
    var resolved = try resolvePath(self, io, fd, path, follow, &leaf_storage);
    defer resolved.deinit(io);
    const stat = try resolved.parent.dir.statFile(io, resolved.leaf, .{
        .follow_symlinks = false,
    });
    if (resolved.trailing_slash and stat.kind != .directory) return error.NotDir;
    return filestatFromStat(stat, filetypeOfKind(stat.kind));
}

fn doPathSetTimes(
    self: *Preview1,
    io: Io,
    fd: u32,
    path: GuestPath,
    flags: u32,
    times: TimesOptions,
) !void {
    const follow = flags & abi.LOOKUPFLAGS_SYMLINK_FOLLOW != 0 or path.trailing_slash;
    var leaf_storage: [Io.Dir.max_name_bytes]u8 = undefined;
    var resolved = try resolvePath(self, io, fd, path, follow, &leaf_storage);
    defer resolved.deinit(io);
    if (resolved.trailing_slash) {
        const stat = try resolved.parent.dir.statFile(io, resolved.leaf, .{
            .follow_symlinks = false,
        });
        if (stat.kind != .directory) return error.NotDir;
    }
    try resolved.parent.dir.setTimestamps(io, resolved.leaf, .{
        .follow_symlinks = false,
        .access_timestamp = times.access,
        .modify_timestamp = times.modify,
    });
}

fn doLink(
    self: *Preview1,
    io: Io,
    old_fd: u32,
    old_path: GuestPath,
    new_fd: u32,
    new_path: GuestPath,
    old_flags: u32,
) !void {
    const follow = old_flags & abi.LOOKUPFLAGS_SYMLINK_FOLLOW != 0 or old_path.trailing_slash;
    var old_leaf_storage: [Io.Dir.max_name_bytes]u8 = undefined;
    var old_resolved = try resolvePath(self, io, old_fd, old_path, follow, &old_leaf_storage);
    defer old_resolved.deinit(io);
    if (old_resolved.trailing_slash) {
        const stat = try old_resolved.parent.dir.statFile(io, old_resolved.leaf, .{
            .follow_symlinks = false,
        });
        return if (stat.kind == .directory) error.PermissionDenied else error.NotDir;
    }
    if (new_path.trailing_slash) return error.NotDir;
    var new_leaf_storage: [Io.Dir.max_name_bytes]u8 = undefined;
    var new_resolved = try resolvePath(self, io, new_fd, new_path, false, &new_leaf_storage);
    defer new_resolved.deinit(io);
    try old_resolved.parent.dir.hardLink(
        old_resolved.leaf,
        new_resolved.parent.dir,
        new_resolved.leaf,
        io,
        .{ .follow_symlinks = false },
    );
}

fn doReadlink(
    self: *Preview1,
    io: Io,
    fd: u32,
    path: GuestPath,
    mem: *Memory,
    buf_ptr: u32,
    buf_len: u32,
) !u32 {
    const dest = try mutableBytes(mem, buf_ptr, buf_len);
    var leaf_storage: [Io.Dir.max_name_bytes]u8 = undefined;
    var resolved = try resolvePath(self, io, fd, path, path.trailing_slash, &leaf_storage);
    defer resolved.deinit(io);
    if (resolved.trailing_slash) {
        const stat = try resolved.parent.dir.statFile(io, resolved.leaf, .{
            .follow_symlinks = false,
        });
        return if (stat.kind == .directory) error.NotLink else error.NotDir;
    }
    const n = try resolved.parent.dir.readLink(io, resolved.leaf, dest);
    return std.math.cast(u32, n) orelse return error.Overflow;
}

fn doDeleteDir(self: *Preview1, io: Io, fd: u32, path: GuestPath) !void {
    var leaf_storage: [Io.Dir.max_name_bytes]u8 = undefined;
    var resolved = try resolvePath(self, io, fd, path, false, &leaf_storage);
    defer resolved.deinit(io);
    // Zig treats the kernel's EINVAL for a final dot component as a host bug.
    if (std.mem.eql(u8, resolved.leaf, ".")) return error.Inval;
    try resolved.parent.dir.deleteDir(io, resolved.leaf);
}

fn doUnlink(self: *Preview1, io: Io, fd: u32, path: GuestPath) !void {
    var leaf_storage: [Io.Dir.max_name_bytes]u8 = undefined;
    var resolved = try resolvePath(self, io, fd, path, false, &leaf_storage);
    defer resolved.deinit(io);
    if (resolved.trailing_slash) {
        const stat = try resolved.parent.dir.statFile(io, resolved.leaf, .{
            .follow_symlinks = false,
        });
        return if (stat.kind == .directory) error.IsDir else error.NotDir;
    }
    try resolved.parent.dir.deleteFile(io, resolved.leaf);
}

fn doRename(
    self: *Preview1,
    io: Io,
    old_fd: u32,
    old_path: GuestPath,
    new_fd: u32,
    new_path: GuestPath,
) !void {
    var old_leaf_storage: [Io.Dir.max_name_bytes]u8 = undefined;
    var old_resolved = try resolvePath(self, io, old_fd, old_path, false, &old_leaf_storage);
    defer old_resolved.deinit(io);
    var new_leaf_storage: [Io.Dir.max_name_bytes]u8 = undefined;
    var new_resolved = try resolvePath(self, io, new_fd, new_path, false, &new_leaf_storage);
    defer new_resolved.deinit(io);
    const old_stat = try old_resolved.parent.dir.statFile(io, old_resolved.leaf, .{
        .follow_symlinks = false,
    });
    if (old_resolved.trailing_slash or new_resolved.trailing_slash) {
        if (old_stat.kind != .directory) return error.NotDir;
    }
    if (old_stat.kind == .directory) {
        if (std.mem.eql(u8, old_resolved.leaf, ".")) return error.Inval;
        if (std.mem.eql(u8, new_resolved.leaf, ".")) return error.Inval;
        try checkRenameDescendant(io, &old_resolved, &new_resolved);
    }
    try old_resolved.parent.dir.rename(
        old_resolved.leaf,
        new_resolved.parent.dir,
        new_resolved.leaf,
        io,
    );
}

fn checkRenameDescendant(
    io: Io,
    old_resolved: *const Resolved,
    new_resolved: *const Resolved,
) !void {
    var source_storage: [Io.Dir.max_path_bytes]u8 = undefined;
    // Uncertain ancestry fails closed because std maps a descendant EINVAL to errnoBug.
    const source_len = old_resolved.parent.dir.realPathFile(
        io,
        old_resolved.leaf,
        &source_storage,
    ) catch |err| {
        if (err == error.Canceled) return err;
        return error.UnsupportedOperation;
    };
    var parent_storage: [Io.Dir.max_path_bytes]u8 = undefined;
    const parent_len = new_resolved.parent.dir.realPath(io, &parent_storage) catch |err| {
        if (err == error.Canceled) return err;
        return error.UnsupportedOperation;
    };
    const source = source_storage[0..source_len];
    const parent = parent_storage[0..parent_len];
    if (std.mem.eql(u8, source, parent)) return error.Inval;
    if (pathIsDescendant(source, parent)) return error.Inval;
}

fn pathIsDescendant(ancestor: []const u8, descendant: []const u8) bool {
    var ancestor_parts = std.mem.splitScalar(u8, ancestor, '/');
    var descendant_parts = std.mem.splitScalar(u8, descendant, '/');
    while (nextPathComponent(&ancestor_parts)) |ancestor_component| {
        const descendant_component = nextPathComponent(&descendant_parts) orelse return false;
        if (!std.mem.eql(u8, ancestor_component, descendant_component)) return false;
    }
    return nextPathComponent(&descendant_parts) != null;
}

fn nextPathComponent(parts: anytype) ?[]const u8 {
    while (parts.next()) |part| {
        if (part.len != 0 and !std.mem.eql(u8, part, ".")) return part;
    }
    return null;
}

fn doSymlink(
    self: *Preview1,
    io: Io,
    fd: u32,
    target: []const u8,
    new_path: GuestPath,
) !void {
    if (new_path.trailing_slash) return error.NotDir;
    var leaf_storage: [Io.Dir.max_name_bytes]u8 = undefined;
    var resolved = try resolvePath(self, io, fd, new_path, false, &leaf_storage);
    defer resolved.deinit(io);
    try resolved.parent.dir.symLink(io, target, resolved.leaf, .{});
}

const PollPlan = struct {
    elapsed: u64,
    immediate: bool,
};

fn validPollClock(clock_id: u32) bool {
    return clock_id == abi.CLOCKID_REALTIME or clock_id == abi.CLOCKID_MONOTONIC;
}

/// WASI `poll_oneoff` blocks until the first clock subscription is ready.
/// Non-clock subscriptions are reported immediately as ENOTSUP, so when one is
/// present the call does not sleep and only already-due clocks are emitted.
fn planPoll(
    self: *Preview1,
    mem: *Memory,
    in_ptr: u32,
    count: u32,
    elapsed: u64,
) !PollPlan {
    var immediate = false;
    var earliest: ?u64 = null;
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const sub = try readSubscription(mem, in_ptr, index);
        switch (sub.tag) {
            abi.EVENTTYPE_CLOCK => {
                const remaining = clockRemaining(self, sub.u.clock, elapsed) orelse
                    return error.Inval;
                earliest = if (earliest) |value| @min(value, remaining) else remaining;
            },
            abi.EVENTTYPE_FD_READ, abi.EVENTTYPE_FD_WRITE => immediate = true,
            else => return error.Inval,
        }
    }
    return .{
        .immediate = immediate,
        .elapsed = if (immediate) 0 else (earliest orelse 0),
    };
}

fn clockRemaining(self: *Preview1, clock: abi.SubscriptionClock, elapsed: u64) ?u64 {
    if (!validPollClock(clock.id)) return null;
    if (clock.flags & abi.SUBSCRIPTION_CLOCK_ABSTIME == 0) {
        return if (clock.timeout <= elapsed) 0 else clock.timeout - elapsed;
    }
    const raw = self.caps.clockNow(clock.id);
    const now = if (self.caps.clock_source == .forced) raw +| elapsed else raw;
    return if (clock.timeout <= now) 0 else clock.timeout - now;
}

/// Whether a clock subscription has reached its deadline after waiting
/// `elapsed` nanoseconds from the start of the poll.
fn clockDue(self: *Preview1, clock: abi.SubscriptionClock, elapsed: u64) bool {
    if (!validPollClock(clock.id)) return false;
    if (clock.flags & abi.SUBSCRIPTION_CLOCK_ABSTIME == 0) return clock.timeout <= elapsed;
    const raw = self.caps.clockNow(clock.id);
    // With a manual clock no host time passes during sleep; advance it by the
    // duration we waited so absolute deadlines stay deterministic.
    const now = if (self.caps.clock_source == .forced) raw +| elapsed else raw;
    return clock.timeout <= now;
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
    var elapsed: u64 = 0;
    while (true) {
        const plan = try planPoll(self, mem, in_ptr, count, elapsed);
        if (plan.immediate or plan.elapsed == 0) {
            const emitted = try emitPollEvents(self, mem, in_ptr, out_ptr, count, elapsed);
            if (emitted > 0) return emitted;
            continue;
        }
        const duration: Io.Duration = .{ .nanoseconds = @intCast(plan.elapsed) };
        try io.sleep(duration, .awake);
        elapsed +|= plan.elapsed;
        const emitted = try emitPollEvents(self, mem, in_ptr, out_ptr, count, elapsed);
        if (emitted > 0) return emitted;
    }
}

fn emitPollEvents(
    self: *Preview1,
    mem: *Memory,
    in_ptr: u32,
    out_ptr: u32,
    count: u32,
    elapsed: u64,
) !u32 {
    var emitted: u32 = 0;
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const sub = try readSubscription(mem, in_ptr, index);
        const ready = switch (sub.tag) {
            abi.EVENTTYPE_CLOCK => clockDue(self, sub.u.clock, elapsed),
            else => true,
        };
        if (!ready) continue;
        var buf: [32]u8 = undefined;
        abi.encodeEvent(&buf, pollEvent(sub));
        try mem.write(try offset32(out_ptr, @as(u64, emitted) * 32), &buf);
        emitted += 1;
    }
    return emitted;
}

fn readSubscription(mem: *Memory, in_ptr: u32, index: u32) !abi.Subscription {
    const at = try offset32(in_ptr, @as(u64, index) * 48);
    return abi.decodeSubscription(try mem.read(at, 48));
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

    var params: [invocation_capacity]Valtype = undefined;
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
    const result_types = [_]Valtype{.i32};
    const func_type: FuncType = .{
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

fn writeOverlappingIovs(mem: *Memory) !void {
    const vectors = [_]abi.Iovec{
        .{ .ptr = 128, .len = 4 },
        .{ .ptr = 128, .len = 4 },
        .{ .ptr = 160, .len = 4 },
    };
    for (vectors, 0..) |vec, index| {
        var bytes: [8]u8 = undefined;
        abi.encodeIovec(&bytes, vec);
        const at: u32 = @intCast(index * bytes.len);
        try mem.write(at, &bytes);
    }
}

test "vectored reads preserve partial progress at the count limit" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "input", .data = "abcdefghijkl" });
    const file = try tmp.dir.openFile(io, "input", .{});
    defer file.close(io);

    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    try writeOverlappingIovs(&memory);
    try memory.write(128, "........");
    try memory.write(160, "keep");

    const positional = try preadInto(&memory, file, io, 0, 3, 6, 0);
    try testing.expectEqual(@as(u32, 6), positional);
    try testing.expectEqualStrings("efcd", try memory.read(128, 4));
    try testing.expectEqualStrings("keep", try memory.read(160, 4));

    try memory.write(128, "........");
    try memory.write(160, "keep");
    const streaming = try readStreamInto(&memory, file, io, 0, 3, 6);
    try testing.expectEqual(@as(u32, 4), streaming);
    try testing.expectEqualStrings("abcd", try memory.read(128, 4));
    try testing.expectEqualStrings("keep", try memory.read(160, 4));
}

test "vectored writes preserve partial progress at the count limit" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "output", .data = "" });
    const file = try tmp.dir.openFile(io, "output", .{ .mode = .read_write });
    defer file.close(io);

    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    try writeOverlappingIovs(&memory);
    try memory.write(128, "abcdefgh");
    try memory.write(160, "ijkl");

    const positional = try pwriteFrom(&memory, file, io, 0, 3, 6, 0);
    try testing.expectEqual(@as(u32, 6), positional);
    var positional_bytes: [6]u8 = undefined;
    const positional_read = try file.readPositional(io, &.{&positional_bytes}, 0);
    try testing.expectEqual(positional_bytes.len, positional_read);
    try testing.expectEqualStrings("abcdab", &positional_bytes);

    try file.setLength(io, 0);
    const streaming = try writeStreamFrom(&memory, file, io, 0, 3, 6);
    try testing.expectEqual(@as(u32, 6), streaming);
    var streaming_bytes: [6]u8 = undefined;
    const streaming_read = try file.readPositional(io, &.{&streaming_bytes}, 0);
    try testing.expectEqual(streaming_bytes.len, streaming_read);
    try testing.expectEqualStrings("abcdab", &streaming_bytes);
}

test "positional vectored I/O rejects unrepresentable host offsets before side effects" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "data", .data = "abcd" });
    const file = try tmp.dir.openFile(io, "data", .{ .mode = .read_write });
    defer file.close(io);

    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    try writeOverlappingIovs(&memory);
    try memory.write(128, "keep");
    const invalid_offset: u64 = @as(u64, 1) << 63;
    try testing.expectError(
        error.Inval,
        preadInto(&memory, file, io, 0, 1, 6, invalid_offset),
    );
    try testing.expectError(
        error.Inval,
        pwriteFrom(&memory, file, io, 0, 1, 6, invalid_offset),
    );
    try testing.expectEqualStrings("keep", try memory.read(128, 4));
    var file_bytes: [4]u8 = undefined;
    const file_read = try file.readPositional(io, &.{&file_bytes}, 0);
    try testing.expectEqual(file_bytes.len, file_read);
    try testing.expectEqualStrings("abcd", &file_bytes);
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
        try testing.expect(entry.func_type != null);
        try testing.expect(entry.func_type.?.eql(func_types[index]));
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
    try caps.addPreopen("work", .{ .read = true, .write = false });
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
    try caps.addPreopen("work", .{ .read = true, .write = false });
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
    const exit_params = [_]Valtype{.i32};
    const no_results: [0]Valtype = .{};
    const exit_type: FuncType = .{ .params = &exit_params, .results = &no_results };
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
    const params = [_]Valtype{ .i32, .i32 };
    const results = [_]Valtype{.i32};
    const func_type: FuncType = .{ .params = &params, .results = &results };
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

    const plain = try resolveGuest(&memory, 0, 7);
    try testing.expectEqualStrings("a/b.txt", plain.path);
    try testing.expect(!plain.trailing_slash);
    try testing.expectError(error.NotCapable, resolveGuest(&memory, 16, 11));
    try testing.expectError(error.NotCapable, resolveGuest(&memory, 48, 9));
    try testing.expectError(error.NotCapable, resolveGuest(&memory, 80, 6));
    try testing.expectError(error.BadPathName, resolveGuest(&memory, 112, 3));
    try testing.expectError(error.FileNotFound, resolveGuest(&memory, 0, 0));

    try memory.write(128, "a/b/");
    const slashed = try resolveGuest(&memory, 128, 4);
    try testing.expectEqualStrings("a/b", slashed.path);
    try testing.expect(slashed.trailing_slash);
}

test "Windows guest path operations fail closed" {
    try testing.expectError(
        error.UnsupportedOperation,
        validatePathBytesOnHost("dir/file", .windows),
    );
    try testing.expectError(
        error.UnsupportedOperation,
        validatePathBytesOnHost("dir\\..\\outside", .windows),
    );

    const posix = try validatePathBytesOnHost("dir\\file", .linux);
    try testing.expectEqualStrings("dir\\file", posix.path);
    try testing.expectEqual(abi.Errno.OPNOTSUPP, errnoFor(error.UnsupportedOperation));
}

test "pathIsDescendant compares significant components only" {
    try testing.expect(pathIsDescendant("dir", "dir/child"));
    try testing.expect(pathIsDescendant("./dir", "dir/./child"));
    try testing.expect(pathIsDescendant("dir//child", "dir/child/grandchild"));
    try testing.expect(pathIsDescendant("/tmp/dir", "/tmp/dir/child"));
    try testing.expect(!pathIsDescendant("dir", "dir"));
    try testing.expect(!pathIsDescendant("dir", "directory/child"));
    try testing.expect(!pathIsDescendant("dir/child", "dir"));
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

fn writeClockSub(mem: *Memory, at: u32, userdata: u64, timeout: u64, flags: u16) !void {
    var buf: [48]u8 = undefined;
    abi.encodeSubscription(&buf, .{
        .userdata = userdata,
        .tag = abi.EVENTTYPE_CLOCK,
        .u = .{ .clock = .{
            .id = abi.CLOCKID_MONOTONIC,
            .timeout = timeout,
            .precision = 0,
            .flags = flags,
        } },
    });
    try mem.write(at, &buf);
}

fn writeFdSub(mem: *Memory, at: u32, userdata: u64, tag: u8, fd: u32) !void {
    var buf: [48]u8 = undefined;
    abi.encodeSubscription(&buf, .{
        .userdata = userdata,
        .tag = tag,
        .u = .{ .fd_readwrite = .{ .fd = fd } },
    });
    try mem.write(at, &buf);
}

test "fd_renumber maps overflow and invalid targets to BADF" {
    var caps: Capabilities = try .initIo(testing.allocator, testing.io);
    defer caps.deinit();
    try caps.addPreopen("work", .{ .read = true, .write = false });
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    const overflow_args = [_]u64{ 3, 0xFFFF_FFFF };
    try expectErrno(
        try invoke(table, "fd_renumber", &overflow_args, &memory, @ptrCast(&preview)),
        .BADF,
    );
    const at_max_args = [_]u64{ 3, Capabilities.max_fds };
    try expectErrno(
        try invoke(table, "fd_renumber", &at_max_args, &memory, @ptrCast(&preview)),
        .BADF,
    );
    const bad_from = [_]u64{ 99, 0 };
    try expectErrno(
        try invoke(table, "fd_renumber", &bad_from, &memory, @ptrCast(&preview)),
        .BADF,
    );

    const prestat_args = [_]u64{ 3, 0 };
    try expectErrno(
        try invoke(table, "fd_prestat_get", &prestat_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );

    const move_args = [_]u64{ 3, 5 };
    try expectErrno(
        try invoke(table, "fd_renumber", &move_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    const moved_args = [_]u64{ 5, 0 };
    try expectErrno(
        try invoke(table, "fd_prestat_get", &moved_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    try expectErrno(
        try invoke(table, "fd_prestat_get", &prestat_args, &memory, @ptrCast(&preview)),
        .BADF,
    );
}

test "preopen confinement rejects intermediate and leaf symlink escapes" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var root_buf: [256]u8 = undefined;
    const root_path = try std.mem.print(&root_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var outside_name_buf: [64]u8 = undefined;
    const outside_name = try std.mem.print(&outside_name_buf, "{s}-out", .{tmp.sub_path});
    var outside_path_buf: [256]u8 = undefined;
    const outside_path = try std.mem.print(&outside_path_buf, ".zig-cache/tmp/{s}", .{
        outside_name,
    });
    const cwd = Io.Dir.cwd();
    try cwd.createDir(io, outside_path, .default_dir);
    defer cwd.deleteTree(io, outside_path) catch {};

    var outside_dir = try cwd.openDir(io, outside_path, .{});
    defer outside_dir.close(io);
    try outside_dir.writeFile(io, .{ .sub_path = "secret.txt", .data = "outside-secret" });
    var link_buf: [64]u8 = undefined;
    const link_target = try std.mem.print(&link_buf, "../{s}", .{outside_name});
    var leaf_buf: [96]u8 = undefined;
    const leaf_target = try std.mem.print(&leaf_buf, "../{s}/secret.txt", .{outside_name});
    try tmp.dir.symLink(io, link_target, "link", .{});
    try tmp.dir.symLink(io, leaf_target, "leaf", .{});

    var caps: Capabilities = try .initIo(testing.allocator, io);
    defer caps.deinit();
    try caps.addPreopen(root_path, .{ .read = true, .write = true });
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    const read_rights = abi.RIGHTS_FD_READ | abi.RIGHTS_FD_SEEK |
        abi.RIGHTS_FD_TELL | abi.RIGHTS_FD_FILESTAT_GET;
    const write_rights = read_rights | abi.RIGHTS_FD_WRITE;
    try memory.write(0, "link/secret.txt");
    try memory.write(32, "ok.txt");
    try memory.write(48, "leaf");
    try memory.write(64, "link");
    try memory.write(352, "link/sub");

    const open_link_no_follow = [_]u64{ 3, 0, 0, 15, 0, read_rights, 0, 0, 128 };
    try expectErrno(
        try invoke(table, "path_open", &open_link_no_follow, &memory, @ptrCast(&preview)),
        .LOOP,
    );
    const open_link_follow = [_]u64{
        3, abi.LOOKUPFLAGS_SYMLINK_FOLLOW, 0, 15, 0, read_rights, 0, 0, 128,
    };
    try expectErrno(
        try invoke(table, "path_open", &open_link_follow, &memory, @ptrCast(&preview)),
        .LOOP,
    );
    const open_link_creat = [_]u64{
        3, abi.LOOKUPFLAGS_SYMLINK_FOLLOW, 0, 15, abi.OFLAGS_CREAT, write_rights, 0, 0, 128,
    };
    try expectErrno(
        try invoke(table, "path_open", &open_link_creat, &memory, @ptrCast(&preview)),
        .LOOP,
    );
    const stat_link_path = [_]u64{ 3, 0, 0, 15, 144 };
    try expectErrno(
        try invoke(table, "path_filestat_get", &stat_link_path, &memory, @ptrCast(&preview)),
        .LOOP,
    );
    const unlink_link_path = [_]u64{ 3, 0, 15 };
    try expectErrno(
        try invoke(table, "path_unlink_file", &unlink_link_path, &memory, @ptrCast(&preview)),
        .LOOP,
    );
    const mkdir_link_path = [_]u64{ 3, 352, 8 };
    try expectErrno(
        try invoke(table, "path_create_directory", &mkdir_link_path, &memory, @ptrCast(&preview)),
        .LOOP,
    );

    var secret_buf: [64]u8 = undefined;
    const secret = try outside_dir.readFile(io, "secret.txt", &secret_buf);
    try testing.expectEqualStrings("outside-secret", secret);

    const open_leaf_no_follow = [_]u64{ 3, 0, 48, 4, 0, read_rights, 0, 0, 128 };
    try expectErrno(
        try invoke(table, "path_open", &open_leaf_no_follow, &memory, @ptrCast(&preview)),
        .LOOP,
    );
    const open_leaf_follow = [_]u64{
        3, abi.LOOKUPFLAGS_SYMLINK_FOLLOW, 48, 4, 0, read_rights, 0, 0, 128,
    };
    try expectErrno(
        try invoke(table, "path_open", &open_leaf_follow, &memory, @ptrCast(&preview)),
        .NOTCAPABLE,
    );
    const stat_leaf_no_follow = [_]u64{ 3, 0, 48, 4, 144 };
    try expectErrno(
        try invoke(table, "path_filestat_get", &stat_leaf_no_follow, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    const leaf_stat = abi.decodeFilestat(try memory.read(144, 64));
    try testing.expectEqual(abi.FILETYPE_SYMBOLIC_LINK, leaf_stat.filetype);
    const stat_leaf_follow = [_]u64{ 3, abi.LOOKUPFLAGS_SYMLINK_FOLLOW, 48, 4, 144 };
    try expectErrno(
        try invoke(table, "path_filestat_get", &stat_leaf_follow, &memory, @ptrCast(&preview)),
        .NOTCAPABLE,
    );
    const readlink_leaf = [_]u64{ 3, 48, 4, 256, 96, 240 };
    try expectErrno(
        try invoke(table, "path_readlink", &readlink_leaf, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    const used = abi.readU32(try memory.read(240, 4));
    try testing.expectEqual(@as(u32, @intCast(leaf_target.len)), used);
    try testing.expectEqualStrings(leaf_target, try memory.read(256, used));
    const stat_link_leaf = [_]u64{ 3, 0, 64, 4, 144 };
    try expectErrno(
        try invoke(table, "path_filestat_get", &stat_link_leaf, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    try testing.expectEqual(
        abi.FILETYPE_SYMBOLIC_LINK,
        abi.decodeFilestat(try memory.read(144, 64)).filetype,
    );

    const open_ok = [_]u64{ 3, 0, 32, 6, abi.OFLAGS_CREAT, write_rights, 0, 0, 128 };
    try expectErrno(
        try invoke(table, "path_open", &open_ok, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    const fd = abi.readU32(try memory.read(128, 4));
    try testing.expectEqual(@as(u32, 4), fd);
    const stat_ok = [_]u64{ 3, abi.LOOKUPFLAGS_SYMLINK_FOLLOW, 32, 6, 144 };
    try expectErrno(
        try invoke(table, "path_filestat_get", &stat_ok, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    try testing.expectEqual(
        abi.FILETYPE_REGULAR_FILE,
        abi.decodeFilestat(try memory.read(144, 64)).filetype,
    );
    const close_ok = [_]u64{fd};
    try expectErrno(
        try invoke(table, "fd_close", &close_ok, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
}

test "poll_oneoff blocks only until the earliest clock is ready" {
    const io = testing.io;
    var caps: Capabilities = try .initIo(testing.allocator, io);
    defer caps.deinit();
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    const ms = std.time.ns_per_ms;
    try writeClockSub(&memory, 0, 0xAA, 20 * ms, 0);
    try writeClockSub(&memory, 48, 0xBB, 200 * ms, 0);
    const args = [_]u64{ 0, 128, 2, 224 };
    const start = Io.Timestamp.now(io, .awake).nanoseconds;
    try expectErrno(
        try invoke(table, "poll_oneoff", &args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    const elapsed = Io.Timestamp.now(io, .awake).nanoseconds - start;
    try testing.expect(elapsed < 150 * ms);
    try testing.expect(elapsed >= 15 * ms);
    try testing.expectEqual(@as(u32, 1), abi.readU32(try memory.read(224, 4)));
    const event = abi.decodeEvent(try memory.read(128, 32));
    try testing.expectEqual(@as(u64, 0xAA), event.userdata);
    try testing.expectEqual(@as(u16, 0), event.@"error");
    try testing.expectEqual(abi.EVENTTYPE_CLOCK, event.type);
}

test "poll_oneoff returns due zero-timeout clocks immediately" {
    const io = testing.io;
    var caps: Capabilities = try .initIo(testing.allocator, io);
    defer caps.deinit();
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    const ms = std.time.ns_per_ms;
    try writeClockSub(&memory, 0, 0x11, 0, 0);
    try writeClockSub(&memory, 48, 0x22, 200 * ms, 0);
    const args = [_]u64{ 0, 128, 2, 224 };
    const start = Io.Timestamp.now(io, .awake).nanoseconds;
    try expectErrno(
        try invoke(table, "poll_oneoff", &args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    const elapsed = Io.Timestamp.now(io, .awake).nanoseconds - start;
    try testing.expect(elapsed < 50 * ms);
    try testing.expectEqual(@as(u32, 1), abi.readU32(try memory.read(224, 4)));
    const event = abi.decodeEvent(try memory.read(128, 32));
    try testing.expectEqual(@as(u64, 0x11), event.userdata);
    try testing.expectEqual(@as(u16, 0), event.@"error");
}

test "poll_oneoff reports non-clock subscriptions immediately as ENOTSUP" {
    const io = testing.io;
    var caps: Capabilities = try .initIo(testing.allocator, io);
    defer caps.deinit();
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    const ms = std.time.ns_per_ms;
    try writeFdSub(&memory, 0, 0xCC, abi.EVENTTYPE_FD_READ, 0);
    try writeClockSub(&memory, 48, 0xDD, 500 * ms, 0);
    const args = [_]u64{ 0, 128, 2, 224 };
    const start = Io.Timestamp.now(io, .awake).nanoseconds;
    try expectErrno(
        try invoke(table, "poll_oneoff", &args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    const elapsed = Io.Timestamp.now(io, .awake).nanoseconds - start;
    try testing.expect(elapsed < 100 * ms);
    try testing.expectEqual(@as(u32, 1), abi.readU32(try memory.read(224, 4)));
    const event = abi.decodeEvent(try memory.read(128, 32));
    try testing.expectEqual(@as(u64, 0xCC), event.userdata);
    try testing.expectEqual(abi.ERRNO_NOTSUP, event.@"error");
    try testing.expectEqual(abi.EVENTTYPE_FD_READ, event.type);
}

test "poll_oneoff honors absolute and relative deadlines with a manual clock" {
    const io = testing.io;
    var caps: Capabilities = try .initIo(testing.allocator, io);
    defer caps.deinit();
    caps.setClock(1_000_000_000);
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    const ms = std.time.ns_per_ms;
    try writeClockSub(&memory, 0, 0x31, 10 * ms, 0);
    const future = 1_000_000_000 + 20 * ms;
    try writeClockSub(&memory, 48, 0x32, future, abi.SUBSCRIPTION_CLOCK_ABSTIME);
    const past = 1_000_000_000 - 5;
    try writeClockSub(&memory, 96, 0x33, past, abi.SUBSCRIPTION_CLOCK_ABSTIME);

    const args = [_]u64{ 0, 192, 3, 288 };
    try expectErrno(
        try invoke(table, "poll_oneoff", &args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    try testing.expectEqual(@as(u32, 1), abi.readU32(try memory.read(288, 4)));
    const event = abi.decodeEvent(try memory.read(192, 32));
    try testing.expectEqual(@as(u64, 0x33), event.userdata);

    try writeClockSub(&memory, 0, 0x41, 10 * ms, 0);
    try writeClockSub(&memory, 48, 0x42, future, abi.SUBSCRIPTION_CLOCK_ABSTIME);
    const args_two = [_]u64{ 0, 192, 2, 288 };
    const start = Io.Timestamp.now(io, .awake).nanoseconds;
    try expectErrno(
        try invoke(table, "poll_oneoff", &args_two, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    const elapsed = Io.Timestamp.now(io, .awake).nanoseconds - start;
    try testing.expect(elapsed < 100 * ms);
    try testing.expectEqual(@as(u32, 1), abi.readU32(try memory.read(288, 4)));
    const second = abi.decodeEvent(try memory.read(192, 32));
    try testing.expectEqual(@as(u64, 0x41), second.userdata);
}

fn buildWasiImportModule(
    gpa: Allocator,
    name: []const u8,
    params: []const Valtype,
    results: []const Valtype,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "\x00asm\x01\x00\x00\x00");

    // Type section (id 1): one function type.
    const type_len: u8 = @intCast(4 + params.len + results.len);
    try out.appendSlice(gpa, &.{ 1, type_len, 1, 0x60, @intCast(params.len) });
    for (params) |vt| try out.append(gpa, @backingInt(vt));
    try out.append(gpa, @intCast(results.len));
    for (results) |vt| try out.append(gpa, @backingInt(vt));

    // Import section (id 2): one function import from `wasi_snapshot_preview1`.
    const imp_len: u8 = @intCast(1 + 1 + module_name.len + 1 + name.len + 2);
    try out.appendSlice(gpa, &.{ 2, imp_len, 1, @intCast(module_name.len) });
    try out.appendSlice(gpa, module_name);
    try out.append(gpa, @intCast(name.len));
    try out.appendSlice(gpa, name);
    try out.appendSlice(gpa, &.{ 0x00, 0x00 });
    return out.toOwnedSlice(gpa);
}

test "wasi imports reject mismatched signatures at link time" {
    const gpa = testing.allocator;
    var caps: Capabilities = try .init(gpa);
    defer caps.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    const BadCase = struct {
        name: []const u8,
        params: []const Valtype,
        results: []const Valtype,
    };
    const bad_cases = [_]BadCase{
        .{ .name = "fd_write", .params = &.{}, .results = &.{.i32} },
        .{ .name = "fd_write", .params = &.{ .i64, .i32, .i32, .i32 }, .results = &.{.i32} },
        .{ .name = "fd_write", .params = &.{ .i32, .i32, .i32, .i32 }, .results = &.{.i64} },
        .{ .name = "fd_write", .params = &.{ .i32, .i32, .i32, .i32 }, .results = &.{} },
        .{
            .name = "fd_write",
            .params = &.{ .i32, .i32, .i32, .i32 },
            .results = &.{ .i32, .i32 },
        },
        .{ .name = "proc_exit", .params = &.{.i64}, .results = &.{} },
        .{ .name = "proc_exit", .params = &.{.i32}, .results = &.{.i32} },
    };

    for (bad_cases) |case| {
        const wire = try buildWasiImportModule(gpa, case.name, case.params, case.results);
        defer gpa.free(wire);
        var module: wasm.Module = try .compile(gpa, wire, .{});
        defer module.deinit();
        try testing.expectError(
            error.ImportTypeMismatch,
            wasm.Instance.spawn(gpa, &module, .{ .imports = table }),
        );
    }

    const ok_wire = try buildWasiImportModule(
        gpa,
        "fd_write",
        &.{ .i32, .i32, .i32, .i32 },
        &.{.i32},
    );
    defer gpa.free(ok_wire);
    var ok_module: wasm.Module = try .compile(gpa, ok_wire, .{});
    defer ok_module.deinit();
    var inst: wasm.Instance = try .spawn(gpa, &ok_module, .{ .imports = table });
    defer inst.deinit();
}

test "wasi handlers trap HostTrap instead of panicking on mismatched Call" {
    var caps: Capabilities = try .init(testing.allocator);
    defer caps.deinit();
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    const fd_write = findImport(table, "fd_write").?;
    const wrong_params = [_]Valtype{.i64};
    const wrong_results = [_]Valtype{.i64};
    const wrong_type: FuncType = .{ .params = &wrong_params, .results = &wrong_results };
    const wrong_args = [_]wasm.Value{.{ .i64 = 1 }};
    var call: Call = .init(&wrong_type, &wrong_args, &memory, @ptrCast(&preview), null);
    try testing.expectError(error.HostTrap, fd_write.func.?(&call));

    const proc_exit = findImport(table, "proc_exit").?;
    const bad_exit_params = [_]Valtype{.i64};
    const no_results: [0]Valtype = .{};
    const bad_exit_type: FuncType = .{ .params = &bad_exit_params, .results = &no_results };
    var exit_call: Call = .init(&bad_exit_type, &wrong_args, &memory, @ptrCast(&preview), null);
    try testing.expectError(error.HostTrap, proc_exit.func.?(&exit_call));
}

test "path_open validates output and cleans up host descriptors" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "target.txt", .data = "ok" });
    var path_buf: [256]u8 = undefined;
    const preopen_path = try std.mem.print(&path_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    var caps: Capabilities = try .initIo(testing.allocator, io);
    defer caps.deinit();
    try caps.addPreopen(preopen_path, .{ .read = true, .write = true });
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    try memory.write(0, "target.txt");
    try memory.write(32, "missing_dir/target.txt");

    const before_file = try tmp.dir.openFile(io, "target.txt", .{});
    const expected_fd = before_file.handle;
    before_file.close(io);

    // An invalid output pointer is rejected before a host file or descriptor is acquired.
    const fd_count_before_oob = caps.fds.items.len;
    const oob_open = [_]u64{ 3, 0, 0, 10, 0, abi.RIGHTS_FD_READ, 0, 0, 0x1_0000 };
    try testing.expectError(
        error.MemoryOutOfBounds,
        invoke(table, "path_open", &oob_open, &memory, @ptrCast(&preview)),
    );
    try testing.expectEqual(fd_count_before_oob, caps.fds.items.len);

    // Missing intermediate directory exercises splitParent error cleanup.
    const missing_open = [_]u64{ 3, 0, 32, 22, 0, abi.RIGHTS_FD_READ, 0, 0, 64 };
    try expectErrno(
        try invoke(table, "path_open", &missing_open, &memory, @ptrCast(&preview)),
        .NOENT,
    );

    // Fill every descriptor slot up to max_fds so allocFd fails with MFILE.
    for (caps.fds.items) |*slot| {
        if (slot.* == null) slot.* = Fd.standard(.stdin);
    }
    try caps.fds.ensureTotalCapacity(caps.gpa, Capabilities.max_fds);
    while (caps.fds.items.len < Capabilities.max_fds) {
        try caps.fds.append(caps.gpa, Fd.standard(.stdin));
    }
    const quota_open = [_]u64{ 3, 0, 0, 10, 0, abi.RIGHTS_FD_READ, 0, 0, 64 };
    try expectErrno(
        try invoke(table, "path_open", &quota_open, &memory, @ptrCast(&preview)),
        .MFILE,
    );

    if (builtin.os.tag != .windows) {
        const after_file = try tmp.dir.openFile(io, "target.txt", .{});
        defer after_file.close(io);
        try testing.expectEqual(expected_fd, after_file.handle);
    }
}

test "invalid directory removal and descendant rename return INVAL" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "dir", .default_dir);
    var path_buf: [256]u8 = undefined;
    const preopen_path = try std.mem.print(&path_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    var caps: Capabilities = try .initIo(testing.allocator, io);
    defer caps.deinit();
    try caps.addPreopen(preopen_path, .{ .read = true, .write = true });
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    try memory.write(0, ".");
    try memory.write(16, "dir/.");
    try memory.write(32, "dir");
    try memory.write(48, "dir/child");
    try memory.write(64, "other");

    const remove_root = [_]u64{ 3, 0, 1 };
    try expectErrno(
        try invoke(table, "path_remove_directory", &remove_root, &memory, @ptrCast(&preview)),
        .INVAL,
    );
    const remove_dot = [_]u64{ 3, 16, 5 };
    try expectErrno(
        try invoke(table, "path_remove_directory", &remove_dot, &memory, @ptrCast(&preview)),
        .INVAL,
    );
    const rename_into_child = [_]u64{ 3, 32, 3, 3, 48, 9 };
    try expectErrno(
        try invoke(table, "path_rename", &rename_into_child, &memory, @ptrCast(&preview)),
        .INVAL,
    );
    const rename_to_dot = [_]u64{ 3, 32, 3, 3, 16, 5 };
    try expectErrno(
        try invoke(table, "path_rename", &rename_to_dot, &memory, @ptrCast(&preview)),
        .INVAL,
    );
    const rename_from_dot = [_]u64{ 3, 16, 5, 3, 64, 5 };
    try expectErrno(
        try invoke(table, "path_rename", &rename_from_dot, &memory, @ptrCast(&preview)),
        .INVAL,
    );
    const rename_noop = [_]u64{ 3, 32, 3, 3, 32, 3 };
    try expectErrno(
        try invoke(table, "path_rename", &rename_noop, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );

    const stat = try tmp.dir.statFile(io, "dir", .{ .follow_symlinks = false });
    try testing.expectEqual(Io.File.Kind.directory, stat.kind);
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(io, "dir/child", .{ .follow_symlinks = false }),
    );
}

test "descendant rename rejects an aliased directory descriptor" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "dir", .default_dir);
    try tmp.dir.createDir(io, "dir/sub", .default_dir);
    var path_buf: [256]u8 = undefined;
    const preopen_path = try std.mem.print(&path_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    var caps: Capabilities = try .initIo(testing.allocator, io);
    defer caps.deinit();
    try caps.addPreopen(preopen_path, .{ .read = true, .write = true });
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    try memory.write(0, "dir");
    try memory.write(16, "dir/sub");
    try memory.write(32, "child");
    const open_sub = [_]u64{
        3, 0, 16, 7, abi.OFLAGS_DIRECTORY, abi.RIGHTS_PATH_RENAME_TARGET, 0, 0, 48,
    };
    try expectErrno(
        try invoke(table, "path_open", &open_sub, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    const sub_fd = abi.readU32(try memory.read(48, 4));
    const rename_through_alias = [_]u64{ 3, 0, 3, sub_fd, 32, 5 };
    try expectErrno(
        try invoke(table, "path_rename", &rename_through_alias, &memory, @ptrCast(&preview)),
        .INVAL,
    );

    const stat = try tmp.dir.statFile(io, "dir/sub", .{ .follow_symlinks = false });
    try testing.expectEqual(Io.File.Kind.directory, stat.kind);
}

test "directory rename succeeds into a shared-prefix destination" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "dir", .default_dir);
    try tmp.dir.createDir(io, "directory", .default_dir);
    var path_buf: [256]u8 = undefined;
    const preopen_path = try std.mem.print(&path_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    var caps: Capabilities = try .initIo(testing.allocator, io);
    defer caps.deinit();
    try caps.addPreopen(preopen_path, .{ .read = true, .write = true });
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    try memory.write(0, "dir");
    try memory.write(16, "directory/child");
    const rename_args = [_]u64{ 3, 0, 3, 3, 16, 15 };
    try expectErrno(
        try invoke(table, "path_rename", &rename_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );

    const stat = try tmp.dir.statFile(io, "directory/child", .{ .follow_symlinks = false });
    try testing.expectEqual(Io.File.Kind.directory, stat.kind);
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(io, "dir", .{ .follow_symlinks = false }),
    );
}

test "fd_readdir fills buffer on partial dirent header and paginates to EOF" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bbbbbbbbbb", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c", .data = "" });
    var path_buf: [256]u8 = undefined;
    const preopen_path = try std.mem.print(&path_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    var caps: Capabilities = try .initIo(testing.allocator, io);
    defer caps.deinit();
    try caps.addPreopen(preopen_path, .{ .read = true, .write = false });
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    // Buffer smaller than one 24-byte dirent must fill to buf_len, not return 0 (EOF).
    const tiny_args = [_]u64{ 3, 64, 16, 0, 0 };
    try expectErrno(
        try invoke(table, "fd_readdir", &tiny_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    try testing.expectEqual(@as(u32, 16), abi.readU32(try memory.read(0, 4)));

    // Paginate with a 36-byte buffer so every step hits a partial-header truncation.
    var cookie: u64 = 0;
    var seen: u8 = 0;
    var saw_full = false;
    var rounds: usize = 0;
    while (rounds < 10) : (rounds += 1) {
        const args = [_]u64{ 3, 64, 36, cookie, 0 };
        try expectErrno(
            try invoke(table, "fd_readdir", &args, &memory, @ptrCast(&preview)),
            .SUCCESS,
        );
        const used = abi.readU32(try memory.read(0, 4));
        if (used == 36) saw_full = true;
        const buf = try memory.read(64, used);
        var pos: usize = 0;
        while (pos + 24 <= buf.len) {
            const dirent = abi.decodeDirent(buf[pos..][0..24]);
            if (pos + 24 + dirent.namlen > buf.len) break;
            const name = buf[pos + 24 ..][0..dirent.namlen];
            if (std.mem.eql(u8, name, "a")) seen |= 1;
            if (std.mem.eql(u8, name, "bbbbbbbbbb")) seen |= 2;
            if (std.mem.eql(u8, name, "c")) seen |= 4;
            cookie = dirent.next;
            pos += 24 + dirent.namlen;
        }
        if (used < 36) break;
    }
    try testing.expect(saw_full);
    try testing.expectEqual(@as(u8, 0b111), seen);
}

test "fd_pread, fd_pwrite, fd_seek, fd_tell, and path_open enforce preview1 rights" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "data.txt", .data = "hello" });
    try tmp.dir.createDir(io, "sub", .default_dir);
    var path_buf: [256]u8 = undefined;
    const preopen_path = try std.mem.print(&path_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    var caps: Capabilities = try .initIo(testing.allocator, io);
    defer caps.deinit();
    try caps.addPreopen(preopen_path, .{ .read = true, .write = true });
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    try memory.write(0, "data.txt");
    try memory.write(16, "sub");
    try memory.write(32, "new.txt");

    // Open with READ | WRITE | TELL but without SEEK.
    const no_seek_rights = abi.RIGHTS_FD_READ | abi.RIGHTS_FD_WRITE | abi.RIGHTS_FD_TELL;
    const open_no_seek = [_]u64{ 3, 0, 0, 8, 0, no_seek_rights, 0, 0, 64 };
    try expectErrno(
        try invoke(table, "path_open", &open_no_seek, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    const fd_no_seek = abi.readU32(try memory.read(64, 4));

    var iov_buf: [8]u8 = undefined;
    abi.encodeIovec(&iov_buf, .{ .ptr = 128, .len = 4 });
    try memory.write(80, &iov_buf);
    const pread_no_seek = [_]u64{ fd_no_seek, 80, 1, 0, 96 };
    try expectErrno(
        try invoke(table, "fd_pread", &pread_no_seek, &memory, @ptrCast(&preview)),
        .NOTCAPABLE,
    );
    const pwrite_no_seek = [_]u64{ fd_no_seek, 80, 1, 0, 96 };
    try expectErrno(
        try invoke(table, "fd_pwrite", &pwrite_no_seek, &memory, @ptrCast(&preview)),
        .NOTCAPABLE,
    );
    // Non-zero seek requires FD_SEEK; CUR+0 is permitted by FD_TELL alone.
    const seek_set = [_]u64{ fd_no_seek, 1, abi.WHENCE_SET, 104 };
    try expectErrno(
        try invoke(table, "fd_seek", &seek_set, &memory, @ptrCast(&preview)),
        .NOTCAPABLE,
    );
    const seek_tell = [_]u64{ fd_no_seek, 0, abi.WHENCE_CUR, 104 };
    try expectErrno(
        try invoke(table, "fd_seek", &seek_tell, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    try testing.expectEqual(@as(u64, 0), abi.readU64(try memory.read(104, 8)));

    // Open with FD_SEEK only: FD_SEEK implies FD_TELL.
    const open_seek_only = [_]u64{ 3, 0, 0, 8, 0, abi.RIGHTS_FD_SEEK, 0, 0, 68 };
    try expectErrno(
        try invoke(table, "path_open", &open_seek_only, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    const fd_seek_only = abi.readU32(try memory.read(68, 4));
    const tell_args = [_]u64{ fd_seek_only, 104 };
    try expectErrno(
        try invoke(table, "fd_tell", &tell_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );

    // Positional stdio returns SPIPE before the FD_SEEK check; dirs return ISDIR.
    const pread_stdin = [_]u64{ 0, 80, 1, 0, 96 };
    try expectErrno(
        try invoke(table, "fd_pread", &pread_stdin, &memory, @ptrCast(&preview)),
        .SPIPE,
    );
    const pwrite_stdout = [_]u64{ 1, 80, 1, 0, 96 };
    try expectErrno(
        try invoke(table, "fd_pwrite", &pwrite_stdout, &memory, @ptrCast(&preview)),
        .SPIPE,
    );
    const pread_stdout = [_]u64{ 1, 80, 1, 0, 96 };
    try expectErrno(
        try invoke(table, "fd_pread", &pread_stdout, &memory, @ptrCast(&preview)),
        .NOTCAPABLE,
    );
    const pwrite_stdin = [_]u64{ 0, 80, 1, 0, 96 };
    try expectErrno(
        try invoke(table, "fd_pwrite", &pwrite_stdin, &memory, @ptrCast(&preview)),
        .NOTCAPABLE,
    );
    const pread_dir = [_]u64{ 3, 80, 1, 0, 96 };
    try expectErrno(
        try invoke(table, "fd_pread", &pread_dir, &memory, @ptrCast(&preview)),
        .ISDIR,
    );
    const pwrite_dir = [_]u64{ 3, 80, 1, 0, 96 };
    try expectErrno(
        try invoke(table, "fd_pwrite", &pwrite_dir, &memory, @ptrCast(&preview)),
        .ISDIR,
    );

    // OFLAGS_DIRECTORY combined with CREAT or TRUNC must fail with ISDIR.
    const dir_creat = [_]u64{
        3, 0, 16, 3, abi.OFLAGS_DIRECTORY | abi.OFLAGS_CREAT, abi.RIGHTS_FD_READ, 0, 0, 72,
    };
    try expectErrno(
        try invoke(table, "path_open", &dir_creat, &memory, @ptrCast(&preview)),
        .ISDIR,
    );

    // Stripping PATH_CREATE_FILE and PATH_FILESTAT_SET_SIZE blocks CREAT and TRUNC.
    const dir_rights = caps.fdAt(3).?.rights &
        ~(abi.RIGHTS_PATH_CREATE_FILE | abi.RIGHTS_PATH_FILESTAT_SET_SIZE);
    const strip_args = [_]u64{ 3, dir_rights, caps.fdAt(3).?.inheriting };
    try expectErrno(
        try invoke(table, "fd_fdstat_set_rights", &strip_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    const creat_denied = [_]u64{
        3, 0, 32, 7, abi.OFLAGS_CREAT, abi.RIGHTS_FD_WRITE, 0, 0, 72,
    };
    try expectErrno(
        try invoke(table, "path_open", &creat_denied, &memory, @ptrCast(&preview)),
        .NOTCAPABLE,
    );
    const trunc_denied = [_]u64{
        3, 0, 0, 8, abi.OFLAGS_TRUNC, abi.RIGHTS_FD_WRITE, 0, 0, 72,
    };
    try expectErrno(
        try invoke(table, "path_open", &trunc_denied, &memory, @ptrCast(&preview)),
        .NOTCAPABLE,
    );
}

test "trailing slashes enforce directory semantics on path operations" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f.txt", .data = "keep" });
    try tmp.dir.createDir(io, "sub", .default_dir);
    var path_buf: [256]u8 = undefined;
    const preopen_path = try std.mem.print(&path_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    var caps: Capabilities = try .initIo(testing.allocator, io);
    defer caps.deinit();
    try caps.addPreopen(preopen_path, .{ .read = true, .write = true });
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    try memory.write(0, "f.txt/");
    try memory.write(16, "sub/");
    try memory.write(32, "g.txt/");
    try memory.write(48, "f.txt");
    try memory.write(64, "g.txt");
    try memory.write(80, "sl/");

    const open_file_slash = [_]u64{ 3, 0, 0, 6, 0, abi.RIGHTS_FD_READ, 0, 0, 128 };
    try expectErrno(
        try invoke(table, "path_open", &open_file_slash, &memory, @ptrCast(&preview)),
        .NOTDIR,
    );
    const open_creat_slash = [_]u64{
        3, 0, 0, 6, abi.OFLAGS_CREAT, abi.RIGHTS_FD_WRITE, 0, 0, 128,
    };
    try expectErrno(
        try invoke(table, "path_open", &open_creat_slash, &memory, @ptrCast(&preview)),
        .NOTDIR,
    );
    const stat_file_slash = [_]u64{ 3, 0, 0, 6, 160 };
    try expectErrno(
        try invoke(table, "path_filestat_get", &stat_file_slash, &memory, @ptrCast(&preview)),
        .NOTDIR,
    );
    const unlink_file_slash = [_]u64{ 3, 0, 6 };
    try expectErrno(
        try invoke(table, "path_unlink_file", &unlink_file_slash, &memory, @ptrCast(&preview)),
        .NOTDIR,
    );
    const rename_src_slash = [_]u64{ 3, 0, 6, 3, 64, 5 };
    try expectErrno(
        try invoke(table, "path_rename", &rename_src_slash, &memory, @ptrCast(&preview)),
        .NOTDIR,
    );
    const rename_dst_slash = [_]u64{ 3, 48, 5, 3, 32, 6 };
    try expectErrno(
        try invoke(table, "path_rename", &rename_dst_slash, &memory, @ptrCast(&preview)),
        .NOTDIR,
    );
    const symlink_slash = [_]u64{ 48, 5, 3, 80, 3 };
    try expectErrno(
        try invoke(table, "path_symlink", &symlink_slash, &memory, @ptrCast(&preview)),
        .NOTDIR,
    );

    // Regular file must still be intact.
    var check_buf: [16]u8 = undefined;
    try testing.expectEqualStrings("keep", try tmp.dir.readFile(io, "f.txt", &check_buf));

    // Trailing slash on an actual directory works for open/stat and fails ISDIR for unlink.
    const open_dir_slash = [_]u64{ 3, 0, 16, 4, 0, abi.RIGHTS_FD_READ, 0, 0, 128 };
    try expectErrno(
        try invoke(table, "path_open", &open_dir_slash, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    const dir_fd = abi.readU32(try memory.read(128, 4));
    const close_dir = [_]u64{dir_fd};
    try expectErrno(
        try invoke(table, "fd_close", &close_dir, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    const stat_dir_slash = [_]u64{ 3, 0, 16, 4, 160 };
    try expectErrno(
        try invoke(table, "path_filestat_get", &stat_dir_slash, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    try testing.expectEqual(
        abi.FILETYPE_DIRECTORY,
        abi.decodeFilestat(try memory.read(160, 64)).filetype,
    );
    const unlink_dir_slash = [_]u64{ 3, 16, 4 };
    try expectErrno(
        try invoke(table, "path_unlink_file", &unlink_dir_slash, &memory, @ptrCast(&preview)),
        .ISDIR,
    );
}

test "poll_oneoff validates tags and clocks and emits on absolute realtime deadline" {
    const io = testing.io;
    var caps: Capabilities = try .initIo(testing.allocator, io);
    defer caps.deinit();
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    // Unknown subscription tag must fail with INVAL.
    var bad_tag: [48]u8 = undefined;
    abi.encodeSubscription(&bad_tag, .{
        .userdata = 1,
        .tag = 99,
        .u = .{ .fd_readwrite = .{ .fd = 0 } },
    });
    try memory.write(0, &bad_tag);
    const args_one = [_]u64{ 0, 128, 1, 224 };
    try expectErrno(
        try invoke(table, "poll_oneoff", &args_one, &memory, @ptrCast(&preview)),
        .INVAL,
    );

    // CPU-time clocks are invalid for poll_oneoff.
    var cpu_sub: [48]u8 = undefined;
    abi.encodeSubscription(&cpu_sub, .{
        .userdata = 2,
        .tag = abi.EVENTTYPE_CLOCK,
        .u = .{ .clock = .{
            .id = abi.CLOCKID_PROCESS_CPUTIME_ID,
            .timeout = 0,
            .precision = 0,
            .flags = 0,
        } },
    });
    try memory.write(0, &cpu_sub);
    try expectErrno(
        try invoke(table, "poll_oneoff", &args_one, &memory, @ptrCast(&preview)),
        .INVAL,
    );

    // Live absolute realtime deadline always emits at least 1 event.
    const now_real = caps.clockNow(abi.CLOCKID_REALTIME);
    var real_sub: [48]u8 = undefined;
    abi.encodeSubscription(&real_sub, .{
        .userdata = 0x55,
        .tag = abi.EVENTTYPE_CLOCK,
        .u = .{ .clock = .{
            .id = abi.CLOCKID_REALTIME,
            .timeout = now_real + 5 * std.time.ns_per_ms,
            .precision = 0,
            .flags = abi.SUBSCRIPTION_CLOCK_ABSTIME,
        } },
    });
    try memory.write(0, &real_sub);
    try expectErrno(
        try invoke(table, "poll_oneoff", &args_one, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    try testing.expectEqual(@as(u32, 1), abi.readU32(try memory.read(224, 4)));
    try testing.expectEqual(@as(u64, 0x55), abi.decodeEvent(try memory.read(128, 32)).userdata);
}

test "fd_fdstat_set_flags validates flags and rejects directories" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "x" });
    var path_buf: [256]u8 = undefined;
    const preopen_path = try std.mem.print(&path_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    var caps: Capabilities = try .initIo(testing.allocator, io);
    defer caps.deinit();
    try caps.addPreopen(preopen_path, .{ .read = true, .write = true });
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var preview: Preview1 = .init(&caps);
    const table = preview.imports();

    // Preopen directory rejects fd_fdstat_set_flags with ISDIR.
    const dir_set = [_]u64{ 3, abi.FDFLAGS_APPEND };
    try expectErrno(
        try invoke(table, "fd_fdstat_set_flags", &dir_set, &memory, @ptrCast(&preview)),
        .ISDIR,
    );

    try memory.write(0, "a.txt");
    const open_args = [_]u64{
        3, 0, 0, 5, 0, abi.RIGHTS_FD_READ | abi.RIGHTS_FD_FDSTAT_SET_FLAGS, 0, 0, 32,
    };
    try expectErrno(
        try invoke(table, "path_open", &open_args, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    const fd = abi.readU32(try memory.read(32, 4));

    // Unknown flag bits fail with INVAL; valid flags succeed.
    const bad_flags = [_]u64{ fd, 0x0020 };
    try expectErrno(
        try invoke(table, "fd_fdstat_set_flags", &bad_flags, &memory, @ptrCast(&preview)),
        .INVAL,
    );
    const ok_flags = [_]u64{ fd, abi.FDFLAGS_APPEND | abi.FDFLAGS_NONBLOCK };
    try expectErrno(
        try invoke(table, "fd_fdstat_set_flags", &ok_flags, &memory, @ptrCast(&preview)),
        .SUCCESS,
    );
    try testing.expectEqual(
        abi.FDFLAGS_APPEND | abi.FDFLAGS_NONBLOCK,
        caps.fdAt(fd).?.flags,
    );
}

test "writeStrings maps pointer wrap to MemoryOutOfBounds" {
    var memory: Memory = try .init(testing.allocator, 1, 1);
    defer memory.deinit();
    var a = [_]u8{'a'};
    var b = [_]u8{'b'};
    const strings = [_][]u8{ &a, &b };
    try testing.expectError(
        error.MemoryOutOfBounds,
        writeStrings(&memory, 0xFFFF_FFFC, 0, &strings),
    );
    try testing.expectError(
        error.MemoryOutOfBounds,
        writeStrings(&memory, 0, 0xFFFF_FFFF, &strings),
    );
}
