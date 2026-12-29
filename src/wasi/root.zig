//! WASI preview1 host for `baskingspot/wasm`.
//!
//! Implements the functions a `wasm32-wasi` module imports from
//! `wasi_snapshot_preview1` over a capability set the embedder supplies.

const std = @import("std");
const testing = std.testing;

pub const abi = @import("abi.zig");
pub const Capabilities = @import("Capabilities.zig");
pub const Access = Capabilities.Access;
pub const Fd = @import("Fd.zig");
pub const Preview1 = @import("Preview1.zig");

test {
    testing.refAllDecls(@This());
}
