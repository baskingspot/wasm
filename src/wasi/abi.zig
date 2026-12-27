//! WASI snapshot preview1 ABI constants, types, and wire encoding helpers.
//!
//! All struct layouts are wasm32 guest memory layouts: pointers and lengths are
//! fixed-width 32-bit integers (never host `usize`), and values are encoded
//! little-endian.

const std = @import("std");

// ---------------------------------------------------------------------------
// Scalar typedefs (wasm32 sizes)
// ---------------------------------------------------------------------------

pub const errno_t = u16;
pub const fd_t = u32;
pub const filesize_t = u64;
pub const filedelta_t = i64;
pub const timestamp_t = u64;
pub const dircookie_t = u64;
pub const device_t = u64;
pub const inode_t = u64;
pub const linkcount_t = u64;
pub const dirnamlen_t = u32;
pub const userdata_t = u64;
pub const exitcode_t = u32;
pub const rights_t = u64;
pub const eventrwflags_t = u16;
pub const subclockflags_t = u16;
pub const riflags_t = u16;
pub const roflags_t = u16;
pub const siflags_t = u16;
pub const fdflags_t = u16;
pub const oflags_t = u16;
pub const lookupflags_t = u32;
pub const fstflags_t = u16;
pub const sdflags_t = u8;

// WASI ABI constant names are uppercase; keep them verbatim.
// ziglint-ignore-start: Z006
pub const DIRCOOKIE_START: dircookie_t = 0;

// ---------------------------------------------------------------------------
// Errno
// ---------------------------------------------------------------------------

pub const Errno = enum(u16) {
    SUCCESS = 0,
    @"2BIG" = 1,
    ACCES = 2,
    ADDRINUSE = 3,
    ADDRNOTAVAIL = 4,
    AFNOSUPPORT = 5,
    /// This is also the error code used for `WOULDBLOCK`.
    AGAIN = 6,
    ALREADY = 7,
    BADF = 8,
    BADMSG = 9,
    BUSY = 10,
    CANCELED = 11,
    CHILD = 12,
    CONNABORTED = 13,
    CONNREFUSED = 14,
    CONNRESET = 15,
    DEADLK = 16,
    DESTADDRREQ = 17,
    DOM = 18,
    DQUOT = 19,
    EXIST = 20,
    FAULT = 21,
    FBIG = 22,
    HOSTUNREACH = 23,
    IDRM = 24,
    ILSEQ = 25,
    INPROGRESS = 26,
    INTR = 27,
    INVAL = 28,
    IO = 29,
    ISCONN = 30,
    ISDIR = 31,
    LOOP = 32,
    MFILE = 33,
    MLINK = 34,
    MSGSIZE = 35,
    MULTIHOP = 36,
    NAMETOOLONG = 37,
    NETDOWN = 38,
    NETRESET = 39,
    NETUNREACH = 40,
    NFILE = 41,
    NOBUFS = 42,
    NODEV = 43,
    NOENT = 44,
    NOEXEC = 45,
    NOLCK = 46,
    NOLINK = 47,
    NOMEM = 48,
    NOMSG = 49,
    NOPROTOOPT = 50,
    NOSPC = 51,
    NOSYS = 52,
    NOTCONN = 53,
    NOTDIR = 54,
    NOTEMPTY = 55,
    NOTRECOVERABLE = 56,
    NOTSOCK = 57,
    /// This is also the code used for `NOTSUP`.
    OPNOTSUPP = 58,
    NOTTY = 59,
    NXIO = 60,
    OVERFLOW = 61,
    OWNERDEAD = 62,
    PERM = 63,
    PIPE = 64,
    PROTO = 65,
    PROTONOSUPPORT = 66,
    PROTOTYPE = 67,
    RANGE = 68,
    ROFS = 69,
    SPIPE = 70,
    SRCH = 71,
    STALE = 72,
    TIMEDOUT = 73,
    TXTBSY = 74,
    XDEV = 75,
    NOTCAPABLE = 76,
    _,
};

/// Alias for the WASI spec `NOTSUP` (shared numeric value with `OPNOTSUPP`).
pub const ERRNO_NOTSUP: errno_t = @backingInt(Errno.OPNOTSUPP);

// ---------------------------------------------------------------------------
// Rights
// ---------------------------------------------------------------------------

pub const RIGHTS_FD_DATASYNC: rights_t = 1 << 0;
pub const RIGHTS_FD_READ: rights_t = 1 << 1;
pub const RIGHTS_FD_SEEK: rights_t = 1 << 2;
pub const RIGHTS_FD_FDSTAT_SET_FLAGS: rights_t = 1 << 3;
pub const RIGHTS_FD_SYNC: rights_t = 1 << 4;
pub const RIGHTS_FD_TELL: rights_t = 1 << 5;
pub const RIGHTS_FD_WRITE: rights_t = 1 << 6;
pub const RIGHTS_FD_ADVISE: rights_t = 1 << 7;
pub const RIGHTS_FD_ALLOCATE: rights_t = 1 << 8;
pub const RIGHTS_PATH_CREATE_DIRECTORY: rights_t = 1 << 9;
pub const RIGHTS_PATH_CREATE_FILE: rights_t = 1 << 10;
pub const RIGHTS_PATH_LINK_SOURCE: rights_t = 1 << 11;
pub const RIGHTS_PATH_LINK_TARGET: rights_t = 1 << 12;
pub const RIGHTS_PATH_OPEN: rights_t = 1 << 13;
pub const RIGHTS_FD_READDIR: rights_t = 1 << 14;
pub const RIGHTS_PATH_READLINK: rights_t = 1 << 15;
pub const RIGHTS_PATH_RENAME_SOURCE: rights_t = 1 << 16;
pub const RIGHTS_PATH_RENAME_TARGET: rights_t = 1 << 17;
pub const RIGHTS_PATH_FILESTAT_GET: rights_t = 1 << 18;
pub const RIGHTS_PATH_FILESTAT_SET_SIZE: rights_t = 1 << 19;
pub const RIGHTS_PATH_FILESTAT_SET_TIMES: rights_t = 1 << 20;
pub const RIGHTS_FD_FILESTAT_GET: rights_t = 1 << 21;
pub const RIGHTS_FD_FILESTAT_SET_SIZE: rights_t = 1 << 22;
pub const RIGHTS_FD_FILESTAT_SET_TIMES: rights_t = 1 << 23;
pub const RIGHTS_PATH_SYMLINK: rights_t = 1 << 24;
pub const RIGHTS_PATH_REMOVE_DIRECTORY: rights_t = 1 << 25;
pub const RIGHTS_PATH_UNLINK_FILE: rights_t = 1 << 26;
pub const RIGHTS_POLL_FD_READWRITE: rights_t = 1 << 27;
pub const RIGHTS_SOCK_SHUTDOWN: rights_t = 1 << 28;
pub const RIGHTS_SOCK_ACCEPT: rights_t = 1 << 29;

// ---------------------------------------------------------------------------
// Enums
// ---------------------------------------------------------------------------

pub const filetype_t = enum(u8) {
    UNKNOWN = 0,
    BLOCK_DEVICE = 1,
    CHARACTER_DEVICE = 2,
    DIRECTORY = 3,
    REGULAR_FILE = 4,
    SOCKET_DGRAM = 5,
    SOCKET_STREAM = 6,
    SYMBOLIC_LINK = 7,
    _,
};

pub const FILETYPE_UNKNOWN: u8 = 0;
pub const FILETYPE_BLOCK_DEVICE: u8 = 1;
pub const FILETYPE_CHARACTER_DEVICE: u8 = 2;
pub const FILETYPE_DIRECTORY: u8 = 3;
pub const FILETYPE_REGULAR_FILE: u8 = 4;
pub const FILETYPE_SOCKET_DGRAM: u8 = 5;
pub const FILETYPE_SOCKET_STREAM: u8 = 6;
pub const FILETYPE_SYMBOLIC_LINK: u8 = 7;

pub const whence_t = enum(u8) {
    SET = 0,
    CUR = 1,
    END = 2,
};

pub const WHENCE_SET: u8 = 0;
pub const WHENCE_CUR: u8 = 1;
pub const WHENCE_END: u8 = 2;

pub const clockid_t = enum(u32) {
    REALTIME = 0,
    MONOTONIC = 1,
    PROCESS_CPUTIME_ID = 2,
    THREAD_CPUTIME_ID = 3,
};

pub const CLOCKID_REALTIME: u32 = 0;
pub const CLOCKID_MONOTONIC: u32 = 1;
pub const CLOCKID_PROCESS_CPUTIME_ID: u32 = 2;
pub const CLOCKID_THREAD_CPUTIME_ID: u32 = 3;

pub const advice_t = enum(u8) {
    NORMAL = 0,
    SEQUENTIAL = 1,
    RANDOM = 2,
    WILLNEED = 3,
    DONTNEED = 4,
    NOREUSE = 5,
};

pub const ADVICE_NORMAL: u8 = 0;
pub const ADVICE_SEQUENTIAL: u8 = 1;
pub const ADVICE_RANDOM: u8 = 2;
pub const ADVICE_WILLNEED: u8 = 3;
pub const ADVICE_DONTNEED: u8 = 4;
pub const ADVICE_NOREUSE: u8 = 5;

pub const preopentype_t = enum(u8) {
    DIR = 0,
};

pub const PREOPENTYPE_DIR: u8 = 0;

pub const eventtype_t = enum(u8) {
    CLOCK = 0,
    FD_READ = 1,
    FD_WRITE = 2,
};

pub const EVENTTYPE_CLOCK: u8 = 0;
pub const EVENTTYPE_FD_READ: u8 = 1;
pub const EVENTTYPE_FD_WRITE: u8 = 2;

// ---------------------------------------------------------------------------
// Flag constants
// ---------------------------------------------------------------------------

pub const FDFLAGS_APPEND: fdflags_t = 1 << 0;
pub const FDFLAGS_DSYNC: fdflags_t = 1 << 1;
pub const FDFLAGS_NONBLOCK: fdflags_t = 1 << 2;
pub const FDFLAGS_RSYNC: fdflags_t = 1 << 3;
pub const FDFLAGS_SYNC: fdflags_t = 1 << 4;

pub const OFLAGS_CREAT: oflags_t = 1 << 0;
pub const OFLAGS_DIRECTORY: oflags_t = 1 << 1;
pub const OFLAGS_EXCL: oflags_t = 1 << 2;
pub const OFLAGS_TRUNC: oflags_t = 1 << 3;

pub const LOOKUPFLAGS_SYMLINK_FOLLOW: lookupflags_t = 1 << 0;

pub const FSTFLAGS_ATIM: fstflags_t = 1 << 0;
pub const FSTFLAGS_ATIM_NOW: fstflags_t = 1 << 1;
pub const FSTFLAGS_MTIM: fstflags_t = 1 << 2;
pub const FSTFLAGS_MTIM_NOW: fstflags_t = 1 << 3;

pub const EVENT_FD_READWRITE_HANGUP: eventrwflags_t = 0x0001;

pub const SUBSCRIPTION_CLOCK_ABSTIME: subclockflags_t = 0x0001;

pub const RIFLAGS_RECV_PEEK: riflags_t = 0x0001;
pub const RIFLAGS_RECV_WAITALL: riflags_t = 0x0002;

pub const ROFLAGS_RECV_DATA_TRUNCATED: roflags_t = 0x0001;

pub const SDFLAGS_RD: sdflags_t = 1 << 0;
pub const SDFLAGS_WR: sdflags_t = 1 << 1;
// ziglint-ignore-end: Z006

// ---------------------------------------------------------------------------
// Fixed-layout guest structs
// ---------------------------------------------------------------------------

/// 8 bytes: `{ ptr: u32, len: u32 }`.
pub const Iovec = extern struct {
    ptr: u32,
    len: u32,
};

/// 8 bytes: `{ ptr: u32, len: u32 }`.
pub const Ciovec = extern struct {
    ptr: u32,
    len: u32,
};

/// 24 bytes: `{ filetype: u8, flags: u16, rights_base: u64, rights_inheriting: u64 }`.
pub const Fdstat = extern struct {
    filetype: u8,
    flags: u16,
    rights_base: u64,
    rights_inheriting: u64,
};

/// 64 bytes.
pub const Filestat = extern struct {
    dev: u64,
    ino: u64,
    filetype: u8,
    nlink: u64,
    size: u64,
    atim: u64,
    mtim: u64,
    ctim: u64,
};

/// 8 bytes: `{ tag: u8, name_len: u32 }`.
pub const Prestat = extern struct {
    tag: u8,
    name_len: u32,
};

/// 24 bytes: `{ next: u64, ino: u64, namlen: u32, filetype: u8 }`.
pub const Dirent = extern struct {
    next: u64,
    ino: u64,
    namlen: u32,
    filetype: u8,
};

/// 32 bytes: `{ id: u32, timeout: u64, precision: u64, flags: u16 }`.
pub const SubscriptionClock = extern struct {
    id: u32,
    timeout: u64,
    precision: u64,
    flags: u16,
};

/// 4 bytes in the spec; padded to 32 bytes inside `SubscriptionPayload`.
pub const SubscriptionFdReadwrite = extern struct {
    fd: u32,
};

pub const SubscriptionPayload = extern union {
    clock: SubscriptionClock,
    fd_readwrite: SubscriptionFdReadwrite,
};

/// 48 bytes: userdata at 0, tag at 8, payload at 16.
pub const Subscription = extern struct {
    userdata: u64,
    tag: u8,
    u: SubscriptionPayload,
};

/// 16 bytes: `{ nbytes: u64, flags: u16 }`.
pub const EventFdReadwrite = extern struct {
    nbytes: u64,
    flags: u16,
};

/// 32 bytes.
pub const Event = extern struct {
    userdata: u64,
    @"error": u16,
    type: u8,
    fd_readwrite: EventFdReadwrite,
};

// Spec-style aliases.
pub const iovec_t = Iovec;
pub const ciovec_t = Ciovec;
pub const fdstat_t = Fdstat;
pub const filestat_t = Filestat;
pub const prestat_t = Prestat;
pub const dirent_t = Dirent;
pub const subscription_clock_t = SubscriptionClock;
pub const subscription_fd_readwrite_t = SubscriptionFdReadwrite;
pub const subscription_u_t = SubscriptionPayload;
pub const subscription_t = Subscription;
pub const eventfdreadwrite_t = EventFdReadwrite;
pub const event_t = Event;

comptime {
    std.debug.assert(@sizeOf(Iovec) == 8);
    std.debug.assert(@sizeOf(Ciovec) == 8);
    std.debug.assert(@sizeOf(Fdstat) == 24);
    std.debug.assert(@sizeOf(Filestat) == 64);
    std.debug.assert(@sizeOf(Prestat) == 8);
    std.debug.assert(@sizeOf(Dirent) == 24);
    std.debug.assert(@sizeOf(SubscriptionClock) == 32);
    std.debug.assert(@sizeOf(Subscription) == 48);
    std.debug.assert(@sizeOf(EventFdReadwrite) == 16);
    std.debug.assert(@sizeOf(Event) == 32);
}

// ---------------------------------------------------------------------------
// Little-endian read/write helpers
// ---------------------------------------------------------------------------

pub fn readU16(bytes: []const u8) u16 {
    return @as(u16, bytes[0]) |
        (@as(u16, bytes[1]) << 8);
}

pub fn writeU16(buf: []u8, value: u16) void {
    buf[0] = @truncate(value);
    buf[1] = @truncate(value >> 8);
}

pub fn readU32(bytes: []const u8) u32 {
    return @as(u32, bytes[0]) |
        (@as(u32, bytes[1]) << 8) |
        (@as(u32, bytes[2]) << 16) |
        (@as(u32, bytes[3]) << 24);
}

pub fn writeU32(buf: []u8, value: u32) void {
    buf[0] = @truncate(value);
    buf[1] = @truncate(value >> 8);
    buf[2] = @truncate(value >> 16);
    buf[3] = @truncate(value >> 24);
}

pub fn readU64(bytes: []const u8) u64 {
    return @as(u64, readU32(bytes[0..4])) |
        (@as(u64, readU32(bytes[4..8])) << 32);
}

pub fn writeU64(buf: []u8, value: u64) void {
    writeU32(buf[0..4], @truncate(value));
    writeU32(buf[4..8], @truncate(value >> 32));
}

pub fn decodeIovec(bytes: []const u8) Iovec {
    return .{
        .ptr = readU32(bytes[0..4]),
        .len = readU32(bytes[4..8]),
    };
}

pub fn encodeIovec(buf: []u8, value: Iovec) void {
    writeU32(buf[0..4], value.ptr);
    writeU32(buf[4..8], value.len);
}

pub fn decodeCiovec(bytes: []const u8) Ciovec {
    return .{
        .ptr = readU32(bytes[0..4]),
        .len = readU32(bytes[4..8]),
    };
}

pub fn encodeCiovec(buf: []u8, value: Ciovec) void {
    writeU32(buf[0..4], value.ptr);
    writeU32(buf[4..8], value.len);
}

pub fn decodeFdstat(bytes: []const u8) Fdstat {
    return .{
        .filetype = bytes[0],
        .flags = readU16(bytes[2..4]),
        .rights_base = readU64(bytes[8..16]),
        .rights_inheriting = readU64(bytes[16..24]),
    };
}

pub fn encodeFdstat(buf: []u8, value: Fdstat) void {
    @memset(buf[0..24], 0);
    buf[0] = value.filetype;
    writeU16(buf[2..4], value.flags);
    writeU64(buf[8..16], value.rights_base);
    writeU64(buf[16..24], value.rights_inheriting);
}

pub fn decodeFilestat(bytes: []const u8) Filestat {
    return .{
        .dev = readU64(bytes[0..8]),
        .ino = readU64(bytes[8..16]),
        .filetype = bytes[16],
        .nlink = readU64(bytes[24..32]),
        .size = readU64(bytes[32..40]),
        .atim = readU64(bytes[40..48]),
        .mtim = readU64(bytes[48..56]),
        .ctim = readU64(bytes[56..64]),
    };
}

pub fn encodeFilestat(buf: []u8, value: Filestat) void {
    @memset(buf[0..64], 0);
    writeU64(buf[0..8], value.dev);
    writeU64(buf[8..16], value.ino);
    buf[16] = value.filetype;
    writeU64(buf[24..32], value.nlink);
    writeU64(buf[32..40], value.size);
    writeU64(buf[40..48], value.atim);
    writeU64(buf[48..56], value.mtim);
    writeU64(buf[56..64], value.ctim);
}

pub fn decodePrestat(bytes: []const u8) Prestat {
    return .{
        .tag = bytes[0],
        .name_len = readU32(bytes[4..8]),
    };
}

pub fn encodePrestat(buf: []u8, value: Prestat) void {
    @memset(buf[0..8], 0);
    buf[0] = value.tag;
    writeU32(buf[4..8], value.name_len);
}

pub fn decodeDirent(bytes: []const u8) Dirent {
    return .{
        .next = readU64(bytes[0..8]),
        .ino = readU64(bytes[8..16]),
        .namlen = readU32(bytes[16..20]),
        .filetype = bytes[20],
    };
}

pub fn encodeDirent(buf: []u8, value: Dirent) void {
    @memset(buf[0..24], 0);
    writeU64(buf[0..8], value.next);
    writeU64(buf[8..16], value.ino);
    writeU32(buf[16..20], value.namlen);
    buf[20] = value.filetype;
}

pub fn decodeSubscription(bytes: []const u8) Subscription {
    const tag = bytes[8];
    const u: SubscriptionPayload = if (tag == EVENTTYPE_CLOCK) .{
        .clock = .{
            .id = readU32(bytes[16..20]),
            .timeout = readU64(bytes[24..32]),
            .precision = readU64(bytes[32..40]),
            .flags = readU16(bytes[40..42]),
        },
    } else .{
        .fd_readwrite = .{
            .fd = readU32(bytes[16..20]),
        },
    };
    return .{
        .userdata = readU64(bytes[0..8]),
        .tag = tag,
        .u = u,
    };
}

pub fn encodeSubscription(buf: []u8, value: Subscription) void {
    @memset(buf[0..48], 0);
    writeU64(buf[0..8], value.userdata);
    buf[8] = value.tag;
    if (value.tag == EVENTTYPE_CLOCK) {
        const clock = value.u.clock;
        writeU32(buf[16..20], clock.id);
        writeU64(buf[24..32], clock.timeout);
        writeU64(buf[32..40], clock.precision);
        writeU16(buf[40..42], clock.flags);
    } else {
        writeU32(buf[16..20], value.u.fd_readwrite.fd);
    }
}

pub fn decodeEvent(bytes: []const u8) Event {
    return .{
        .userdata = readU64(bytes[0..8]),
        .@"error" = readU16(bytes[8..10]),
        .type = bytes[10],
        .fd_readwrite = .{
            .nbytes = readU64(bytes[16..24]),
            .flags = readU16(bytes[24..26]),
        },
    };
}

pub fn encodeEvent(buf: []u8, value: Event) void {
    @memset(buf[0..32], 0);
    writeU64(buf[0..8], value.userdata);
    writeU16(buf[8..10], value.@"error");
    buf[10] = value.type;
    writeU64(buf[16..24], value.fd_readwrite.nbytes);
    writeU16(buf[24..26], value.fd_readwrite.flags);
}

// ---------------------------------------------------------------------------
// wasi_snapshot_preview1 function signatures
// ---------------------------------------------------------------------------

pub const Val = enum(u8) {
    i32,
    i64,
};

pub const FuncSig = struct {
    name: []const u8,
    params: []const Val,
    results: []const Val,
};

const err = &[_]Val{.i32};

pub const funcs: []const FuncSig = &.{
    .{ .name = "args_get", .params = &.{ .i32, .i32 }, .results = err },
    .{ .name = "args_sizes_get", .params = &.{ .i32, .i32 }, .results = err },
    .{ .name = "clock_res_get", .params = &.{ .i32, .i32 }, .results = err },
    .{ .name = "clock_time_get", .params = &.{ .i32, .i64, .i32 }, .results = err },
    .{ .name = "environ_get", .params = &.{ .i32, .i32 }, .results = err },
    .{ .name = "environ_sizes_get", .params = &.{ .i32, .i32 }, .results = err },
    .{ .name = "fd_advise", .params = &.{ .i32, .i64, .i64, .i32 }, .results = err },
    .{ .name = "fd_allocate", .params = &.{ .i32, .i64, .i64 }, .results = err },
    .{ .name = "fd_close", .params = &.{.i32}, .results = err },
    .{ .name = "fd_datasync", .params = &.{.i32}, .results = err },
    .{ .name = "fd_pread", .params = &.{ .i32, .i32, .i32, .i64, .i32 }, .results = err },
    .{ .name = "fd_pwrite", .params = &.{ .i32, .i32, .i32, .i64, .i32 }, .results = err },
    .{ .name = "fd_read", .params = &.{ .i32, .i32, .i32, .i32 }, .results = err },
    .{ .name = "fd_readdir", .params = &.{ .i32, .i32, .i32, .i64, .i32 }, .results = err },
    .{ .name = "fd_renumber", .params = &.{ .i32, .i32 }, .results = err },
    .{ .name = "fd_seek", .params = &.{ .i32, .i64, .i32, .i32 }, .results = err },
    .{ .name = "fd_sync", .params = &.{.i32}, .results = err },
    .{ .name = "fd_tell", .params = &.{ .i32, .i32 }, .results = err },
    .{ .name = "fd_write", .params = &.{ .i32, .i32, .i32, .i32 }, .results = err },
    .{ .name = "fd_fdstat_get", .params = &.{ .i32, .i32 }, .results = err },
    .{ .name = "fd_fdstat_set_flags", .params = &.{ .i32, .i32 }, .results = err },
    .{ .name = "fd_fdstat_set_rights", .params = &.{ .i32, .i64, .i64 }, .results = err },
    .{ .name = "fd_filestat_get", .params = &.{ .i32, .i32 }, .results = err },
    .{ .name = "fd_filestat_set_size", .params = &.{ .i32, .i64 }, .results = err },
    .{ .name = "fd_filestat_set_times", .params = &.{ .i32, .i64, .i64, .i32 }, .results = err },
    .{ .name = "fd_prestat_get", .params = &.{ .i32, .i32 }, .results = err },
    .{ .name = "fd_prestat_dir_name", .params = &.{ .i32, .i32, .i32 }, .results = err },
    .{ .name = "path_create_directory", .params = &.{ .i32, .i32, .i32 }, .results = err },
    .{ .name = "path_filestat_get", .params = &.{ .i32, .i32, .i32, .i32, .i32 }, .results = err },
    .{
        .name = "path_filestat_set_times",
        .params = &.{ .i32, .i32, .i32, .i32, .i64, .i64, .i32 },
        .results = err,
    },
    .{
        .name = "path_link",
        .params = &.{ .i32, .i32, .i32, .i32, .i32, .i32, .i32 },
        .results = err,
    },
    .{
        .name = "path_open",
        .params = &.{ .i32, .i32, .i32, .i32, .i32, .i64, .i64, .i32, .i32 },
        .results = err,
    },
    .{
        .name = "path_readlink",
        .params = &.{ .i32, .i32, .i32, .i32, .i32, .i32 },
        .results = err,
    },
    .{ .name = "path_remove_directory", .params = &.{ .i32, .i32, .i32 }, .results = err },
    .{ .name = "path_rename", .params = &.{ .i32, .i32, .i32, .i32, .i32, .i32 }, .results = err },
    .{ .name = "path_symlink", .params = &.{ .i32, .i32, .i32, .i32, .i32 }, .results = err },
    .{ .name = "path_unlink_file", .params = &.{ .i32, .i32, .i32 }, .results = err },
    .{ .name = "poll_oneoff", .params = &.{ .i32, .i32, .i32, .i32 }, .results = err },
    .{ .name = "proc_exit", .params = &.{.i32}, .results = &.{} },
    .{ .name = "random_get", .params = &.{ .i32, .i32 }, .results = err },
    .{ .name = "sched_yield", .params = &.{}, .results = err },
    .{ .name = "sock_accept", .params = &.{ .i32, .i32, .i32 }, .results = err },
    .{ .name = "sock_recv", .params = &.{ .i32, .i32, .i32, .i32, .i32, .i32 }, .results = err },
    .{ .name = "sock_send", .params = &.{ .i32, .i32, .i32, .i32, .i32 }, .results = err },
    .{ .name = "sock_shutdown", .params = &.{ .i32, .i32 }, .results = err },
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "struct sizes" {
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Iovec));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Ciovec));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(Fdstat));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(Filestat));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Prestat));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(Dirent));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(SubscriptionClock));
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(Subscription));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(EventFdReadwrite));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(Event));
}

test "struct offsets" {
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(Fdstat, "filetype"));
    try std.testing.expectEqual(@as(usize, 2), @offsetOf(Fdstat, "flags"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(Fdstat, "rights_base"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(Fdstat, "rights_inheriting"));

    try std.testing.expectEqual(@as(usize, 0), @offsetOf(Filestat, "dev"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(Filestat, "ino"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(Filestat, "filetype"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(Filestat, "nlink"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(Filestat, "size"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(Filestat, "atim"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(Filestat, "mtim"));
    try std.testing.expectEqual(@as(usize, 56), @offsetOf(Filestat, "ctim"));

    try std.testing.expectEqual(@as(usize, 0), @offsetOf(Prestat, "tag"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(Prestat, "name_len"));

    try std.testing.expectEqual(@as(usize, 0), @offsetOf(Dirent, "next"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(Dirent, "ino"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(Dirent, "namlen"));
    try std.testing.expectEqual(@as(usize, 20), @offsetOf(Dirent, "filetype"));

    try std.testing.expectEqual(@as(usize, 0), @offsetOf(Subscription, "userdata"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(Subscription, "tag"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(Subscription, "u"));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(SubscriptionClock, "id"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(SubscriptionClock, "timeout"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(SubscriptionClock, "precision"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(SubscriptionClock, "flags"));

    try std.testing.expectEqual(@as(usize, 0), @offsetOf(Event, "userdata"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(Event, "error"));
    try std.testing.expectEqual(@as(usize, 10), @offsetOf(Event, "type"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(Event, "fd_readwrite"));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(EventFdReadwrite, "nbytes"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(EventFdReadwrite, "flags"));
}

test "errno values" {
    try std.testing.expectEqual(@as(usize, 2), @sizeOf(errno_t));
    try std.testing.expectEqual(@as(u16, 0), @backingInt(Errno.SUCCESS));
    try std.testing.expectEqual(@as(u16, 1), @backingInt(Errno.@"2BIG"));
    try std.testing.expectEqual(@as(u16, 6), @backingInt(Errno.AGAIN));
    try std.testing.expectEqual(@as(u16, 8), @backingInt(Errno.BADF));
    try std.testing.expectEqual(@as(u16, 20), @backingInt(Errno.EXIST));
    try std.testing.expectEqual(@as(u16, 28), @backingInt(Errno.INVAL));
    try std.testing.expectEqual(@as(u16, 31), @backingInt(Errno.ISDIR));
    try std.testing.expectEqual(@as(u16, 44), @backingInt(Errno.NOENT));
    try std.testing.expectEqual(@as(u16, 48), @backingInt(Errno.NOMEM));
    try std.testing.expectEqual(@as(u16, 58), @backingInt(Errno.OPNOTSUPP));
    try std.testing.expectEqual(@as(u16, 58), ERRNO_NOTSUP);
    try std.testing.expectEqual(@as(u16, 76), @backingInt(Errno.NOTCAPABLE));
}

test "rights values" {
    try std.testing.expectEqual(@as(u64, 1), RIGHTS_FD_DATASYNC);
    try std.testing.expectEqual(@as(u64, 2), RIGHTS_FD_READ);
    try std.testing.expectEqual(@as(u64, 4), RIGHTS_FD_SEEK);
    try std.testing.expectEqual(@as(u64, 8), RIGHTS_FD_FDSTAT_SET_FLAGS);
    try std.testing.expectEqual(@as(u64, 16), RIGHTS_FD_SYNC);
    try std.testing.expectEqual(@as(u64, 32), RIGHTS_FD_TELL);
    try std.testing.expectEqual(@as(u64, 64), RIGHTS_FD_WRITE);
    try std.testing.expectEqual(@as(u64, 8192), RIGHTS_PATH_OPEN);
    try std.testing.expectEqual(@as(u64, 16384), RIGHTS_FD_READDIR);
    try std.testing.expectEqual(@as(u64, 134217728), RIGHTS_POLL_FD_READWRITE);
    try std.testing.expectEqual(@as(u64, 268435456), RIGHTS_SOCK_SHUTDOWN);
    try std.testing.expectEqual(@as(u64, 536870912), RIGHTS_SOCK_ACCEPT);
}

test "flag and enum values" {
    try std.testing.expectEqual(@as(u16, 1), FDFLAGS_APPEND);
    try std.testing.expectEqual(@as(u16, 16), FDFLAGS_SYNC);
    try std.testing.expectEqual(@as(u16, 1), OFLAGS_CREAT);
    try std.testing.expectEqual(@as(u16, 8), OFLAGS_TRUNC);
    try std.testing.expectEqual(@as(u32, 1), LOOKUPFLAGS_SYMLINK_FOLLOW);
    try std.testing.expectEqual(@as(u16, 1), FSTFLAGS_ATIM);
    try std.testing.expectEqual(@as(u16, 8), FSTFLAGS_MTIM_NOW);
    try std.testing.expectEqual(@as(u8, 0), @backingInt(whence_t.SET));
    try std.testing.expectEqual(@as(u8, 2), @backingInt(whence_t.END));
    try std.testing.expectEqual(@as(u32, 3), @backingInt(clockid_t.THREAD_CPUTIME_ID));
    try std.testing.expectEqual(@as(u8, 5), @backingInt(advice_t.NOREUSE));
    try std.testing.expectEqual(@as(u8, 0), @backingInt(preopentype_t.DIR));
    try std.testing.expectEqual(@as(u8, 2), @backingInt(eventtype_t.FD_WRITE));
    try std.testing.expectEqual(@as(u8, 7), @backingInt(filetype_t.SYMBOLIC_LINK));
    try std.testing.expectEqual(@as(u16, 1), EVENT_FD_READWRITE_HANGUP);
    try std.testing.expectEqual(@as(u16, 1), SUBSCRIPTION_CLOCK_ABSTIME);
    try std.testing.expectEqual(@as(u16, 1), RIFLAGS_RECV_PEEK);
    try std.testing.expectEqual(@as(u16, 2), RIFLAGS_RECV_WAITALL);
    try std.testing.expectEqual(@as(u16, 1), ROFLAGS_RECV_DATA_TRUNCATED);
    try std.testing.expectEqual(@as(u8, 1), SDFLAGS_RD);
    try std.testing.expectEqual(@as(u8, 2), SDFLAGS_WR);
}

test "function signature table" {
    try std.testing.expectEqual(@as(usize, 45), funcs.len);

    for (funcs) |f| {
        if (std.mem.eql(u8, f.name, "proc_exit")) {
            try std.testing.expectEqual(@as(usize, 0), f.results.len);
            try std.testing.expectEqual(@as(usize, 1), f.params.len);
            try std.testing.expectEqual(Val.i32, f.params[0]);
        } else {
            try std.testing.expectEqual(@as(usize, 1), f.results.len);
            try std.testing.expectEqual(Val.i32, f.results[0]);
        }
    }

    // Names must be unique.
    for (funcs, 0..) |a, i| {
        for (funcs[i + 1 ..]) |b| {
            try std.testing.expect(!std.mem.eql(u8, a.name, b.name));
        }
    }

    // Spot-check signatures with 64-bit parameters.
    const clock_time_get = funcs[3];
    try std.testing.expectEqualStrings("clock_time_get", clock_time_get.name);
    try std.testing.expectEqualSlices(Val, &.{ .i32, .i64, .i32 }, clock_time_get.params);

    const path_open = funcs[31];
    try std.testing.expectEqualStrings("path_open", path_open.name);
    const path_open_params = [_]Val{
        .i32, .i32, .i32, .i32, .i32, .i64, .i64, .i32, .i32,
    };
    try std.testing.expectEqualSlices(Val, &path_open_params, path_open.params);

    const proc_exit = funcs[38];
    try std.testing.expectEqualStrings("proc_exit", proc_exit.name);
    try std.testing.expectEqual(@as(usize, 0), proc_exit.results.len);

    const sched_yield = funcs[40];
    try std.testing.expectEqualStrings("sched_yield", sched_yield.name);
    try std.testing.expectEqual(@as(usize, 0), sched_yield.params.len);
}

test "little-endian scalar round trips" {
    var buf: [8]u8 = undefined;

    writeU16(buf[0..], 0x1234);
    try std.testing.expectEqualSlices(u8, &.{ 0x34, 0x12 }, buf[0..2]);
    try std.testing.expectEqual(@as(u16, 0x1234), readU16(buf[0..2]));

    writeU32(buf[0..], 0x01020304);
    try std.testing.expectEqualSlices(u8, &.{ 0x04, 0x03, 0x02, 0x01 }, buf[0..4]);
    try std.testing.expectEqual(@as(u32, 0x01020304), readU32(buf[0..4]));

    writeU64(buf[0..], 0x0102030405060708);
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01 },
        buf[0..8],
    );
    try std.testing.expectEqual(@as(u64, 0x0102030405060708), readU64(buf[0..8]));
}

test "iovec round trip" {
    var buf: [8]u8 = undefined;
    const value: Iovec = .{ .ptr = 0xdeadbeef, .len = 0x11223344 };
    encodeIovec(buf[0..], value);
    const decoded = decodeIovec(buf[0..]);
    try std.testing.expectEqual(value.ptr, decoded.ptr);
    try std.testing.expectEqual(value.len, decoded.len);

    const cvalue: Ciovec = .{ .ptr = 0x01020304, .len = 0x05060708 };
    encodeCiovec(buf[0..], cvalue);
    const cdecoded = decodeCiovec(buf[0..]);
    try std.testing.expectEqual(cvalue.ptr, cdecoded.ptr);
    try std.testing.expectEqual(cvalue.len, cdecoded.len);
}

test "fdstat round trip" {
    var buf: [24]u8 = undefined;
    const value: Fdstat = .{
        .filetype = FILETYPE_REGULAR_FILE,
        .flags = FDFLAGS_APPEND | FDFLAGS_NONBLOCK,
        .rights_base = RIGHTS_FD_READ | RIGHTS_FD_WRITE,
        .rights_inheriting = RIGHTS_SOCK_ACCEPT,
    };
    encodeFdstat(buf[0..], value);
    try std.testing.expectEqual(@as(u8, 4), buf[0]);
    try std.testing.expectEqual(@as(u8, 0), buf[1]);
    try std.testing.expectEqual(@as(u8, 5), buf[2]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, buf[4..8]);

    const decoded = decodeFdstat(buf[0..]);
    try std.testing.expectEqual(value.filetype, decoded.filetype);
    try std.testing.expectEqual(value.flags, decoded.flags);
    try std.testing.expectEqual(value.rights_base, decoded.rights_base);
    try std.testing.expectEqual(value.rights_inheriting, decoded.rights_inheriting);
}

test "filestat round trip" {
    var buf: [64]u8 = undefined;
    const value: Filestat = .{
        .dev = 0x1122334455667788,
        .ino = 0x99aabbccddeeff00,
        .filetype = FILETYPE_DIRECTORY,
        .nlink = 3,
        .size = 4096,
        .atim = 111,
        .mtim = 222,
        .ctim = 333,
    };
    encodeFilestat(buf[0..], value);
    try std.testing.expectEqual(@as(u8, 3), buf[16]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0, 0 }, buf[17..24]);

    const decoded = decodeFilestat(buf[0..]);
    try std.testing.expectEqual(value.dev, decoded.dev);
    try std.testing.expectEqual(value.ino, decoded.ino);
    try std.testing.expectEqual(value.filetype, decoded.filetype);
    try std.testing.expectEqual(value.nlink, decoded.nlink);
    try std.testing.expectEqual(value.size, decoded.size);
    try std.testing.expectEqual(value.atim, decoded.atim);
    try std.testing.expectEqual(value.mtim, decoded.mtim);
    try std.testing.expectEqual(value.ctim, decoded.ctim);
}

test "prestat and dirent round trips" {
    var pre_buf: [8]u8 = undefined;
    const pre: Prestat = .{ .tag = PREOPENTYPE_DIR, .name_len = 12 };
    encodePrestat(pre_buf[0..], pre);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0 }, pre_buf[1..4]);
    const pre_decoded = decodePrestat(pre_buf[0..]);
    try std.testing.expectEqual(pre.tag, pre_decoded.tag);
    try std.testing.expectEqual(pre.name_len, pre_decoded.name_len);

    var dir_buf: [24]u8 = undefined;
    const dir: Dirent = .{
        .next = 0x0102030405060708,
        .ino = 0x1112131415161718,
        .namlen = 7,
        .filetype = FILETYPE_REGULAR_FILE,
    };
    encodeDirent(dir_buf[0..], dir);
    try std.testing.expectEqual(@as(u8, 4), dir_buf[20]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0 }, dir_buf[21..24]);
    const dir_decoded = decodeDirent(dir_buf[0..]);
    try std.testing.expectEqual(dir.next, dir_decoded.next);
    try std.testing.expectEqual(dir.ino, dir_decoded.ino);
    try std.testing.expectEqual(dir.namlen, dir_decoded.namlen);
    try std.testing.expectEqual(dir.filetype, dir_decoded.filetype);
}

test "subscription round trips" {
    var buf: [48]u8 = undefined;

    const clock_sub: Subscription = .{
        .userdata = 0xabcdef0123456789,
        .tag = EVENTTYPE_CLOCK,
        .u = .{ .clock = .{
            .id = CLOCKID_MONOTONIC,
            .timeout = 1_000_000,
            .precision = 1000,
            .flags = SUBSCRIPTION_CLOCK_ABSTIME,
        } },
    };
    encodeSubscription(buf[0..], clock_sub);
    try std.testing.expectEqual(@as(u8, EVENTTYPE_CLOCK), buf[8]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0, 0 }, buf[9..16]);
    const decoded_clock = decodeSubscription(buf[0..]);
    try std.testing.expectEqual(clock_sub.userdata, decoded_clock.userdata);
    try std.testing.expectEqual(clock_sub.tag, decoded_clock.tag);
    try std.testing.expectEqual(clock_sub.u.clock.id, decoded_clock.u.clock.id);
    try std.testing.expectEqual(clock_sub.u.clock.timeout, decoded_clock.u.clock.timeout);
    try std.testing.expectEqual(clock_sub.u.clock.precision, decoded_clock.u.clock.precision);
    try std.testing.expectEqual(clock_sub.u.clock.flags, decoded_clock.u.clock.flags);

    const fd_sub: Subscription = .{
        .userdata = 42,
        .tag = EVENTTYPE_FD_READ,
        .u = .{ .fd_readwrite = .{ .fd = 3 } },
    };
    encodeSubscription(buf[0..], fd_sub);
    const decoded_fd = decodeSubscription(buf[0..]);
    try std.testing.expectEqual(fd_sub.userdata, decoded_fd.userdata);
    try std.testing.expectEqual(fd_sub.tag, decoded_fd.tag);
    try std.testing.expectEqual(fd_sub.u.fd_readwrite.fd, decoded_fd.u.fd_readwrite.fd);
}

test "event round trip" {
    var buf: [32]u8 = undefined;
    const value: Event = .{
        .userdata = 0xfeedfacecafebeef,
        .@"error" = @backingInt(Errno.TIMEDOUT),
        .type = EVENTTYPE_FD_READ,
        .fd_readwrite = .{
            .nbytes = 128,
            .flags = EVENT_FD_READWRITE_HANGUP,
        },
    };
    encodeEvent(buf[0..], value);
    try std.testing.expectEqual(@as(u16, @backingInt(Errno.TIMEDOUT)), readU16(buf[8..10]));
    try std.testing.expectEqual(@as(u8, EVENTTYPE_FD_READ), buf[10]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0 }, buf[11..16]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0 }, buf[26..32]);

    const decoded = decodeEvent(buf[0..]);
    try std.testing.expectEqual(value.userdata, decoded.userdata);
    try std.testing.expectEqual(value.@"error", decoded.@"error");
    try std.testing.expectEqual(value.type, decoded.type);
    try std.testing.expectEqual(value.fd_readwrite.nbytes, decoded.fd_readwrite.nbytes);
    try std.testing.expectEqual(value.fd_readwrite.flags, decoded.fd_readwrite.flags);
}
