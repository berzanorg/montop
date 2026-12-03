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
      checks = eachSystem (pkgs: {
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
