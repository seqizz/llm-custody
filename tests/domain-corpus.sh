#!/usr/bin/env bash
# Runs the shared domain corpus (toolbox/tests/domain-corpus.tsv) against
# lib/net-filter.sh domain_valid, the shell half of the pair. The Rust half
# (toolbox/src/proto.rs validate_domain) runs the same corpus in its unit
# tests, so a change to one validator that the other does not share fails
# here or there instead of at runtime in front of an operator.
#
#   tests/domain-corpus.sh [corpus.tsv] [net-filter.sh]
#
# Defaults resolve against this script's location in the checkout; the
# flake check passes store paths explicitly.
#
# domain_valid expects lowercase input (every caller lowercases first:
# lib/domain-ctl.sh parse_name_args, the runner's domain handling), so the
# harness lowercases the same way. validate_domain lowercases itself.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CORPUS="${1:-$HERE/../toolbox/tests/domain-corpus.tsv}"
NET_FILTER="${2:-$HERE/../lib/net-filter.sh}"

# Byte semantics, so ${#d} in domain_valid counts bytes like Rust len does.
export LC_ALL=C

# shellcheck disable=SC1090
. "$NET_FILTER"

FAILED=0
OKS=0
BADS=0
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in
    ''|'#'*) continue ;;
  esac
  want="${line%%$'\t'*}"
  domain="${line#*$'\t'}"
  # A line without a TAB gives want == line and domain == line; that is a
  # corpus format error, not a validation result.
  case "$line" in
    *$'\t'*) ;;
    *) printf 'FAIL malformed corpus line (no TAB): %s\n' "$line" >&2; FAILED=$((FAILED + 1)); continue ;;
  esac
  lowered="${domain,,}"
  if domain_valid "$lowered"; then got=ok; else got=bad; fi
  case "$want" in
    ok) OKS=$((OKS + 1)) ;;
    bad) BADS=$((BADS + 1)) ;;
    *) printf 'FAIL unknown expectation %q in corpus line: %s\n' "$want" "$line" >&2; FAILED=$((FAILED + 1)); continue ;;
  esac
  if [ "$got" != "$want" ]; then
    printf 'FAIL domain_valid(%s) = %s, corpus wants %s\n' "$domain" "$got" "$want" >&2
    FAILED=$((FAILED + 1))
  fi
done <"$CORPUS"

# An empty or comment-only corpus passing vacuously would silently
# untest both validators, so require live cases on both sides.
if [ "$OKS" -eq 0 ] || [ "$BADS" -eq 0 ]; then
  printf 'FAIL corpus ran %s ok and %s bad cases, want at least one of each\n' "$OKS" "$BADS" >&2
  FAILED=$((FAILED + 1))
fi

if [ "$FAILED" -ne 0 ]; then
  printf 'domain-corpus: %s failure(s) over %s ok and %s bad cases\n' "$FAILED" "$OKS" "$BADS" >&2
  exit 1
fi
printf 'domain-corpus: %s ok and %s bad cases agree with domain_valid\n' "$OKS" "$BADS"