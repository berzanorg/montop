{
  description = "Terminal system monitor for Monad nodes";

  inputs.nixpkgs.url = "https://channels.nixos.org/nixpkgs-unstable/nixexprs.tar.zst";

  outputs =
    { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;
      systems = lib.systems.flakeExposed;
      eachSystem = f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      packages = eachSystem (pkgs: {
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
          # This stops Nix from overriding the target and mode.
          dontSetZigDefaultFlags = true;
          doCheck = true;

          meta = {
            license = lib.licenses.mit;
            mainProgram = "montop";
          };
        };
      });

      checks = eachSystem (pkgs: {
        default = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
        formatting = self.formatter.${pkgs.stdenv.hostPlatform.system}.check self;
      });

      devShells = eachSystem (pkgs: {
        default = pkgs.mkShellNoCC { packages = [ pkgs.zig ]; };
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
