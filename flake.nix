{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    flake-parts.follows = "baskingspot/flake-parts";
    baskingspot = {
      url = "github:baskingspot/nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{ flake-parts, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      # imports and inputsFrom below mirror each other. The toolchain is picked
      # once, from build.zig.zon: the floor names the release line, and the
      # newest patch in it is the compiler. A template is copied before `zig
      # init` writes the manifest, so `fallback` is the line to start from.
      imports = with inputs.baskingspot.flakeModules; [
        base
        shed
        docs
        (zig.fromBuildZon {
          file = ./build.zig.zon;
          fallback = "0.17";
        })
      ];

      perSystem =
        {
          pkgs,
          lib,
          config,
          ...
        }:
        {
          devShells.default = pkgs.mkShell {
            inputsFrom = [
              config.devShells.base
              config.devShells.shed
              config.devShells.docs
              config.devShells.zig
            ];

            # Project-specific tools. wasm-tools assembles the text modules
            # the WAST runner executes. jq merges the two docgen API roots
            # into docs/data/api.json. qemu-user runs the x86_64 Debug fuzz
            # smoke (`just fuzz-x86`) on an aarch64 host; it builds only on
            # Linux hosts.
            packages =
              with pkgs;
              [
                wasm-tools
                jq
              ]
              ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux [ pkgs.qemu-user ];
          };
        };
    };
}
