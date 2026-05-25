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
        packages.default = zig-env.package {
          src = pkgs.lib.cleanSource ./.;
          # zigBuildZonLock = ./build.zig.zon2json-lock;  # uncomment after `nix run .#zon2json`
          nativeBuildInputs = with pkgs; [ pkg-config ];
          buildInputs = with pkgs; [
            # libwebp        # for PNG -> WebP compression in upload
            # zstd           # for HAR/DOM compression
          ];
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
