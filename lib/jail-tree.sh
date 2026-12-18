# Tree helpers shared by the runner (workspace copy, workspace masks),
# lib/mount-ctl.sh (every extra mount, at launch and live) and
# lib/sync-back.sh (a copy reset from the host mid-session). Plain shell with
# no Nix interpolation, included into all three via builtins.readFile so
# a copy made at launch, a copy made mid-session and a reset copy are
# produced by the same code.
#
# Callers provide: MASK_PATTERNS (array of --mask globs), the log/vlog/warn/
# hint/die helpers, and git on PATH.

# Identity for the commits made on the host's behalf (jail baseline, change
# tracking). The host .gitconfig may have none, or a signing key whose agent
# isn't reachable here.
JAIL_GIT_IDENT=(-c user.name=llm-custody -c user.email=llm-custody@localhost -c commit.gpgsign=false)

# Copy a host tree into the jail runtime dir, minus its .git - used for
# the workspace and for every extra mount in mode limited|nogit.
jail_copy_tree() {
  local src="$1" dest="$2" entry
  mkdir -p "$dest"
  # dotglob picks up hidden entries (.config, .envrc) but never . or ..;
  # .git is skipped explicitly. --reflink=auto makes this a cheap CoW
  # clone on btrfs/xfs and a normal copy elsewhere.
  shopt -s dotglob nullglob
  for entry in "$src"/*; do
    [ "${entry##*/}" = ".git" ] && continue
    cp -a --reflink=auto -- "$entry" "$dest/" || die "copying $entry into the jail copy at $dest failed"
  done
  # Nested repos (vendored checkouts, plugin managers, submodules) lose
  # their .git as well, directory or gitfile. Their history would hold
  # masked content the same way the top-level one does, and the tracking
  # repo would see each of them as a gitlink rather than files, so their
  # contents could never be synced back. globstar does not descend through
  # symlinked directories, so nothing outside the copy is reached.
  shopt -s globstar
  for entry in "$dest"/**/.git; do
    rm -rf -- "${entry:?nested .git path empty}" || die "removing the nested repo metadata $entry from the jail copy failed"
  done
  shopt -u dotglob nullglob globstar
}

# A tree mode (ro, limited, nogit, overlay, full) coloured by how much
# of the host it exposes, the same scale the session card uses: green for
# a copy or read-only bind, yellow for an overlay that syncs only on
# confirmation, red for the real tree read-write.
jail_mode_label() {
  case "$1" in
  limited | nogit | copy | ro) printf '%s%s%s' "$C_GREEN" "$1" "$C_RESET" ;;
  overlay) printf '%s%s%s' "$C_YELLOW" "$1" "$C_RESET" ;;
  full) printf '%s%s%s' "$C_RED" "$1" "$C_RESET" ;;
  *) printf '%s' "$1" ;;
  esac
}

# Delete every --mask match from a jail copy. Deleting beats shadowing
# with an empty bind: with no .git next to them there is nothing left to
# recover the contents from.
#
# Globs are relative to the root of the tree they are applied to, and
# they are applied to *every* copied tree, not just the workspace: a
# pattern written to keep credentials out of the jail is meant to keep
# them out of a second checkout too.
#
# Must run before jail_init_repo/jail_track_init so neither baseline
# ever contains the masked paths. That ordering is also what keeps the
# masks out of the sync-back diff - copy and tracking baseline agree,
# so the host tree's own copies are never reported as deletions.
jail_apply_masks() {
  local dir="$1" label="$2" path
  [ "${#MASK_PATTERNS[@]}" -gt 0 ] || return 0
  jail_mask_collect "$dir"
  for path in "${MASK_HIT_PATH[@]}"; do
    # A failed rm must not take the whole runner down through errexit, but
    # it leaves masked content in the jail, so it is reported.
    rm -rf -- "$dir/${path:?mask target empty}" || warn "could not remove $path from $label"
  done
  jail_mask_report "$label" removed
}

# Every --mask match under a tree, as two parallel arrays: MASK_HIT_IDX
# (index into MASK_PATTERNS) and MASK_HIT_PATH (tree-relative path).
# Globals rather than stdout because callers need both the paths and the
# pattern behind each one, for the per-pattern report below. A copy is the
# host tree minus .git, so matching the host tree gives exactly what a copy
# would lose, which is what lets --dry-run report masks without copying.
#
# NUL-delimited records: a path with a newline in it would otherwise split
# into two bogus mask targets.
jail_mask_collect() {
  local hostroot="$1" rec
  MASK_HIT_IDX=()
  MASK_HIT_PATH=()
  [ "${#MASK_PATTERNS[@]}" -gt 0 ] || return 0
  while IFS= read -r -d '' rec; do
    MASK_HIT_IDX+=("${rec%%$'\t'*}")
    MASK_HIT_PATH+=("${rec#*$'\t'}")
  done < <(
    # Subshell so the cd and the glob options stay local to the expansion.
    cd "$hostroot" || exit 0
    shopt -s nullglob globstar
    for i in "${!MASK_PATTERNS[@]}"; do
      # shellcheck disable=SC2086
      for entry in ${MASK_PATTERNS[$i]}; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        printf '%s\t%s\0' "$i" "$entry"
      done
    done
    exit 0
  )
}

# Report the last jail_mask_collect for one tree: a summary line with a
# count per pattern, then under -v the matched paths grouped by pattern.
# Patterns with no match stay in the list, since a zero next to a pattern
# is how a typo in it shows up.
jail_mask_report() {
  local label="$1" what="$2" i j n counts=""
  [ "${#MASK_PATTERNS[@]}" -gt 0 ] || return 0
  for i in "${!MASK_PATTERNS[@]}"; do
    n=0
    for j in "${!MASK_HIT_IDX[@]}"; do
      if [ "${MASK_HIT_IDX[$j]}" = "$i" ]; then n=$((n + 1)); fi
    done
    counts="$counts, ${MASK_PATTERNS[$i]}: $n"
  done
  log "--mask: $label, ${#MASK_HIT_PATH[@]} path(s) $what (${counts#, })"
  [ "$VERBOSITY" -ge 2 ] || return 0
  for i in "${!MASK_PATTERNS[@]}"; do
    n=0
    for j in "${!MASK_HIT_IDX[@]}"; do
      if [ "${MASK_HIT_IDX[$j]}" = "$i" ]; then n=$((n + 1)); fi
    done
    if [ "$n" -eq 0 ]; then
      hint "${MASK_PATTERNS[$i]}  (no match)"
      continue
    fi
    hint "${MASK_PATTERNS[$i]}"
    for j in "${!MASK_HIT_IDX[@]}"; do
      [ "${MASK_HIT_IDX[$j]}" = "$i" ] || continue
      hint "  ${MASK_HIT_PATH[$j]}"
    done
  done
}

# Re-init a copy as a fresh repo with a single baseline commit, so in-jail
# git (status/diff/commit/branch) still works with no history to mine.
# The optional subject and body replace the default commit message: the
# sync-back re-inits the repo after a discard or reset, and the message is
# how the agent learns what happened to its tree.
jail_init_repo() {
  local dir="$1" src="$2" label="$3" subject="${4:-llm-custody jail baseline}" body="${5:-}" branch
  local -a msg=(-m "$subject")
  if [ -n "$body" ]; then msg+=(-m "$body"); fi
  # Same branch name as the host checkout so prompts, status lines and
  # the agent's own assumptions about the branch still line up.
  branch=$(git -C "$src" symbolic-ref --quiet --short HEAD 2>/dev/null || echo main)
  git -C "$dir" init -q -b "$branch"
  git -C "$dir" "${JAIL_GIT_IDENT[@]}" add -A
  git -C "$dir" "${JAIL_GIT_IDENT[@]}" commit -q "${msg[@]}" --allow-empty
  git -C "$dir" tag jail-baseline
  vlog "$label: branch $branch, single commit tagged jail-baseline"
}

# Change tracking for the sync-back, in its own git dir under RUNDIR that
# is never mounted into the sandbox. Deliberately not the jail repo
# above: that one is writable by the agent, which could amend its
# baseline away and have changes sync back unreviewed. /.git/ is excluded
# so the jail repo's own objects never count as changes.
jail_track_init() {
  local worktree="$1" track="$2"
  GIT_DIR="$track" GIT_WORK_TREE="$worktree" git init -q
  mkdir -p "$track/info"
  printf '/.git/\n' >"$track/info/exclude"
  GIT_DIR="$track" GIT_WORK_TREE="$worktree" git "${JAIL_GIT_IDENT[@]}" add -A
  GIT_DIR="$track" GIT_WORK_TREE="$worktree" git "${JAIL_GIT_IDENT[@]}" commit -q -m "llm-custody tracking baseline" --allow-empty
  jail_ignored_baseline "$worktree" "$track"
}

# Baseline for syncing gitignored files back, kept in the tracking git dir
# (so never mounted into the sandbox) and written whenever a copy starts to
# match the host tree: at creation and after a reset from the host.
#   ignored.list  NUL-separated tree-relative paths of the gitignored files
#                 and symlinks the tree holds at that moment
#   stamp         empty file whose mtime is that moment
# A listed path whose ctime in the copy is newer than the stamp was modified
# in the jail; an ignored path missing from the list was created there. The
# listing is a directory walk and the later check one lstat per path, so
# large ignored trees (node_modules, data dirs) cost no content reads.
#
# The stamp is written last and removed first: a baseline that could not be
# listed leaves no stamp behind, which turns the ignored-file sync off for
# the tree instead of running it against a stale list.
jail_ignored_baseline() {
  local worktree="$1" track="$2" dir="$2/llm-custody"
  rm -f -- "$dir/stamp"
  if mkdir -p -- "$dir" &&
    GIT_DIR="$track" GIT_WORK_TREE="$worktree" git -C "$worktree" ls-files -z --others --ignored --exclude-standard >"$dir/ignored.list.new" 2>/dev/null &&
    mv -f -- "$dir/ignored.list.new" "$dir/ignored.list" &&
    touch -- "$dir/stamp"; then
    return 0
  fi
  rm -f -- "$dir/ignored.list.new" "$dir/ignored.list" "$dir/stamp"
  warn "could not list the gitignored files of $worktree, changes to them will not sync back"
}

# Repo facts of a tree root $1, for naming it in the jail: JAIL_REPO_COMMON
# (canonical common dir), JAIL_REPO_NAME (the main checkout's directory
# name, or a bare repo's minus .git) and JAIL_REPO_WT (a worktree's own
# directory name, empty for the main checkout). Fails for a tree that is no
# repo root, and for a submodule checkout, whose .git names the
# superproject's modules dir.
jail_repo_of() {
  local dir="$1" common gd
  JAIL_REPO_COMMON=""
  JAIL_REPO_NAME=""
  JAIL_REPO_WT=""
  if [ -d "$dir/.git" ]; then
    common=$(readlink -f -- "$dir/.git")
    JAIL_REPO_NAME=$(basename -- "$(readlink -f -- "$dir")")
  elif [ -f "$dir/.git" ]; then
    command -v git >/dev/null 2>&1 || return 1
    gd=$(git -C "$dir" rev-parse --path-format=absolute --git-dir 2>/dev/null) || return 1
    common=$(git -C "$dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
    [ "$(dirname -- "$gd")" = "$common/worktrees" ] || return 1
    common=$(readlink -f -- "$common")
    JAIL_REPO_WT=$(basename -- "$(readlink -f -- "$dir")")
    if [ "$(basename -- "$common")" = ".git" ]; then
      JAIL_REPO_NAME=$(basename -- "$(dirname -- "$common")")
    else
      JAIL_REPO_NAME=$(basename -- "$common" .git)
    fi
  else
    return 1
  fi
  JAIL_REPO_COMMON="$common"
}

# The root of the checkout that directory $1 is a subdirectory of, printed
# only when HEAD tracks that directory: an untracked or ignored directory
# inside some outer repo (a home directory kept in git, a build tree) is a
# project of its own and keeps its own name.
jail_repo_top() {
  local dir="$1" top
  command -v git >/dev/null 2>&1 || return 1
  top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || return 1
  [ -n "$top" ] || return 1
  git -C "$dir" rev-parse --verify -q "HEAD:./" >/dev/null 2>&1 || return 1
  printf '%s' "$top"
}

# The derived name of an extra mount of host tree $1, used when neither a
# guest path nor a name was given: a worktree as REPO-worktree-WT, the main
# checkout of the repo the launch directory is a worktree of ($2, that
# repo's common dir) as REPO-main, since the launch directory already holds
# the plain repo name, and anything else by its directory name.
jail_mount_name() {
  local host="$1" pwd_common="${2:-}"
  if [ -d "$host" ] && jail_repo_of "$host"; then
    if [ -n "$JAIL_REPO_WT" ]; then
      printf '%s-worktree-%s' "$JAIL_REPO_NAME" "$JAIL_REPO_WT"
      return 0
    fi
    if [ -n "$pwd_common" ] && [ "$JAIL_REPO_COMMON" = "$pwd_common" ]; then
      printf '%s-main' "$JAIL_REPO_NAME"
      return 0
    fi
  fi
  basename -- "$host"
}

# One key of a key=value record (the mount controller's records under
# RUNDIR/mounts), empty when the key or the file is missing.
record_get() {
  local file="$1" key="$2" line
  [ -r "$file" ] || return 0
  while IFS= read -r line; do
    case "$line" in
    "$key="*)
      printf '%s' "${line#"$key="}"
      return 0
      ;;
    esac
  done <"$file"
}

# core.hooksPath of the repo at tree $1, empty when unset. Only reads
# config: nothing the jail wrote there is run by this.
jail_hookspath() {
  git -C "$1" config --get core.hooksPath 2>/dev/null || true
}

# Warn when core.hooksPath of a repo the jail could write to changed since
# $2 was recorded. In-jail git is pinned by the wrapper, but a plain git run
# on the host later honours whatever the jail wrote. $1 is the tree, $3 how
# the warning names it.
jail_hookspath_check() {
  local host="$1" pre="$2" label="$3" post
  post=$(jail_hookspath "$host")
  [ "$post" != "$pre" ] || return 0
  warn "core.hooksPath of $label ($host) changed during this run"
  hint "(was: [${pre:-unset}], now: [${post:-unset}])"
  hint "plain git run outside the jail on this repo will honor whatever it points to now - review before trusting it."
}
