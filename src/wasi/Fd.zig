//! One WASI file descriptor entry: stdio, preopen directory, or open host handle.
//!
//! Rights are tracked as the preview1 `rights_t` bitmask so capability checks
//! live next to the descriptor they guard.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;

const abi = @import("abi.zig");

const Fd = @This();

pub const Access = struct {
    read: bool,
    write: bool,

    pub const empty: Access = .{ .read = false, .write = false };
};

pub const Stdio = enum { stdin, stdout, stderr };

/// Rights a read-only capability grants; path ops need read access.
const read_rights: u64 =
    abi.RIGHTS_FD_READ |
    abi.RIGHTS_FD_SEEK |
    abi.RIGHTS_FD_TELL |
    abi.RIGHTS_FD_ADVISE |
    abi.RIGHTS_FD_READDIR |
    abi.RIGHTS_FD_FDSTAT_SET_FLAGS |
    abi.RIGHTS_FD_FILESTAT_GET |
    abi.RIGHTS_PATH_OPEN |
    abi.RIGHTS_PATH_FILESTAT_GET |
    abi.RIGHTS_PATH_READLINK |
    abi.RIGHTS_POLL_FD_READWRITE;

/// Rights a writable capability grants; beyond the mirror of `read_rights`
/// this covers create, rename, link, unlink, and size/time changes.
const write_rights: u64 =
    abi.RIGHTS_FD_WRITE |
    abi.RIGHTS_FD_DATASYNC |
    abi.RIGHTS_FD_SYNC |
    abi.RIGHTS_FD_SEEK |
    abi.RIGHTS_FD_TELL |
    abi.RIGHTS_FD_ADVISE |
    abi.RIGHTS_FD_ALLOCATE |
    abi.RIGHTS_FD_FDSTAT_SET_FLAGS |
    abi.RIGHTS_FD_FILESTAT_GET |
    abi.RIGHTS_FD_FILESTAT_SET_SIZE |
    abi.RIGHTS_FD_FILESTAT_SET_TIMES |
    abi.RIGHTS_PATH_CREATE_DIRECTORY |
    abi.RIGHTS_PATH_CREATE_FILE |
    abi.RIGHTS_PATH_LINK_SOURCE |
    abi.RIGHTS_PATH_LINK_TARGET |
    abi.RIGHTS_PATH_OPEN |
    abi.RIGHTS_PATH_RENAME_SOURCE |
    abi.RIGHTS_PATH_RENAME_TARGET |
    abi.RIGHTS_PATH_FILESTAT_SET_SIZE |
    abi.RIGHTS_PATH_FILESTAT_SET_TIMES |
    abi.RIGHTS_PATH_SYMLINK |
    abi.RIGHTS_PATH_REMOVE_DIRECTORY |
    abi.RIGHTS_PATH_UNLINK_FILE |
    abi.RIGHTS_POLL_FD_READWRITE;

const stdin_rights: u64 =
    abi.RIGHTS_FD_READ |
    abi.RIGHTS_FD_FDSTAT_SET_FLAGS |
    abi.RIGHTS_FD_FILESTAT_GET |
    abi.RIGHTS_POLL_FD_READWRITE;

const stdio_out_rights: u64 =
    abi.RIGHTS_FD_WRITE |
    abi.RIGHTS_FD_FDSTAT_SET_FLAGS |
    abi.RIGHTS_FD_FILESTAT_GET |
    abi.RIGHTS_POLL_FD_READWRITE;

kind: Kind,
flags: u16,
rights: u64,
inheriting: u64,
/// Tracked stream position for regular files; positional I/O keeps seeking
/// portable across every `Io` implementation.
offset: u64,

pub const Kind = union(enum) {
    stdio: Stdio,
    /// Index into the capability set's preopen list.
    preopen: u32,
    file: Io.File,
    dir: Io.Dir,
};

pub fn standard(which: Stdio) Fd {
    return .{
        .kind = .{ .stdio = which },
        .flags = 0,
        .rights = switch (which) {
            .stdin => stdin_rights,
            .stdout, .stderr => stdio_out_rights,
        },
        .inheriting = 0,
        .offset = 0,
    };
}

pub fn preopen(index: u32, access: Access) Fd {
    const rights = rightsFor(access);
    return .{
        .kind = .{ .preopen = index },
        .flags = 0,
        .rights = rights,
        .inheriting = rights,
        .offset = 0,
    };
}

pub fn rightsFor(access: Access) u64 {
    var rights: u64 = 0;
    if (access.read) rights |= read_rights;
    if (access.write) rights |= write_rights;
    return rights;
}

pub fn filetype(self: *const Fd) u8 {
    return switch (self.kind) {
        .stdio => abi.FILETYPE_CHARACTER_DEVICE,
        .preopen, .dir => abi.FILETYPE_DIRECTORY,
        .file => abi.FILETYPE_REGULAR_FILE,
    };
}

pub fn fdstat(self: *const Fd) abi.Fdstat {
    return .{
        .filetype = self.filetype(),
        .flags = self.flags,
        .rights_base = self.rights,
        .rights_inheriting = self.inheriting,
    };
}

pub fn hasRight(self: *const Fd, right: u64) bool {
    return (self.rights & right) == right;
}

pub fn isPreopen(self: *const Fd) bool {
    return switch (self.kind) {
        .preopen => true,
        else => false,
    };
}

/// Host file for `.file` descriptors and the matching stdio stream, else null.
pub fn hostFile(self: *const Fd) ?Io.File {
    return switch (self.kind) {
        .file => |file| file,
        .stdio => |which| switch (which) {
            .stdin => Io.File.stdin(),
            .stdout => Io.File.stdout(),
            .stderr => Io.File.stderr(),
        },
        .preopen, .dir => null,
    };
}

/// Releases the host handle when one is owned. Stdio is never closed; preopen
/// directories are opened on demand and hold no handle.
pub fn close(self: *Fd, io: ?Io) void {
    switch (self.kind) {
        .file => |file| if (io) |bound| file.close(bound),
        .dir => |dir| if (io) |bound| dir.close(bound),
        .stdio, .preopen => {},
    }
}

test "read-only and write-only preopens split rights" {
    const reader: Fd = .preopen(0, .{ .read = true, .write = false });
    try testing.expect(reader.hasRight(abi.RIGHTS_FD_READ));
    try testing.expect(reader.hasRight(abi.RIGHTS_PATH_OPEN));
    try testing.expect(!reader.hasRight(abi.RIGHTS_FD_WRITE));
    try testing.expect(!reader.hasRight(abi.RIGHTS_PATH_CREATE_FILE));

    const writer: Fd = .preopen(1, .{ .read = false, .write = true });
    try testing.expect(writer.hasRight(abi.RIGHTS_FD_WRITE));
    try testing.expect(writer.hasRight(abi.RIGHTS_PATH_UNLINK_FILE));
    try testing.expect(!writer.hasRight(abi.RIGHTS_FD_READ));
    try testing.expect(!writer.hasRight(abi.RIGHTS_FD_READDIR));
    try testing.expect(!writer.hasRight(abi.RIGHTS_PATH_READLINK));
    try testing.expect(!writer.hasRight(abi.RIGHTS_PATH_FILESTAT_GET));

    const both: Fd = .preopen(2, .{ .read = true, .write = true });
    try testing.expect(both.hasRight(abi.RIGHTS_FD_READ));
    try testing.expect(both.hasRight(abi.RIGHTS_FD_WRITE));
    try testing.expectEqual(Fd.rightsFor(.{ .read = true, .write = true }), both.inheriting);
    try testing.expectEqual(@as(u64, 0), Fd.rightsFor(.empty));
}

test "filetype and fdstat reflect the descriptor kind" {
    const input: Fd = .standard(.stdin);
    try testing.expectEqual(abi.FILETYPE_CHARACTER_DEVICE, input.filetype());
    try testing.expect(input.hasRight(abi.RIGHTS_FD_READ));
    try testing.expect(!input.hasRight(abi.RIGHTS_FD_WRITE));
    const in_stat = input.fdstat();
    try testing.expectEqual(abi.FILETYPE_CHARACTER_DEVICE, in_stat.filetype);
    try testing.expectEqual(stdin_rights, in_stat.rights_base);

    const output: Fd = .standard(.stdout);
    try testing.expect(output.hasRight(abi.RIGHTS_FD_WRITE));
    try testing.expect(!output.hasRight(abi.RIGHTS_FD_READ));

    const dir: Fd = .preopen(3, .{ .read = true, .write = false });
    try testing.expectEqual(abi.FILETYPE_DIRECTORY, dir.filetype());
    try testing.expect(dir.isPreopen());
    try testing.expectEqual(abi.FILETYPE_DIRECTORY, dir.fdstat().filetype);
    try testing.expectEqual(@as(u16, 0), dir.fdstat().flags);
}

test "stdio resolves host streams and closes without an io" {
    const input: Fd = .standard(.stdin);
    try testing.expect(input.hostFile() != null);
    try testing.expectEqual(Io.File.stdin().handle, input.hostFile().?.handle);
    try testing.expectEqual(Io.File.stdout().handle, Fd.standard(.stdout).hostFile().?.handle);
    try testing.expectEqual(Io.File.stderr().handle, Fd.standard(.stderr).hostFile().?.handle);

    const dir: Fd = .preopen(0, .{ .read = true, .write = false });
    try testing.expect(dir.hostFile() == null);

    var closeable: Fd = .standard(.stdout);
    closeable.close(null);
}

test "constructor and fdstat defaults" {
    const fd: Fd = .preopen(7, .{ .write = true, .read = true });
    try testing.expectEqual(@as(u64, 0), fd.offset);
    try testing.expectEqual(@as(u16, 0), fd.flags);
    try testing.expect(fd.rights == fd.inheriting);
    try testing.expectEqual(@as(u32, 7), fd.kind.preopen);
}
