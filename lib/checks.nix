# Flake checks, wired into `nix flake check` in flake.nix. Each check is a
# derivation whose build runs one suite over the checkout sources, so a
# failure here is a failure of the tree, not of a built package.
#
# Package builds already shellcheck the runner and the controllers through
# writeShellApplication; the shellcheck check below covers the controller
# concatenations standalone (mirroring sync-back.nix, mount-ctl.nix and
# domain-ctl.nix) plus the test scripts, so shell edits are caught without
# building the tool packages.
{ pkgs }:

{
  shellcheck =
    pkgs.runCommand "llm-custody-shellcheck"
      {
        nativeBuildInputs = [ pkgs.shellcheck ];
      }
      ''
        set -euo pipefail
        mkdir -p work
        {
          printf '%s\n' '#!/usr/bin/env bash' 'set -euo pipefail' 'DIFF_VIEWER_DEFAULT=""'
          cat ${./log.sh} ${./jail-tree.sh} ${./sync-back.sh}
        } >work/sync-back.sh
        {
          printf '%s\n' '#!/usr/bin/env bash' 'set -euo pipefail' 'SYNC_BACK=/bin/true'
          cat ${./log.sh} ${./jail-tree.sh} ${./mount-ctl.sh}
        } >work/mount-ctl.sh
        {
          printf '%s\n' '#!/usr/bin/env bash' 'set -euo pipefail'
          cat ${./log.sh} ${./net-filter.sh} ${./domain-ctl.sh}
        } >work/domain-ctl.sh
        {
          printf '%s\n' '#!/usr/bin/env bash' 'set -euo pipefail'
          cat ${./notify-desktop.sh}
        } >work/notify-desktop.sh
        shellcheck -S warning \
          work/sync-back.sh \
          work/mount-ctl.sh \
          work/domain-ctl.sh \
          work/notify-desktop.sh \
          ${../tests/sync-back-ignored.sh} \
          ${../tests/domain-corpus.sh}
        mkdir -p "$out"
      '';

  domain-corpus = pkgs.runCommand "llm-custody-domain-corpus" { } ''
    ${pkgs.bash}/bin/bash ${../tests/domain-corpus.sh} \
      ${../toolbox/tests/domain-corpus.tsv} \
      ${./net-filter.sh}
    mkdir -p "$out"
  '';

  flag-parity = pkgs.runCommand "llm-custody-flag-parity" { } ''
    ${pkgs.python3}/bin/python3 ${../tests/check-flag-parity.py} \
      ${./mkBwrapRunner.nix} \
      ${./completions.nix} \
      ${../ARCH.md}
    mkdir -p "$out"
  '';

  sync-back-test =
    pkgs.runCommand "llm-custody-sync-back-test"
      {
        nativeBuildInputs = with pkgs; [
          bash
          git
          rsync
          coreutils
          findutils
          diffutils
          gnugrep
          gnused
          gawk
          util-linux
          less
        ];
      }
      ''
        set -euo pipefail
        # The script file lands in the store standalone, without the
        # sibling lib/ it resolves by default, so the lib dir is passed
        # explicitly. It writes only to a mktemp scratch tree.
        LLMCUSTODY_TEST_LIB=${../lib} bash ${../tests/sync-back-ignored.sh}
        mkdir -p "$out"
      '';

  deadnix =
    pkgs.runCommand "llm-custody-deadnix"
      {
        nativeBuildInputs = [ pkgs.deadnix ];
      }
      ''
        # Lambda pattern names are API here (the outputs pattern and the
        # makeOverridable toolPackages pattern exist to be named), so -L.
        NO_COLOR=1 deadnix -L --fail \
          ${../flake.nix} \
          ${../tools.nix} \
          ${../launchers} \
          ${../lib}
        mkdir -p "$out"
      '';

  # The toolbox derivation: buildRustPackage runs `cargo test` in its
  # check phase, so building it here is the cargo test suite.
  cargo-test = import ./toolbox-rs.nix { inherit pkgs; };

  clippy =
    pkgs.runCommand "llm-custody-clippy"
      {
        nativeBuildInputs = [
          pkgs.cargo
          pkgs.clippy
          pkgs.rustc
        ];
      }
      ''
        export CARGO_HOME="$TMPDIR/cargo-home"
        export CARGO_TARGET_DIR="$TMPDIR/target"
        cp -r ${../toolbox} src
        chmod -R u+w src
        cd src
        cargo clippy --offline --all-targets -- -D warnings
        mkdir -p "$out"
      '';
}
