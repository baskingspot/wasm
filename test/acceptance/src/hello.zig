//! Hello world for the WASI preview1 acceptance run.
//!
//! Build with:
//!   zig build-exe test/acceptance/src/hello.zig -target wasm32-wasi \
//!       -O ReleaseSmall -femit-bin=/tmp/wasm-accept/hello.wasm
//!
//! This is the shape recorded in docs/slop/recon.md: `std.debug.print` keeps
//! the module at about 31 KB with 28 `wasi_snapshot_preview1` imports. In Zig
//! 0.17 it writes to stderr (fd 2), not stdout.

const std = @import("std");

pub fn main() void {
    std.debug.print("hello, world\n", .{});
}
