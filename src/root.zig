//! WebAssembly in Zig: a core validator and interpreter, and a WASI preview1
//! host.
//!
//! This repository is a scaffold. The scope, layers, and open decisions are in
//! `docs/slop/design.md`; the facts checked before the kickoff are in
//! `docs/slop/recon.md`. No runtime is implemented here.

const std = @import("std");

test {
    std.testing.refAllDecls(@This());
}
