#!/usr/bin/env python3
"""Fail when the runner flag set drifts between its four descriptions.

The runner flags are written down in four places that must agree:

  * the argument parser in lib/mkBwrapRunner.nix (what is accepted)
  * the usage text in the same file (what --help shows)
  * the flag list in lib/completions.nix (what shells complete)
  * the option table in ARCH.md (what the reference documents)

Completions are generated from their list (one flag there completes in all
three shells), so this script does not generate anything. It proves the
four sets are the same set, which catches the common drift: a flag added
to the parser but not to completions, usage, or the reference.

  tests/check-flag-parity.py [mkBwrapRunner.nix] [completions.nix] [ARCH.md]

Defaults resolve against this script's location in the checkout; the
flake check passes store paths explicitly.

Deliberate non-flags, handled explicitly rather than by ignoring diffs:

  * --git, --overlay-workspace, --ro-mount are refused by name in the
    parser with a hint to the current spelling. They are not valid flags,
    so they must not be completed or documented as ones.
  * --domain and --exec appear in usage prose as custody-request
    subcommands ("custody-request --domain once you approve it"), not as
    runner flags.
"""

import re
import sys
from pathlib import Path

REFUSED_LEGACY = {"--git", "--overlay-workspace", "--ro-mount"}
USAGE_PROSE_ONLY = {"--domain", "--exec"}

LONG = r"--[a-z][a-z0-9-]*"


def fail(problems, what, extra, missing):
    if extra:
        problems.append(f"{what} has flags the parser does not accept: {sorted(extra)}")
    if missing:
        problems.append(f"{what} is missing parser flags: {sorted(missing)}")


def parser_flags(runner):
    m = re.search(r"while \[ \$# -gt 0 \]; do\n(.*?)\n    done\n", runner, re.S)
    if not m:
        raise SystemExit("check-flag-parity: argument parser loop not found in runner")
    long_flags, short_flags = set(), set()
    for line in m.group(1).splitlines():
        # One case arm per line in the parser: patterns joined by |, then ).
        arm = re.match(r"\s+((?:--?[a-z][a-z0-9-]*)(?:\|--?[a-z][a-z0-9-]*)*)\)", line)
        if not arm:
            continue
        for tok in arm.group(1).split("|"):
            (long_flags if tok.startswith("--") else short_flags).add(tok)
    return long_flags, short_flags


def usage_flags(runner, tree_modes):
    m = re.search(r"usage\(\) \{(.*?)\n    # Every flag below", runner, re.S)
    if not m:
        raise SystemExit("check-flag-parity: usage function not found in runner")
    text = expand_mode_placeholders(m.group(1), tree_modes)
    long_flags = set(re.findall(LONG, text))
    short_flags = set(re.findall(r"(?<![\w-])-(?:vv|[a-z])(?![a-z0-9])", text))
    return long_flags, short_flags


def expand_mode_placeholders(text, tree_modes):
    # --mount-MODE and --pwd-MODE stand for one flag per tree mode.
    mounts = " ".join(f"--mount-{mode}" for mode in tree_modes)
    pwds = " ".join(f"--pwd-{mode}" for mode in tree_modes)
    return text.replace("--mount-MODE", mounts).replace("--pwd-MODE", pwds)


def completion_flags(completions):
    # Only the runner flag list, not the umbrella globals after it.
    section = completions.split("# Global flags", 1)[0]
    head, sep, _ = section.partition("flags =")
    if not sep:
        raise SystemExit("check-flag-parity: runner flag list not found in completions")
    tree_modes = re.findall(r'mode = "([a-z]+)";', head)
    if not tree_modes:
        raise SystemExit("check-flag-parity: tree modes not found in completions")
    flags = set()
    for literal in re.findall(r'flag = "([^"]+)"', section):
        if literal.endswith("${m.mode}"):
            prefix = literal[: -len("${m.mode}")]
            flags.update(prefix + mode for mode in tree_modes)
        else:
            flags.add(literal)
    return flags, tree_modes


def main():
    here = Path(__file__).resolve().parent
    root = here.parent
    paths = [Path(p) for p in sys.argv[1:]]
    runner_path = paths[0] if len(paths) > 0 else root / "lib/mkBwrapRunner.nix"
    completions_path = paths[1] if len(paths) > 1 else root / "lib/completions.nix"
    arch_path = paths[2] if len(paths) > 2 else root / "ARCH.md"
    runner = runner_path.read_text(encoding="utf-8")
    completions = completions_path.read_text(encoding="utf-8")
    arch = arch_path.read_text(encoding="utf-8")

    problems = []
    parsed_long, parsed_short = parser_flags(runner)
    if not REFUSED_LEGACY <= parsed_long:
        problems.append(
            "parser no longer refuses a legacy spelling by name; "
            f"update REFUSED_LEGACY in {__file__} (missing: {sorted(REFUSED_LEGACY - parsed_long)})"
        )
    valid = parsed_long - REFUSED_LEGACY

    comp_flags, tree_modes = completion_flags(completions)
    fail(problems, "completions", comp_flags - valid, valid - comp_flags)

    usage_long, usage_short = usage_flags(runner, tree_modes)
    prose_used = USAGE_PROSE_ONLY & usage_long
    if prose_used != USAGE_PROSE_ONLY:
        problems.append(
            "usage prose allowlist is stale; tokens no longer in usage: "
            f"{sorted(USAGE_PROSE_ONLY - usage_long)} (update USAGE_PROSE_ONLY in {__file__})"
        )
    fail(problems, "usage", usage_long - prose_used - valid, valid - usage_long)
    fail(problems, "usage short flags", usage_short - parsed_short, parsed_short - usage_short)

    arch_expanded = expand_mode_placeholders(arch, tree_modes)
    undocumented = sorted(flag for flag in valid if flag not in arch_expanded)
    if undocumented:
        problems.append(f"ARCH.md option table does not mention: {undocumented}")

    if problems:
        for problem in problems:
            print(f"check-flag-parity: {problem}", file=sys.stderr)
        return 1
    print(f"check-flag-parity: {len(valid)} long and {len(parsed_short)} short flags agree across parser, usage, completions and ARCH.md")
    return 0


if __name__ == "__main__":
    sys.exit(main())
