{
  description = "Ostium Smart Contracts Development Environment";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    # Foundry v1.9.0. CI pins the same version in .github/workflows/; bump both together.
    foundry.url = "github:shazow/foundry.nix/96d9bd0157a25fbef2152b126eef6e8d659b5e80";
  };

  outputs =
    {
      self,
      nixpkgs,
      foundry,
    }@inputs:
    let
      inherit (nixpkgs) lib;
      forEachSystem = nixpkgs.lib.genAttrs nixpkgs.lib.systems.flakeExposed;
    in
    {
      devShells = forEachSystem (
        system:
        let
          pkgs = import nixpkgs {
            inherit system;
            overlays = [ foundry.overlay ];
          };
        in
        {
          default = pkgs.mkShell {
            buildInputs = with pkgs; [
              foundry-bin
              git
              jq
              nodejs_24 # @openzeppelin/upgrades-core, the upgrade-safety validator behind script/
            ];

            shellHook = ''
              echo "Ostium Smart Contracts Dev Shell"
              echo "================================"
              echo "Foundry: $(forge --version)"
              echo ""
            '';
          };
        }
      );
    };
}
