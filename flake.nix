{
  description = "Terminal system monitor for Monad nodes";

  inputs.nixpkgs.url = "https://channels.nixos.org/nixpkgs-unstable/nixexprs.tar.zst";

  outputs = {
    self,
    nixpkgs,
  }: let
    inherit (nixpkgs) lib;
    systems = [
      "aarch64-darwin"
      "aarch64-linux"
      "x86_64-linux"
    ];
    eachSystem = f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
  in {
    packages = eachSystem (
      pkgs: let
        version = "0.0.0";
        buildZon = builtins.readFile ./build.zig.zon;
        # This compiles the build runner once, so builds reuse it.
        zigCache =
          pkgs.runCommandWith {
            name = "zig-cache";
            stdenv = pkgs.stdenvNoCC;
            derivationArgs.nativeBuildInputs = [pkgs.zig];
          } ''
            export ZIG_GLOBAL_CACHE_DIR=$out ZIG_LOCAL_CACHE_DIR=$out
            cp ${./build.zig} build.zig
            cp ${./build.zig.zon} build.zig.zon
            zig build --help
          '';

        montop = pkgs.stdenvNoCC.mkDerivation {
          pname = "montop";
          # This checks that build.zig.zon has the same version.
          version = assert lib.hasInfix ''.version = "${version}",'' buildZon; version;

          src = lib.fileset.toSource {
            root = ./.;
            fileset = lib.fileset.unions [
              ./build.zig
              ./build.zig.zon
              ./src
            ];
          };

          nativeBuildInputs = [pkgs.zig];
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
      in {
        inherit montop;

        default =
          pkgs.runCommandWith {
            name = "montop_${montop.version}_amd64.deb";
            stdenv = pkgs.stdenvNoCC;
            derivationArgs.nativeBuildInputs = [pkgs.dpkg];
          } ''
            install -D -m 755 ${lib.getExe montop} deb/usr/bin/montop
            install -D -m 644 ${./LICENSE} deb/usr/share/doc/montop/copyright
            size=$(find deb -type f -exec cat {} + | wc -c)
            mkdir deb/DEBIAN
            cat > deb/DEBIAN/control <<EOF
            Package: montop
            Version: ${montop.version}
            Architecture: amd64
            Maintainer: Berzan
            Installed-Size: $(((size + 1023) / 1024))
            Homepage: https://github.com/berzanorg/montop
            Description: Terminal system monitor for Monad nodes
            EOF
            dpkg-deb --root-owner-group --build deb $out
          '';
      }
    );

    checks = eachSystem (
      pkgs: let
        inherit (pkgs.stdenv.hostPlatform) system;
      in {
        tests = self.packages.${system}.montop.overrideAttrs {
          buildPhase = "zig build test";
          installPhase = "touch $out";
        };
        formatting = self.formatter.${system}.check self;
        deb = self.packages.${system}.default;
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
            pkgs.alejandra
            pkgs.rumdl
            pkgs.zig
          ];
          settings = {
            on-unmatched = "fatal";
            excludes = [
              ".github/workflows/release.yml"
              ".gitignore"
              "LICENSE"
              "docs/screenshot.png"
              "flake.lock"
            ];
            formatter.alejandra = {
              command = "alejandra";
              includes = ["*.nix"];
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
              includes = ["*.md"];
            };
            formatter.zig = {
              command = "zig";
              options = ["fmt"];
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
