{
  description = "shutterpipe — Uptrack probe-node Zig sidecar";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";

    # Pinned Zig compiler — Mitchell Hashimoto's overlay mirrors official Zig
    # binaries. Lets us select an exact version without building from source.
    zig-overlay = {
      url = "github:mitchellh/zig-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # zig2nix — turns build.zig.zon into a Nix derivation. Handles fetching
    # Zig package-manager deps with proper sandbox-safe hashes.
    zig2nix = {
      url = "github:Cloudef/zig2nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, flake-utils, zig-overlay, zig2nix }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = import nixpkgs { inherit system; };
        zig = zig-overlay.packages.${system}."0.16.0";
        zig-env = zig2nix.outputs.zig-env.${system} { inherit zig; };
      in {
        # Explicit derivation (zig2nix's wrapper wasn't running `zig build` and
        # dropped libcurl). No build.zig.zon deps (.dependencies = .{}), so the
        # build is fully offline/pure — just zig + libcurl via pkg-config.
        packages.default = pkgs.stdenv.mkDerivation {
          pname = "shutterpipe";
          version = "0.1.0";
          src = pkgs.lib.cleanSource ./.;
          # autoPatchelfHook fixes the zig-built ELF for NixOS (patches the
          # interpreter from /lib64/ld-linux to the nix glibc + rpaths curl).
          nativeBuildInputs = [ zig pkgs.pkg-config pkgs.autoPatchelfHook ];
          buildInputs = [ pkgs.curl pkgs.stdenv.cc.cc.lib ];
          dontConfigure = true;
          buildPhase = ''
            runHook preBuild
            export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-global
            export ZIG_LOCAL_CACHE_DIR=$TMPDIR/zig-local
            zig build -Doptimize=ReleaseFast \
              --cache-dir "$ZIG_LOCAL_CACHE_DIR" --global-cache-dir "$ZIG_GLOBAL_CACHE_DIR"
            runHook postBuild
          '';
          installPhase = ''
            runHook preInstall
            mkdir -p $out/bin
            cp zig-out/bin/shutterpipe $out/bin/
            runHook postInstall
          '';
          meta = with pkgs.lib; {
            description = "Uptrack probe-node sidecar — visual diff + R2 artifact pipeline";
            homepage = "https://github.com/Uptrack-App/shutterpipe";
            license = licenses.asl20;
            mainProgram = "shutterpipe";
            platforms = platforms.linux;
          };
        };

        devShells.default = pkgs.mkShell {
          buildInputs = [ zig pkgs.zls pkgs.git ];
          shellHook = ''
            echo "shutterpipe dev shell — Zig $(zig version)"
          '';
        };

        apps.default = {
          type = "app";
          program = "${self.packages.${system}.default}/bin/shutterpipe";
        };
      });

  # ─────────────────────────────────────────────────────────────────────
  # NixOS module for browser-probe nodes (browser-eu-1+).
  #
  # Consumed by /Users/le/repos/uptrack-app/uptrack-api/infra/nixos/regions/
  #             europe/browser-eu-1/default.nix
  #
  # Example usage in that node config:
  #   imports = [ shutterpipe.nixosModules.default ];
  #   services.shutterpipe.enable = true;
  # ─────────────────────────────────────────────────────────────────────
  # nixosModules.default = { config, lib, pkgs, ... }: with lib; {
  #   options.services.shutterpipe = {
  #     enable = mkEnableOption "shutterpipe sidecar";
  #   };
  #   config = mkIf config.services.shutterpipe.enable {
  #     environment.systemPackages = [ self.packages.${pkgs.system}.default ];
  #   };
  # };
}
