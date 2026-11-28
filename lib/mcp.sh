# MCP profiles served by mcpctl, a separate host tool that serves MCP
# servers to agents through Unix sockets while the credentials stay in its
# host daemon. A profile's client directory `s/` holds one socket per
# server, a static relay binary and `s/files/` for file exchange; mcpctl
# registers "run <s>/mcpctl connect <s>/<server>.sock" in the tool's config
# directory itself. Interpolated into lib/mkBwrapRunner.nix (no Nix
# interpolation in here); reads the runner's MCP_NAMES, TOOL_NAME,
# STATE_DIR, CONFIG_GUEST_DIR, WORKSPACE_HOST/GUEST/ROOT, SAME_PATH,
# DRYRUN, EXTRA_MOUNT_GUESTS and BWRAP_ARGS at call time, and fills the
# MCP_* arrays below for the card and the --dry-run report.
#
# The contract with mcpctl:
#   mcpctl profile assign <tool> --config-dir DIR [--dry-run] [NAME...]
# makes NAME... exactly the set of profiles registered for <tool> in DIR,
# and prints one `NAME<TAB>MOUNT<TAB>FILES<TAB>LEVEL<TAB>SUMMARY` line per
# NAME, in argument order. Exit 2 is a usage problem (an unknown profile),
# 1 any other failure. Its stderr goes straight to the operator.

# One entry per profile served to this session, in --mcp-profile order.
MCP_PROFILES=()
MCP_MOUNTS=()
MCP_FILES=()
MCP_LEVELS=()
MCP_SUMMARIES=()

# The mcpctl binary, from LLMCUSTODY_MCPCTL or PATH. Not part of the
# runner's closure, like the host's own nix: the daemon that owns the
# sockets and the credentials is the operator's install, and the relay copy
# it puts into each profile comes from the binary that ran the command, so
# a second mcpctl pinned by this flake could disagree with the daemon.
# Prints the path, or returns 1 when there is none.
mcp_find() {
  local bin
  if [ -n "${LLMCUSTODY_MCPCTL:-}" ]; then
    bin=$(command -v -- "$LLMCUSTODY_MCPCTL" 2>/dev/null) || return 1
  else
    bin=$(command -v mcpctl 2>/dev/null) || return 1
  fi
  [ -x "$bin" ] || return 1
  printf '%s' "$bin"
}

# Whether two absolute paths overlap: equal, or one inside the other. A
# bind at either one would cover or be covered by a bind at the other.
mcp_overlaps() {
  local a="$1" b="$2"
  [ "$a" = "$b" ] && return 0
  [ "$a" != / ] && [ "$b" != / ] || return 0
  case "$a/" in "$b"/*) return 0 ;; esac
  case "$b/" in "$a"/*) return 0 ;; esac
  return 1
}

# The guest path of a bind is the host path as mcpctl printed it, so it has
# to be one bwrap and the registered command read the same way: absolute,
# no empty, `.` or `..` component, no trailing slash.
mcp_plain_path() {
  case "$1" in
  /) return 1 ;;
  /*) ;;
  *) return 1 ;;
  esac
  case "$1" in
  *//* | */./* | */../* | */. | */.. | */) return 1 ;;
  esac
  return 0
}

# Refuses a profile's MOUNT that would land in or over a tree the jail
# already sees: the workspace (host and jail path), the /workspace and /mnt
# docks, the tool's config directory (host and jail path) and /nix/store.
# Checked on the path as given, which is where the bind lands, and on the
# resolved path, which is what it exposes. Dies on the first conflict.
mcp_check_mount() {
  local name="$1" mount="$2" real i
  local -a roots=() labels=()
  if ! mcp_plain_path "$mount"; then
    err "mcpctl gave profile $name a mount path that is not a plain absolute path: $mount"
    hint "it is bound at the same path inside the jail, so it has to be one"
    exit 1
  fi
  [ -d "$mount" ] || die "mcpctl gave profile $name a mount path that is not a directory: $mount"
  real=$(readlink -f -- "$mount") || die "cannot resolve the mount path of profile $name: $mount"

  roots+=("$WORKSPACE_HOST") labels+=("the workspace")
  roots+=("$WORKSPACE_GUEST") labels+=("the workspace")
  if [ "$SAME_PATH" != "1" ]; then
    roots+=("$WORKSPACE_ROOT") labels+=("the $WORKSPACE_ROOT dock")
  fi
  roots+=(/mnt) labels+=("the /mnt dock")
  roots+=("$STATE_DIR") labels+=("the tool's config directory")
  roots+=("$(readlink -m -- "$STATE_DIR")") labels+=("the tool's config directory")
  roots+=("$CONFIG_GUEST_DIR") labels+=("the tool's config directory")
  roots+=(/nix/store) labels+=("/nix/store")

  for i in "${!roots[@]}"; do
    if mcp_overlaps "$mount" "${roots[$i]}" || mcp_overlaps "$real" "${roots[$i]}"; then
      err "refusing MCP profile $name: its directory $mount overlaps ${labels[$i]} (${roots[$i]})"
      hint "mcpctl keeps profiles under MCPCTL_SOCKETS_DIR, ~/.local/state/mcpctl/sockets by default"
      exit 1
    fi
  done
}

# FILES is the one read-write bind, so it has to be strictly inside MOUNT,
# as given and as resolved: anything else would hand the jail write access
# to a directory mcpctl did not mean to share.
mcp_check_files() {
  local name="$1" mount="$2" files="$3" real_mount real_files
  if ! mcp_plain_path "$files"; then
    die "mcpctl gave profile $name a files path that is not a plain absolute path: $files"
  fi
  [ -d "$files" ] || die "mcpctl gave profile $name a files path that is not a directory: $files"
  real_mount=$(readlink -f -- "$mount") || die "cannot resolve the mount path of profile $name: $mount"
  real_files=$(readlink -f -- "$files") || die "cannot resolve the files path of profile $name: $files"
  case "$files" in
  "$mount"/*) ;;
  *) die "refusing MCP profile $name: its files directory $files is not inside $mount" ;;
  esac
  case "$real_files" in
  "$real_mount"/*) ;;
  *) die "refusing MCP profile $name: its files directory resolves to $real_files, outside $real_mount" ;;
  esac
}

# Splits one tab-separated line into MCP_FIELDS, keeping empty fields
# (read with IFS=$'\t' would merge adjacent tabs, tab being IFS whitespace).
mcp_split() {
  local rest="$1"
  MCP_FIELDS=()
  while [[ "$rest" == *$'\t'* ]]; do
    MCP_FIELDS+=("${rest%%$'\t'*}")
    rest="${rest#*$'\t'}"
  done
  MCP_FIELDS+=("$rest")
}

# Makes the --mcp-profile names exactly the set registered in this jail's
# config directory and records what to bind for each. Per launch, not per
# state dir: called with no names too, so a launch without --mcp-profile
# drops what an earlier launch registered, and a jail never keeps an MCP
# server nobody asked for this time. Without --mcp-profile and without
# mcpctl it does nothing at all, which is the common case and has to stay
# free.
mcp_sync() {
  local bin out rc=0 n i dup
  local -a names=() cmd=() lines=()

  for n in "${MCP_NAMES[@]+"${MCP_NAMES[@]}"}"; do
    case "$n" in
    '' | -*) die "--mcp-profile expects a profile name, got: '$n'" ;;
    esac
    dup=0
    for i in "${names[@]+"${names[@]}"}"; do
      if [ "$i" = "$n" ]; then dup=1; fi
    done
    [ "$dup" = "1" ] || names+=("$n")
  done

  if ! bin=$(mcp_find); then
    if [ "${#names[@]}" -gt 0 ]; then
      err "--mcp-profile needs mcpctl, which was not found"
      if [ -n "${LLMCUSTODY_MCPCTL:-}" ]; then
        hint "LLMCUSTODY_MCPCTL is set to $LLMCUSTODY_MCPCTL, which is not an executable"
      else
        hint "put mcpctl on PATH, or point LLMCUSTODY_MCPCTL at the binary"
      fi
      exit 1
    fi
    # Set but broken is a misconfiguration the operator wants to hear
    # about even on a launch that asked for no profile.
    if [ -n "${LLMCUSTODY_MCPCTL:-}" ]; then
      warn "LLMCUSTODY_MCPCTL is set to $LLMCUSTODY_MCPCTL, which is not an executable"
      hint "MCP registrations left in $STATE_DIR by an earlier launch stay in place"
    fi
    return 0
  fi

  # A dry run changes nothing, and with no names the call would only
  # change something.
  if [ "$DRYRUN" = "1" ] && [ "${#names[@]}" -eq 0 ]; then
    return 0
  fi

  cmd=("$bin" profile assign "$TOOL_NAME" --config-dir "$STATE_DIR")
  [ "$DRYRUN" != "1" ] || cmd+=(--dry-run)
  cmd+=("${names[@]+"${names[@]}"}")
  vlog "mcp: ${cmd[*]}"
  # stdout is the parsed result, stderr goes to the operator unchanged.
  # stdin is closed so a prompt can never block a launch.
  out=$("${cmd[@]}" </dev/null) || rc=$?

  if [ "$rc" -ne 0 ]; then
    if [ "${#names[@]}" -gt 0 ]; then
      err "mcpctl profile assign failed (exit $rc), see its message above"
      [ "$rc" -ne 2 ] || hint "an unknown profile name, or a usage problem: mcpctl profile list"
      exit 1
    fi
    warn "mcpctl could not clear the MCP registrations in $STATE_DIR (exit $rc)"
    hint "an earlier launch may have left MCP servers registered for this jail"
    return 0
  fi

  if [ "${#names[@]}" -eq 0 ]; then
    [ -z "$out" ] || warn "mcpctl printed output for a call without profiles, ignored"
    return 0
  fi

  [ -z "$out" ] || mapfile -t lines <<<"$out"
  if [ "${#lines[@]}" -ne "${#names[@]}" ]; then
    die "mcpctl returned ${#lines[@]} line(s) for ${#names[@]} profile(s)"
  fi
  for i in "${!names[@]}"; do
    mcp_split "${lines[$i]}"
    if [ "${#MCP_FIELDS[@]}" -ne 5 ]; then
      die "mcpctl returned ${#MCP_FIELDS[@]} field(s) instead of 5 for profile ${names[$i]}"
    fi
    if [ "${MCP_FIELDS[0]}" != "${names[$i]}" ]; then
      die "mcpctl answered for profile '${MCP_FIELDS[0]}' where '${names[$i]}' was expected"
    fi
    case "${MCP_FIELDS[3]}" in
    none | read-only | write) ;;
    *) die "mcpctl returned an unknown access level for profile ${names[$i]}: ${MCP_FIELDS[3]}" ;;
    esac
    mcp_check_mount "${names[$i]}" "${MCP_FIELDS[1]}"
    mcp_check_files "${names[$i]}" "${MCP_FIELDS[1]}" "${MCP_FIELDS[2]}"
    MCP_PROFILES+=("${MCP_FIELDS[0]}")
    MCP_MOUNTS+=("${MCP_FIELDS[1]}")
    MCP_FILES+=("${MCP_FIELDS[2]}")
    MCP_LEVELS+=("${MCP_FIELDS[3]}")
    MCP_SUMMARIES+=("${MCP_FIELDS[4]}")
  done
}

# Appends the two binds of every profile to BWRAP_ARGS, at the host path:
# servers return artifact paths as host paths and the registered command
# names the host path, so the jail has to see the same one.
#
# MOUNT read-only is a security boundary: host tools bound to the same
# profile execute MOUNT/mcpctl, so a jail that could write there could make
# the host run its code. FILES lies inside MOUNT and comes after it, since
# bwrap applies mounts in argument order. Called after the extra mounts are
# resolved, to refuse one whose guest path overlaps a profile: a fixed
# mount's bind could shadow the profile, a profile's could shadow the
# mount, and bwrap cannot create a mountpoint inside a read-only tree.
mcp_bind_args() {
  local i g
  for i in "${!MCP_MOUNTS[@]}"; do
    for g in "${EXTRA_MOUNT_GUESTS[@]+"${EXTRA_MOUNT_GUESTS[@]}"}"; do
      if mcp_overlaps "${MCP_MOUNTS[$i]}" "$g"; then
        die "refusing MCP profile ${MCP_PROFILES[$i]}: its directory ${MCP_MOUNTS[$i]} overlaps the extra mount at $g"
      fi
    done
    BWRAP_ARGS+=(--ro-bind "${MCP_MOUNTS[$i]}" "${MCP_MOUNTS[$i]}")
    BWRAP_ARGS+=(--bind "${MCP_FILES[$i]}" "${MCP_FILES[$i]}")
  done
}

# Colour of an access level on the card's scale: green for read-only,
# yellow for write, none for a profile that serves nothing.
mcp_level_colour() {
  case "$1" in
  read-only) printf '%s' "$C_GREEN" ;;
  write) printf '%s' "$C_YELLOW" ;;
  esac
}
