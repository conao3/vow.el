{
  description = "Promises/A+ and async/await";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    flake-parts.url = "github:hercules-ci/flake-parts";
    treefmt-nix.url = "github:numtide/treefmt-nix";
    keg.url = "github:conao3/keg.el";
    elsmith.url = "github:conao3/rust-elsmith";
  };

  outputs =
    inputs@{ flake-parts, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [
        "x86_64-linux"
        "aarch64-darwin"
      ];

      imports = [ inputs.treefmt-nix.flakeModule ];

      perSystem =
        { pkgs, system, ... }:
        let
          emacs = pkgs.emacs31;
          pkg = emacs.pkgs.trivialBuild {
            pname = "vow";
            version = "0.2.0";
            src = pkgs.lib.cleanSourceWith {
              src = ./.;
              filter = path: _: baseNameOf path != "test";
            };
          };
          emacsWithPackage = emacs.pkgs.withPackages (epkgs: [
            pkg
            epkgs.async
          ]);
        in
        {
          packages.default = pkgs.writeShellApplication {
            name = "vow";
            text = ''exec ${emacsWithPackage}/bin/emacs -Q --eval "(require 'vow)" "$@"'';
          };

          devShells.default = pkgs.mkShell {
            packages = [
              emacs
              pkgs.gnumake
              pkgs.jq
              inputs.keg.packages.${system}.default
              (inputs.elsmith.packages.${system}.default.overrideAttrs { doCheck = false; })
            ];
          };

          treefmt.programs.nixfmt.enable = true;
        };
    };
}
