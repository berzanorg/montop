{
  description = "Terminal system monitor for Monad nodes";

  inputs.nixpkgs.url = "https://channels.nixos.org/nixpkgs-unstable/nixexprs.tar.zst";

  outputs =
    {
      self,
      nixpkgs,
    }:
    let
      inherit (nixpkgs) lib;
      systems = [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
      eachSystem = f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      packages = eachSystem (
        pkgs:
        let
          # This compiles the build runner once, so builds reuse it.
          zigCache =
            pkgs.runCommandWith
              {
                name = "zig-cache";
                stdenv = pkgs.stdenvNoCC;
                derivationArgs.nativeBuildInputs = [ pkgs.zig ];
              }
              ''
                export ZIG_GLOBAL_CACHE_DIR=$out ZIG_LOCAL_CACHE_DIR=$out
                cp ${./build.zig} build.zig
                cp ${./build.zig.zon} build.zig.zon
                zig build --help
              '';
        in
        {
          default = pkgs.stdenvNoCC.mkDerivation {
            pname = "montop";
            version = "0.0.0";

            src = lib.fileset.toSource {
              root = ./.;
              fileset = lib.fileset.unions [
                ./build.zig
                ./build.zig.zon
                ./src
              ];
            };

            nativeBuildInputs = [ pkgs.zig ];
            # This keeps build.zig's target and mode, not Nix's.
            buildPhase = "zig build";
            installPhase = "zig build --prefix $out";
            # This gives Zig a writable copy of the prebuilt cache.
            postConfigure = ''
              export ZIG_LOCAL_CACHE_DIR=$ZIG_GLOBAL_CACHE_DIR
              cp -r ${zigCache}/. "$ZIG_GLOBAL_CACHE_DIR"
              chmod -R u+w "$ZIG_GLOBAL_CACHE_DIR"
            '';
            # This builds without asking caches, since caches never have this package.
            allowSubstitutes = false;

            meta = {
              license = lib.licenses.mit;
              mainProgram = "montop";
            };
          };
        }
      );

      checks = eachSystem (
        pkgs:
        let
          inherit (pkgs.stdenv.hostPlatform) system;
        in
        {
          tests = self.packages.${system}.default.overrideAttrs {
            buildPhase = "zig build test";
            installPhase = "touch $out";
          };
          formatting = self.formatter.${system}.check self;
        }
      );

      devShells = eachSystem (pkgs: {
        default = pkgs.mkShellNoCC {
          packages = [
            pkgs.zig
            self.formatter.${pkgs.stdenv.hostPlatform.system}
          ];
        };
      });

      formatter = eachSystem (
        pkgs:
        pkgs.treefmt.withConfig {
          runtimeInputs = [
            pkgs.gitMinimal
            pkgs.nixfmt
            pkgs.rumdl
            pkgs.zig
          ];
          settings = {
            on-unmatched = "fatal";
            excludes = [
              ".gitignore"
              "LICENSE"
              "flake.lock"
            ];
            formatter.nixfmt = {
              command = "nixfmt";
              includes = [ "*.nix" ];
            };
            formatter.rumdl = {
              command = "rumdl";
              options = [
                "fmt"
                "--no-config"
                "--no-cache"
                "--config=line-length = 100"
                "--config=MD013.reflow = true"
              ];
              includes = [ "*.md" ];
            };
            formatter.zig = {
              command = "zig";
              options = [ "fmt" ];
              includes = [
                "*.zig"
                "*.zon"
              ];
            };
          };
        }
      );
    };
}
