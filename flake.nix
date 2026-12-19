{
  description = "llm-custody - bubblewrap sandbox for coding agents (hard fork of llm-jail)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    llm-agents.url = "github:numtide/llm-agents.nix";
  };

  outputs = { self, nixpkgs, llm-agents, ... }:
    let
      supportedSystems = [ "x86_64-linux" "aarch64-linux" ];
      tools = import ./tools.nix;

      forAllSystems = f: nixpkgs.lib.genAttrs supportedSystems f;
      toolsForSystem = system:
        nixpkgs.lib.filterAttrs
          (_: def: builtins.elem system (def.systems or supportedSystems))
          tools;

      mkTool = system: toolName: toolDef:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          # Default tool packages - overridable via
          # `.override { claude-code = ...; }` on the resulting runner
          # derivation. Consumers can swap one without forking the flake.
          # Every entry is handed to every launcher; a launcher's `...`
          # signature ignores the packages it doesn't need, so only the one it
          # actually references ends up as a store dependency of its runner.
          defaultArgs = {
            pi-coding-agent = llm-agents.packages.${system}.pi;
            claude-code = llm-agents.packages.${system}.claude-code;
            # Command the sync review shows diffs with (lib/sync-back.sh
            # view_diff): it gets uncoloured diff text on stdin and the
            # terminal on stdout, so it measures the width and pages by
            # itself. A plain string, flags allowed; null pages git's own
            # coloured diff through less. LLMCUSTODY_DIFF_VIEWER still
            # replaces it for one run.
            diffViewer = pkgs.lib.getExe pkgs.delta;
          };
        in
        pkgs.lib.makeOverridable (
          # Named explicitly (rather than a bare `toolPackages:`) so an
          # `.override` typo fails at eval instead of silently doing nothing.
          toolPackages@{ pi-coding-agent, claude-code, diffViewer }:
          let
            launcherOut = import toolDef.launcherModule (
              builtins.removeAttrs toolPackages [ "diffViewer" ] // { inherit pkgs; }
            );
            runner = import ./lib/mkBwrapRunner.nix {
              inherit pkgs launcherOut diffViewer;
              name = toolName;
              toolDefaults = toolDef.defaults;
            };
            completions = (import ./lib/completions.nix { inherit pkgs; }).runner { name = toolName; };
          in
          # The runner script plus its shell completions. Assembled here
          # rather than inside mkBwrapRunner.nix because writeShellApplication
          # owns its whole buildCommand - there is no install hook to append
          # the completion files to, so they are joined one level up.
          pkgs.runCommand "llm-custody-${toolName}"
            {
              meta.mainProgram = "llm-custody-${toolName}";
              passthru = { inherit runner completions; };
            }
            ''
              mkdir -p "$out/bin"
              ln -s ${runner}/bin/llm-custody-${toolName} "$out/bin/llm-custody-${toolName}"
              install -Dm644 ${completions.bash} "$out/share/bash-completion/completions/llm-custody-${toolName}"
              install -Dm644 ${completions.zsh} "$out/share/zsh/site-functions/_llm-custody-${toolName}"
              install -Dm644 ${completions.fish} "$out/share/fish/vendor_completions.d/llm-custody-${toolName}.fish"
            ''
        ) defaultArgs;

    in {
      packages = forAllSystems (system:
        let
          runners = nixpkgs.lib.mapAttrs (name: def: mkTool system name def) (toolsForSystem system);
          # One host-side command over the whole sandbox: launching a tool,
          # the live mounts and the mid-session sync of a running session, the
          # package profile the jail sees on its PATH, and the request broker
          # (`serve`) each runner starts plus the `custody-request` entry point
          # the jail reaches it through.
          umbrella = import ./lib/umbrella.nix { pkgs = nixpkgs.legacyPackages.${system}; };
          cli = umbrella { inherit runners; };
        in
        # The per-tool runners stay exposed by name: they are what an operator
        # overrides (`packages.pi.override { pi-coding-agent = ...; }`) and
        # what `nix run .#pi` is a shortcut for.
        runners // {
          default = cli;
          # Same derivation under its own name, for a consumer that lists
          # packages rather than taking the default.
          llm-custody = cli;
        }
      );

      apps = forAllSystems (system:
        nixpkgs.lib.mapAttrs (name: _: {
          type = "app";
          program = "${self.packages.${system}.${name}}/bin/llm-custody-${name}";
        }) (toolsForSystem system)
        // {
          default = {
            type = "app";
            program = "${self.packages.${system}.default}/bin/llm-custody";
          };
        }
      );

      # `nix flake check` suites: shellcheck, the shared domain corpus,
      # runner flag parity, the sync-back shell test, deadnix, and the
      # toolbox cargo tests plus clippy. See lib/checks.nix.
      checks = forAllSystems (system:
        import ./lib/checks.nix { pkgs = nixpkgs.legacyPackages.${system}; });

      formatter = forAllSystems (system: nixpkgs.legacyPackages.${system}.nixfmt);
    };
}
