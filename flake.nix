{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixpkgs-unstable";
    git-hooks = {
      url = "github:cachix/git-hooks.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    termoxide-github = {
      url = "github:TermOxide/.github";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      git-hooks,
      termoxide-github,
    }:
    let
      inherit (nixpkgs) lib;

      eachSystem =
        f:
        lib.genAttrs [
          "x86_64-linux"
          "aarch64-linux"
          "aarch64-darwin"
        ] (system: f nixpkgs.legacyPackages.${system});
    in
    {
      formatter = eachSystem (pkgs: pkgs.nixfmt-tree);

      checks = eachSystem (pkgs: {
        pre-commit = git-hooks.lib.${pkgs.stdenv.hostPlatform.system}.run {
          src = ./.;
          hooks = {
            rumdl-fmt = {
              enable = true;
              name = "rumdl fmt";
              entry = "${lib.getExe pkgs.rumdl} fmt --check";
              types = [ "markdown" ];
            };
            rumdl-check = {
              enable = true;
              name = "rumdl check";
              entry = "${lib.getExe pkgs.rumdl} check";
              types = [ "markdown" ];
            };
            commit-msg = {
              enable = true;
              name = "commit message convention";
              stages = [ "commit-msg" ];
              entry = lib.getExe termoxide-github.packages.${pkgs.stdenv.hostPlatform.system}.check-commit-msg;
            };
          };
        };
      });

      devShells = eachSystem (
        pkgs:
        let
          inherit (pkgs.stdenv.hostPlatform) system;
          pre-commit = self.checks.${system}.pre-commit;
        in
        {
          default = pkgs.mkShell {
            inherit (pre-commit) shellHook;
            packages = pre-commit.enabledPackages ++ [
              pkgs.rumdl
              self.formatter.${system}
            ];
          };
        }
      );
    };
}
