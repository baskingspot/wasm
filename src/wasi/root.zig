//! WASI preview1 host for `baskingspot/wasm`.
//!
//! Implements the functions a `wasm32-wasi` module imports from
//! `wasi_snapshot_preview1` over a capability set the embedder supplies.

const std = @import("std");

test {
    std.testing.refAllDecls(@This());
}
