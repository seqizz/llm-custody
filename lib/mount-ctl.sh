# llm-custody mount controller.
#
# Attaches a host tree to a running jail, and detaches it again, without
# restarting anything. One implementation for three callers: the runner at
# launch (every --mount-MODE goes through here), the operator from a
# second terminal ($RUNDIR/mount, `llm-custody mount`, or a terminal
# keybinding), and the request broker when the operator approves an agent's
# `custody-request --mount`.
#
# How a mount reaches a jail that is already running: the netns holder owns
# a mount namespace whose mounts are all `shared`, and bwrap marks the jail's
# tree `slave` to it. A bind made in the holder on a directory the jail has
# bound (a "dock": /workspace and /mnt are both bound from $RUNDIR/dock/*)
# propagates into the jail at the same relative path, and an umount in the
# holder propagates the same way. Nothing here enters the jail's own
# namespaces, and the jail cannot do any of this itself (CAP_SYS_ADMIN is
# dropped there).
#
# A guest path whose parent is not a dock cannot arrive by propagation, so
# the runner accepts one only at launch, as a `fixed` mount. Its guest path
# gets an anchor: an empty directory (or file) bound read-only onto itself
# in the holder under RUNDIR/dock/fixed, which bwrap binds at the guest
# path. bwrap's bind then is a slave of the anchor, so the tree itself is
# mounted on top of the anchor's root afterwards (attach-fixed, while bwrap
# waits on its --block-fd) and reaches the jail by propagation like a dock
# mount. Mounted before bwrap, it would be the topmost mount at the path
# bwrap binds, bwrap would bind the tree instead of the anchor, and nothing
# could ever be detached from that copy. A removal unmounts the tree and
# leaves the anchor, so the guest path stays a slot a later add can fill.
#
# The launch directory has a record here too (mounts/@pwd), so sync, reset
# and discard reach it by name. The runner binds it, so it cannot be
# removed or remounted.
#
# A git worktree bound directly (ro, full, overlay) has its .git as a file
# naming the main repo's common dir by host path, which the jail does not
# have. The common dir is bound under a third dock instead
# (GIT_DOCK_SRC, /run/llmcustody-git/<name> in the jail), and the tree's
# .git file is shadowed with one pointing there; see git_attach.
#
# Invocation: mount-ctl RUNDIR <command> [args]. The runner writes
# RUNDIR/mount.env with everything else (holder pid, docks, masks, excludes).
#
# Wrapped by lib/mount-ctl.nix, which prepends SYNC_BACK, lib/log.sh (the
# log/warn/die helpers) and lib/jail-tree.sh.

RUNDIR=""
VERBOSITY=1
# Everything below is set by RUNDIR/mount.env, written by the runner with
# `declare -p`. Declared here first so a missing key reads as empty rather
# than as an unbound variable.
HOLDER_PID=""
MASK_PATTERNS=()
SYNC_EXCLUDES=()
SYNC_MANIFEST=""
DOCK_GUESTS=()
DOCK_SRCS=()
WORKSPACE_GUEST=""
GIT_DOCK_SRC=""
GIT_DOCK_GUEST=""
PWD_REPO_COMMON=""

usage() {
  cat <<'USAGE'
Usage: mount add [--mode MODE] [--no-mask] [--guest PATH] [--name NAME] HOSTPATH
       mount remove [--auto|--discard] NAME|GUESTPATH
       mount remount --mode MODE [--auto|--discard] NAME|GUESTPATH
       mount sync NAME|GUESTPATH
       mount reset [--yes] NAME|GUESTPATH
       mount discard [--yes] NAME|GUESTPATH
       mount diff NAME|GUESTPATH
       mount list
       mount docks

  add      attach HOSTPATH to the running jail
           --mode ro       read-only bind (default)
                  full     the real tree, read-write - writes hit the host
                  limited  a copy re-initialised as a baseline-only repo,
                           synced back on request and at exit (alias: copy)
                  nogit    the same copy without a repo
                  overlay  copy-on-write over the real tree, synced back
                           only on explicit confirmation
           --guest PATH    where the jail sees it (default: under the first
                           dock, named after HOSTPATH)
           --name NAME     the mount's name, for remove and list
           --no-mask       leave the session's --mask globs out for this
                           tree: nothing is deleted from its copy or
                           shadowed, and a reset keeps it that way
  remove   detach it again. A copy or overlay is offered for sync-back
           first; --auto syncs a copy without asking, --discard skips it.
           A fixed mount leaves its guest path behind as an empty slot,
           which add --guest PATH fills again
  remount  remove, then add the same host path at the same guest path in
           another mode (sync options as for remove). A tree added with
           --no-mask stays unmasked
  sync     review and sync one tree back to the host
  reset    make a copied tree match the host tree again, masks re-applied
  discard  drop a copied tree's changes since its last sync
           (reset and discard ask before deleting work, unless --yes)
  diff     per-file review of one tree's unsynced changes, read only
  list     the mounts of this session, @pwd being the launch directory
  docks    the guest directories a live mount can land in
USAGE
  exit 0
}

if [ $# -lt 1 ]; then usage; fi
RUNDIR="$1"
shift
[ -d "$RUNDIR" ] || die "no such session runtime dir: $RUNDIR"
[ -r "$RUNDIR/mount.env" ] || die "$RUNDIR/mount.env missing - this session's runner predates live mounts, or has already ended"
# shellcheck source=/dev/null
. "$RUNDIR/mount.env"
if [ -z "$HOLDER_PID" ] || ! kill -0 "$HOLDER_PID" 2>/dev/null; then
  die "the session's namespace holder (pid ${HOLDER_PID:-?}) is gone"
fi

MOUNTS_DIR="$RUNDIR/mounts"
ANCHORS_DIR="$RUNDIR/anchors"
mkdir -p "$MOUNTS_DIR"
# The record name of the launch directory. '@' is refused in a mount name,
# so no mount can take it.
PWD_NAME="@pwd"
# Set by shadow_masks when a mask could not be shadowed, for attach-fixed,
# which treats that as a failed attach.
SHADOW_FAILED=0

holder() {
  nsenter -U -m -t "$HOLDER_PID" --preserve-credentials -- "$@"
}

# Bind $1 at $2 with mount options $3, as a mount with a propagation group
# of its own. A plain bind of a host path joins the peer group of the mount
# it was taken from, so every mount later made under it (mask shadows, the
# read-only worktrees/ of a git common dir) also appears at that host path
# in the holder and in every jail view of it, and a bind whose source path
# runs through such a read-only copy inherits its read-only flag. Bound at
# a staging point first, made private, then moved into place: attached
# under a dock's shared parent it gets a fresh group, which the jail's copy
# follows. The staging root is a private mount itself, because the kernel
# refuses to move a mount out of a shared parent. Verified on the
# operator's host on 2026-12-15: no mount under the source path afterwards,
# in the holder or the jail, and a read-write bind under a read-only one
# stays writable.
holder_bind_own() {
  local src="$1" dst="$2" opts="$3" root="$RUNDIR/stage" stage rc=0
  mkdir -p "$root"
  if ! holder mountpoint -q "$root"; then
    { holder mount --bind "$root" "$root" && holder mount --make-private "$root"; } || return 1
  fi
  if [ -d "$src" ]; then
    stage=$(mktemp -d "$root/s.XXXXXX")
  else
    stage=$(mktemp "$root/s.XXXXXX")
  fi
  if holder mount --bind -o "$opts" "$src" "$stage"; then
    if ! { holder mount --make-private "$stage" && holder mount --move "$stage" "$dst"; }; then
      rc=1
      holder umount "$stage" 2>/dev/null || true
    fi
  else
    rc=1
  fi
  # rmdir and rm -f only: should the umount above have failed, the staging
  # point still shows the host tree, and a recursive delete would go into it.
  if [ -d "$stage" ]; then rmdir "$stage" 2>/dev/null || true; else rm -f "$stage" 2>/dev/null || true; fi
  return "$rc"
}

# The dirty watcher recounts on SIGUSR1; without it the unsynced counts
# after a sync, reset or removal lag by up to one watch interval. No pid
# file (--watch-interval 0) makes this a quiet no-op.
kick_watcher() {
  kill -USR1 "$(cat "$RUNDIR/dirty.pid" 2>/dev/null)" 2>/dev/null || true
}

# Set one key of a record, replacing its line or appending one, through a
# temporary file so a reader never sees half of it.
record_set() {
  local file="$1" key="$2" value="$3" line found=0
  : >"$file.tmp"
  while IFS= read -r line; do
    case "$line" in
    "$key="*)
      printf '%s=%s\n' "$key" "$value" >>"$file.tmp"
      found=1
      ;;
    *) printf '%s\n' "$line" >>"$file.tmp" ;;
    esac
  done <"$file"
  [ "$found" = "1" ] || printf '%s=%s\n' "$key" "$value" >>"$file.tmp"
  mv -f "$file.tmp" "$file"
}

# The anchor whose guest path is $1, as its holder-side mountpoint.
anchor_point() {
  local want="$1" rec
  for rec in "$ANCHORS_DIR"/*/record; do
    [ -r "$rec" ] || continue
    if [ "$(record_get "$rec" guest)" = "$want" ]; then
      record_get "$rec" point
      return 0
    fi
  done
  return 1
}

# The mount whose name or guest path is $1, as its record directory.
find_mount() {
  local want="$1" dir
  for dir in "$MOUNTS_DIR"/*/; do
    [ -r "$dir/record" ] || continue
    if [ "$(record_get "$dir/record" name)" = "$want" ] ||
      [ "$(record_get "$dir/record" guest)" = "$want" ]; then
      printf '%s' "${dir%/}"
      return 0
    fi
  done
  return 1
}

# Holder-side mountpoint for a guest path: DOCKSRC/<basename> when the guest
# path's parent is a dock (attachable and detachable live), empty otherwise.
dock_point() {
  local guest="$1" parent base i
  parent=$(dirname -- "$guest")
  base=$(basename -- "$guest")
  for i in "${!DOCK_GUESTS[@]}"; do
    if [ "${DOCK_GUESTS[$i]}" = "$parent" ]; then
      printf '%s/%s' "${DOCK_SRCS[$i]}" "$base"
      return 0
    fi
  done
  return 1
}

# Overlayfs reads its option string with ',' and ':' as separators, so a
# layer path containing one has to be escaped (bwrap does the same inside
# its --overlay handling).
ovl_escape() {
  local p="$1"
  p="${p//\\/\\\\}"
  p="${p//,/\\,}"
  p="${p//:/\\:}"
  printf '%s' "$p"
}

# What the --mask globs match in a directly bound tree, reported the way a
# copy reports its deletions, plus the warning for a tree bound with its
# .git: an empty bind over a path does not reach the blobs in history.
mask_report_direct() {
  local hostroot="$1" label="$2"
  [ "${#MASK_PATTERNS[@]}" -gt 0 ] || return 0
  jail_mask_collect "$hostroot"
  jail_mask_report "$label" "shadowed with empty binds"
  [ "${#MASK_HIT_PATH[@]}" -gt 0 ] || return 0
  # -e: a worktree's .git is a file, and its history is reachable through
  # the common dir git_attach binds.
  if [ -e "$hostroot/.git" ]; then
    warn "$label is bound along with its .git, so masked content is still"
    hint "readable from history (git show HEAD:<path>). Only a copy (mode"
    hint "limited|nogit) removes it outright."
  fi
}

# Shadow every --mask match of a directly bound tree with an empty read-only
# file/dir, as child mounts of the tree's own bind so they propagate into the
# jail along with it. Weaker than deleting from a copy (see
# mask_report_direct).
#
# $5 = quiet skips the report: a fixed mount reports at add time, in the
# launch output, and is shadowed later by attach-fixed, whose output goes to
# a log.
shadow_masks() {
  local hostroot="$1" point="$2" mdir="$3" label="$4" quiet="${5:-}" entry n=0
  [ "${#MASK_PATTERNS[@]}" -gt 0 ] || return 0
  [ "$quiet" = "quiet" ] || mask_report_direct "$hostroot" "$label"
  jail_mask_collect "$hostroot"
  [ "${#MASK_HIT_PATH[@]}" -gt 0 ] || return 0
  mkdir -p "$mdir"
  for entry in "${MASK_HIT_PATH[@]}"; do
    n=$((n + 1))
    if [ -d "$hostroot/$entry" ] && [ ! -L "$hostroot/$entry" ]; then
      mkdir -p "$mdir/$n"
    else
      : >"$mdir/$n"
    fi
    if ! holder mount --bind -o ro,nosuid,nodev "$mdir/$n" "$point/$entry"; then
      warn "could not shadow $entry in $label"
      SHADOW_FAILED=1
    fi
  done
}

# For a worktree root $1 (its .git a file): WT_COMMON, the main repo's
# common dir, and WT_ADMIN, the name of this worktree's admin entry under
# WT_COMMON/worktrees. Fails for anything else, a submodule checkout (whose
# .git names the superproject's modules dir) included.
worktree_of() {
  local host="$1" gd cd
  [ -f "$host/.git" ] || return 1
  command -v git >/dev/null 2>&1 || return 1
  gd=$(git -C "$host" rev-parse --path-format=absolute --git-dir 2>/dev/null) || return 1
  cd=$(git -C "$host" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  [ "$(dirname -- "$gd")" = "$cd/worktrees" ] || return 1
  WT_COMMON="$cd"
  WT_ADMIN="${gd##*/}"
}

# Make in-jail git work in a directly bound worktree (the record in $1):
# its common dir under the git dock, and the pointer files that tie the two
# together inside the jail without touching the host's. The tree's own .git
# file is shadowed by the caller (attach_content for a mount, the runner's
# bwrap arguments for the launch directory) with $mdir/dotgit, written here.
#
#   full     common dir read-write, so commits land in the host repo.
#            worktrees/ read-only with this worktree's own entry (index,
#            HEAD) bound read-write on top: the other worktrees' gitdir
#            files name host paths the jail cannot see, so an in-jail
#            `git worktree prune` (or gc's) would delete their admin dirs.
#   ro       common dir read-only.
#   overlay  common dir as a second overlay whose upper layer is never
#            synced: git works fully in the jail, and nothing it writes
#            reaches the host repo.
#
# In every mode the entry's gitdir back-pointer is shadowed with the jail
# path, so the jail never sees its own worktree as prunable, and hooks/ is
# read-only (the in-jail git wrapper pins core.hooksPath to it).
#
# $2 names the git dock entry, the record name by default. The runner names
# the launch directory's after its repo (see PWD_WORKTREE there).
git_attach() {
  local mdir="$1" rec host guest mode name gdock jail gup gwork
  rec="$mdir/record"
  host=$(record_get "$rec" host)
  guest=$(record_get "$rec" guest)
  mode=$(record_get "$rec" mode)
  name="${2:-$(record_get "$rec" name)}"
  worktree_of "$host" || return 0
  [ -n "$GIT_DOCK_SRC" ] || {
    warn "$guest is a git worktree, but this session has no git dock: in-jail git will not find its repo"
    return 0
  }
  gdock="$GIT_DOCK_SRC/$name"
  jail="$GIT_DOCK_GUEST/$name"
  mkdir -p "$gdock"
  # Recorded before the first mount, so git_detach also cleans up after a
  # failure halfway through.
  record_set "$rec" gitdock "$gdock"
  case "$mode" in
  full)
    holder_bind_own "$WT_COMMON" "$gdock" nosuid,nodev || return 1
    holder_bind_own "$WT_COMMON/worktrees" "$gdock/worktrees" ro,nosuid,nodev || return 1
    holder_bind_own "$WT_COMMON/worktrees/$WT_ADMIN" "$gdock/worktrees/$WT_ADMIN" nosuid,nodev || return 1
    ;;
  ro)
    holder_bind_own "$WT_COMMON" "$gdock" ro,nosuid,nodev || return 1
    ;;
  overlay)
    gup="$mdir/git-upper"
    gwork="$mdir/git-work"
    mkdir -p "$gup" "$gwork"
    holder mount -t overlay overlay \
      -o "lowerdir=$(ovl_escape "$WT_COMMON"),upperdir=$(ovl_escape "$gup"),workdir=$(ovl_escape "$gwork"),userxattr,nosuid,nodev" \
      "$gdock" || return 1
    ;;
  *) return 0 ;;
  esac
  printf 'gitdir: %s/worktrees/%s\n' "$jail" "$WT_ADMIN" >"$mdir/dotgit"
  printf '%s/.git\n' "$guest" >"$mdir/backptr"
  holder mount --bind -o ro,nosuid,nodev "$mdir/backptr" "$gdock/worktrees/$WT_ADMIN/gitdir" ||
    warn "could not shadow the gitdir back-pointer of $guest: an in-jail prune may see it as stale"
  if [ -d "$WT_COMMON/hooks" ]; then
    holder mount --bind -o ro,nosuid,nodev "$WT_COMMON/hooks" "$gdock/hooks" ||
      warn "could not bind the hooks of $WT_COMMON read-only"
  fi
  vlog "$guest is a worktree of $WT_COMMON, bound at $jail (mode $mode)"
}

# Detach what git_attach mounted for the record in $1, if anything.
git_detach() {
  local rec="$1/record" gdock
  gdock=$(record_get "$rec" gitdock)
  [ -n "$gdock" ] || return 0
  if ! holder umount -R "$gdock" 2>/dev/null; then
    holder umount -l "$gdock" 2>/dev/null || warn "could not detach the git dir at $gdock"
  fi
  rmdir "$gdock" 2>/dev/null || true
}

# The holder-side mount that puts a prepared tree (the record in $1) at its
# mountpoint, plus the read-only hooks bind of a full tree and the mask
# shadows of every directly bound one. Separate from cmd_add because a fixed
# mount prepared at launch is attached only once bwrap has bound its anchor
# (attach-fixed). Returns 1 when the tree itself could not be mounted.
#
# nosuid,nodev on every bind, as bwrap sets them on its own: a mount that
# reaches the jail by propagation carries only the flags it was made with.
attach_content() {
  local mdir="$1" quiet="${2:-}" rec host guest mode point copy upper work hooks masked=1
  rec="$mdir/record"
  [ "$(record_get "$rec" nomask)" != "1" ] || masked=0
  host=$(record_get "$rec" host)
  guest=$(record_get "$rec" guest)
  mode=$(record_get "$rec" mode)
  point=$(record_get "$rec" point)
  copy=$(record_get "$rec" copy)
  upper=$(record_get "$rec" upper)
  work=$(record_get "$rec" work)
  case "$mode" in
  ro)
    if ! holder_bind_own "$host" "$point" ro,nosuid,nodev; then
      err "binding $host failed"
      return 1
    fi
    if [ "$masked" = "1" ] && [ -d "$host" ]; then shadow_masks "$host" "$point" "$mdir/masks" "$guest" "$quiet"; fi
    ;;
  full)
    if ! holder_bind_own "$host" "$point" nosuid,nodev; then
      err "binding $host failed"
      return 1
    fi
    # The real tree is writable, its hooks are not: a jailed agent must not
    # be able to plant git hooks that run on the host later. (In-jail git
    # already pins core.hooksPath to the workspace's hooks, so these never
    # fire inside the jail either way.)
    hooks="$host/.git/hooks"
    if [ -d "$hooks" ]; then
      holder mount --bind -o ro,nosuid,nodev "$hooks" "$point/.git/hooks" || warn "could not bind $hooks read-only"
    fi
    # The repo config stays writable, so core.hooksPath is recorded now and
    # compared on remove and at session exit (jail_hookspath_check).
    if [ -e "$host/.git" ]; then
      record_set "$rec" hookscheck 1
      record_set "$rec" hookspath "$(jail_hookspath "$host")"
    fi
    # A main checkout with worktrees: their gitdir files name host paths the
    # jail cannot see, so an in-jail prune would delete their admin dirs.
    if [ -d "$host/.git/worktrees" ]; then
      holder mount --bind -o ro,nosuid,nodev "$host/.git/worktrees" "$point/.git/worktrees" ||
        warn "could not bind $host/.git/worktrees read-only"
    fi
    if [ "$masked" = "1" ] && [ -d "$host" ]; then shadow_masks "$host" "$point" "$mdir/masks" "$guest" "$quiet"; fi
    ;;
  limited | nogit)
    if ! holder_bind_own "$copy" "$point" nosuid,nodev; then
      err "binding the copy of $host failed"
      return 1
    fi
    ;;
  overlay)
    if ! holder mount -t overlay overlay \
      -o "lowerdir=$(ovl_escape "$host"),upperdir=$(ovl_escape "$upper"),workdir=$(ovl_escape "$work"),userxattr,nosuid,nodev" \
      "$point"; then
      err "overlay mount of $host failed"
      hint "unprivileged overlayfs needs kernel >= 5.11 and an upper layer on a filesystem"
      hint "with user xattr support (tmpfs: kernel >= 6.6); try --tmpdir on disk"
      return 1
    fi
    [ "$masked" != "1" ] || shadow_masks "$host" "$point" "$mdir/masks" "$guest" "$quiet"
    ;;
  esac
  case "$mode" in
  ro | full | overlay)
    if ! git_attach "$mdir"; then
      err "binding the git common dir of the worktree $host failed"
      git_detach "$mdir"
      holder umount -R "$point" 2>/dev/null || true
      return 1
    fi
    if [ -s "$mdir/dotgit" ]; then
      holder mount --bind -o ro,nosuid,nodev "$mdir/dotgit" "$point/.git" || {
        err "shadowing the .git file of $host failed"
        git_detach "$mdir"
        holder umount -R "$point" 2>/dev/null || true
        return 1
      }
    fi
    ;;
  esac
  record_set "$rec" attached 1
}

# Runner only: git_attach for the launch directory, which bwrap binds
# itself. Prints the .git shadow file for the runner to bind over the
# tree's .git; prints nothing for a tree that needs none.
cmd_attach_git() {
  local mdir
  mdir=$(find_mount "${1:-}") || die "attach-git: no mount named ${1:-?}"
  case "${2:-}" in */* | . | ..) die "attach-git: not usable as a git dock name: $2" ;; esac
  if ! git_attach "$mdir" "${2:-}"; then
    git_detach "$mdir"
    die "binding the git common dir of $(record_get "$mdir/record" host) failed"
  fi
  if [ -s "$mdir/dotgit" ]; then printf '%s\n' "$mdir/dotgit"; fi
}

cmd_add() {
  local mode="ro" guest="" name="" host="" allow_fixed=0 point="" fixed=0 new_anchor=0
  local mdir copy track upper work label nomask=0 flags
  while [ $# -gt 0 ]; do
    case "$1" in
    --mode)
      [ $# -ge 2 ] || die "--mode needs a value"
      mode="$2"
      shift 2
      ;;
    --guest)
      [ $# -ge 2 ] || die "--guest needs a value"
      guest="$2"
      shift 2
      ;;
    --name)
      [ $# -ge 2 ] || die "--name needs a value"
      name="$2"
      shift 2
      ;;
    --no-mask)
      nomask=1
      shift
      ;;
    # Launch-time only: the runner can still anchor a non-dock guest path
    # for bwrap to bind, a live caller cannot.
    --allow-fixed)
      allow_fixed=1
      shift
      ;;
    -h | --help) usage ;;
    --)
      shift
      break
      ;;
    -*) die "add: unknown option: $1" ;;
    *)
      [ -z "$host" ] || die "add takes exactly one host path"
      host="$1"
      shift
      ;;
    esac
  done
  [ -n "$host" ] || [ $# -eq 0 ] || {
    host="$1"
    shift
  }
  [ -n "$host" ] || die "add: which host path?"
  case "$mode" in
  copy) mode="limited" ;;
  ro | full | limited | nogit | overlay) ;;
  *) die "add: --mode expects ro|full|limited|nogit|overlay, got: $mode" ;;
  esac
  case "$host" in /*) ;; *) host="$(pwd)/$host" ;; esac
  [ -e "$host" ] || die "mount path does not exist: $host"

  if [ -z "$name" ]; then
    # Repo based for worktrees and the launch directory's main checkout,
    # the directory name otherwise; the runner names launch-time mounts
    # with the same function.
    name=$(jail_mount_name "$host" "$PWD_REPO_COMMON")
    case "$name" in
    / | . | ..)
      err "cannot derive a mount name from '$host'"
      hint "pass one: --name NAME"
      exit 1
      ;;
    esac
    # Two trees of the same basename are an ordinary case (two checkouts of
    # one repo): the second one gets a numbered name instead of an error,
    # since the name is only how remove/list refer to it. A guest path
    # collision below is still an error - that one the agent would notice.
    if [ -d "$MOUNTS_DIR/$name" ]; then
      local n=2
      while [ -d "$MOUNTS_DIR/$name-$n" ]; do n=$((n + 1)); done
      name="$name-$n"
    fi
  fi
  case "$name" in
  "" | . | .. | */* | @*) die "not usable as a mount name: $name (pass one: --name NAME)" ;;
  esac
  [ ! -d "$MOUNTS_DIR/$name" ] || die "a mount named $name already exists (see: list)"

  if [ -z "$guest" ]; then
    [ "${#DOCK_GUESTS[@]}" -gt 0 ] || die "this session has no dock to attach a live mount under"
    guest="${DOCK_GUESTS[0]}/$name"
  fi
  case "$guest" in /*) ;; *) die "--guest must be an absolute path: $guest" ;; esac
  guest="${guest%/}"
  [ "$guest" != "$WORKSPACE_GUEST" ] || die "$guest is the workspace itself"
  if find_mount "$guest" >/dev/null; then
    die "something is already mounted at $guest (see: list)"
  fi
  for i in "${!DOCK_GUESTS[@]}"; do
    [ "$guest" != "${DOCK_GUESTS[$i]}" ] || die "$guest is a dock directory, mount under it instead"
  done

  if point=$(dock_point "$guest"); then
    fixed=0
  elif point=$(anchor_point "$guest"); then
    # A slot a removed fixed mount left behind: its anchor is still bound at
    # the guest path, and the tree goes on top of it again. The anchor was
    # made for a directory or for a file, and a mount on it has to match.
    fixed=1
    if [ -d "$host" ] && [ ! -d "$point" ]; then
      die "$guest was anchored for a single file, $host is a directory"
    fi
    if [ ! -d "$host" ] && [ -d "$point" ]; then
      die "$guest was anchored for a directory, $host is a file"
    fi
  elif [ "$allow_fixed" = "1" ]; then
    fixed=1
    new_anchor=1
    point="$RUNDIR/dock/fixed/$name"
    [ ! -e "$ANCHORS_DIR/$name" ] || die "an anchor named $name already exists"
  else
    err "$guest is not directly under a dock, so it cannot be attached to a running jail"
    hint "live mounts go under: ${DOCK_GUESTS[*]:-(none)}"
    exit 1
  fi

  mdir="$MOUNTS_DIR/$name"
  label="mount $guest"
  mkdir -p "$mdir" "$(dirname -- "$point")"
  # The docks are read-only inside the jail, so nothing there can be the
  # agent's; checked anyway, because a symlink at the mountpoint would send
  # the holder-side bind wherever it points.
  if [ -L "$point" ] || [ -L "$(dirname -- "$point")" ]; then
    rm -rf "$mdir"
    die "$point is a symlink - refusing to mount over it"
  fi

  if [ ! -d "$host" ]; then
    # Single file: nothing to copy into a repo or diff against a baseline, so
    # it is bound directly in every mode, read-only unless asked otherwise.
    if [ "$mode" != "ro" ] && [ "$mode" != "full" ]; then
      warn "$host is a file - bound directly, writes hit the host immediately"
      mode="full"
    fi
  fi
  # An existing anchor is a read-only mount already of the right type.
  if [ "$fixed" = "0" ] || [ "$new_anchor" = "1" ]; then
    if [ -d "$host" ]; then mkdir -p "$point"; else : >"$point"; fi
  fi

  if [ "$new_anchor" = "1" ]; then
    if ! holder mount --bind -o ro,nosuid,nodev "$point" "$point"; then
      rm -rf "$mdir"
      die "binding the anchor for $guest failed"
    fi
    mkdir -p "$ANCHORS_DIR/$name"
    printf 'guest=%s\npoint=%s\n' "$guest" "$point" >"$ANCHORS_DIR/$name/record"
  fi

  copy=""
  track=""
  upper=""
  work=""
  # The sixth manifest field, which carries the choice to the sync-back.
  flags=""
  if [ "$nomask" = "1" ]; then
    flags=$'\tnomask'
    if [ -d "$host" ] && [ "${#MASK_PATTERNS[@]}" -gt 0 ]; then
      warn "$label is unmasked, as asked: the ${#MASK_PATTERNS[@]} --mask glob(s) of this session do not apply to it"
    fi
  fi
  case "$mode" in
  limited | nogit)
    command -v git >/dev/null 2>&1 || die "mode $mode needs git (it records the baseline used for sync-back)"
    copy="$mdir/copy"
    track="$mdir/track.git"
    log "mode $mode - copying $host into $RUNDIR (history stays on the host)"
    jail_copy_tree "$host" "$copy"
    [ "$nomask" = "1" ] || jail_apply_masks "$copy" "the copy of $host"
    # -e: a worktree's .git is a file, and its branch name carries over.
    if [ "$mode" = "limited" ] && [ -e "$host/.git" ]; then
      jail_init_repo "$copy" "$host" "jail repo for $guest"
    fi
    jail_track_init "$copy" "$track"
    printf 'copy\t%s\t%s\t%s\t%s%s\n' "$copy" "$track" "$host" "$label" "$flags" >>"$SYNC_MANIFEST"
    ;;
  overlay)
    # Upper and work dir must share a filesystem (overlayfs requirement);
    # both under $RUNDIR, which the runner's overlay preflight
    # probed for unprivileged-overlay support. userxattr is what overlayfs
    # requires from a mount made inside a user namespace.
    upper="$mdir/upper"
    work="$mdir/work"
    mkdir -p "$upper" "$work"
    printf 'overlay\t%s\t-\t%s\t%s%s\n' "$upper" "$host" "overlay $label" "$flags" >>"$SYNC_MANIFEST"
    ;;
  esac

  {
    printf 'name=%s\n' "$name"
    printf 'host=%s\n' "$host"
    printf 'guest=%s\n' "$guest"
    printf 'mode=%s\n' "$mode"
    printf 'point=%s\n' "$point"
    printf 'fixed=%s\n' "$fixed"
    printf 'attached=0\n'
    printf 'copy=%s\n' "$copy"
    printf 'track=%s\n' "$track"
    printf 'upper=%s\n' "$upper"
    printf 'work=%s\n' "$work"
    printf 'nomask=%s\n' "$nomask"
    printf 'added=%s\n' "$(date +%s)"
  } >"$mdir/record.tmp"
  mv -f "$mdir/record.tmp" "$mdir/record"

  if [ "$new_anchor" = "1" ]; then
    # bwrap has not bound the anchor yet: the runner runs attach-fixed once
    # it has. The mask report belongs in the launch output, so it is made
    # here, against the same host tree attach-fixed will shadow.
    case "$mode" in
    ro | full | overlay)
      if [ "$nomask" != "1" ] && [ -d "$host" ]; then mask_report_direct "$host" "$guest"; fi
      ;;
    esac
  elif ! attach_content "$mdir"; then
    if [ -n "$copy$upper" ]; then manifest_drop "${copy:-$upper}"; fi
    rm -rf "$mdir"
    exit 1
  fi

  case "$mode" in
  full) log "mounted $host at $guest ${C_RED}read-write, real tree${C_RESET}" ;;
  overlay) log "mounted $host at $guest ${C_YELLOW}copy-on-write${C_RESET}" ;;
  ro) log "mounted $host at $guest read-only" ;;
  *) log "mounted a copy of $host at $guest (mode $mode, syncs back on request and at exit)" ;;
  esac
  [ "$fixed" = "0" ] || vlog "$guest is outside every dock: anchored, removable, the slot stays for the session"
  # The one line on stdout, for callers that need the answer rather than the
  # commentary (the broker tells the agent where its request landed).
  printf '%s\t%s\t%s\n' "$guest" "$point" "$fixed"
}

# Runner only, once bwrap has bound every anchor and waits on its block fd:
# mount each launch-time fixed tree on top of its anchor. A tree that fails,
# or a mask that could not be shadowed, fails the whole call, and the runner
# stops the sandbox rather than start the tool with a tree missing or
# masked content showing.
cmd_attach_fixed() {
  local dir rec failed=0
  for dir in "$MOUNTS_DIR"/*/; do
    rec="$dir/record"
    [ -r "$rec" ] || continue
    [ "$(record_get "$rec" fixed)" = "1" ] || continue
    [ "$(record_get "$rec" attached)" = "0" ] || continue
    SHADOW_FAILED=0
    if ! attach_content "${dir%/}" quiet || [ "$SHADOW_FAILED" = "1" ]; then
      err "attaching $(record_get "$rec" guest) failed"
      failed=1
    fi
  done
  [ "$failed" = "0" ]
}

# Drop this mount's lines from the shared sync manifest. The exit trap, the
# dirty watcher and a mid-session sync all read the file afresh, so after
# this none of them sees the tree again.
manifest_drop() {
  local src="$1" tmp line
  [ -n "$SYNC_MANIFEST" ] && [ -f "$SYNC_MANIFEST" ] || return 0
  tmp="$SYNC_MANIFEST.tmp.$$"
  : >"$tmp"
  while IFS= read -r line; do
    case "$line" in
    *$'\t'"$src"$'\t'*) continue ;;
    esac
    printf '%s\n' "$line" >>"$tmp"
  done <"$SYNC_MANIFEST"
  mv -f "$tmp" "$SYNC_MANIFEST"
}

# The sync manifest label of a tree: the launch directory keeps the labels
# the runner gave it, so the prompts read the same as at exit.
tree_label() {
  local rec="$1" guest
  guest=$(record_get "$rec" guest)
  if [ "$(record_get "$rec" pwd)" = "1" ]; then
    if [ -n "$(record_get "$rec" copy)" ]; then printf 'jail workspace'; else printf 'overlay workspace'; fi
  elif [ -n "$(record_get "$rec" copy)" ]; then
    printf 'mount %s' "$guest"
  else
    printf 'overlay mount %s' "$guest"
  fi
}

# A manifest holding only the tree of the record in $1, for a sync-back run
# restricted to it. Fails for a tree bound directly, which has nothing to
# sync.
manifest_one() {
  local mdir="$1" rec copy upper flags=""
  rec="$mdir/record"
  copy=$(record_get "$rec" copy)
  upper=$(record_get "$rec" upper)
  [ "$(record_get "$rec" nomask)" != "1" ] || flags=$'\tnomask'
  if [ -n "$copy" ]; then
    printf 'copy\t%s\t%s\t%s\t%s%s\n' "$copy" "$(record_get "$rec" track)" "$(record_get "$rec" host)" "$(tree_label "$rec")" "$flags" >"$mdir/manifest-one"
  elif [ -n "$upper" ]; then
    printf 'overlay\t%s\t-\t%s\t%s%s\n' "$upper" "$(record_get "$rec" host)" "$(tree_label "$rec")" "$flags" >"$mdir/manifest-one"
  else
    return 1
  fi
}

cmd_remove() {
  local sync_mode="prompt" want="" mdir rec name guest mode point fixed copy upper
  local -a excl=()
  while [ $# -gt 0 ]; do
    case "$1" in
    --auto)
      sync_mode="auto"
      shift
      ;;
    --discard)
      sync_mode="discard"
      shift
      ;;
    -h | --help) usage ;;
    -*) die "remove: unknown option: $1" ;;
    *)
      [ -z "$want" ] || die "remove takes exactly one mount"
      want="$1"
      shift
      ;;
    esac
  done
  [ -n "$want" ] || die "remove: which mount? (see: list)"
  want="${want%/}"
  mdir=$(find_mount "$want") || die "no mount named or at $want (see: list)"
  rec="$mdir/record"
  name=$(record_get "$rec" name)
  guest=$(record_get "$rec" guest)
  mode=$(record_get "$rec" mode)
  point=$(record_get "$rec" point)
  fixed=$(record_get "$rec" fixed)
  copy=$(record_get "$rec" copy)
  upper=$(record_get "$rec" upper)

  if [ "$(record_get "$rec" pwd)" = "1" ]; then
    err "$guest is the launch directory, bound by the runner for the whole session"
    hint "sync, reset and discard work on it; removing it needs a relaunch"
    exit 1
  fi

  # Whatever the jail wrote into a copy or an overlay would vanish with the
  # mount, so the sync-back review comes first, with the same helper and the
  # same prompts the exit trap uses - restricted to this one tree.
  if [ -n "$copy" ] || [ -n "$upper" ]; then
    if [ "$sync_mode" = "discard" ]; then
      warn "discarding unsynced changes in $guest, as asked"
    else
      for g in "${SYNC_EXCLUDES[@]+"${SYNC_EXCLUDES[@]}"}"; do excl+=(--exclude "$g"); done
      manifest_one "$mdir"
      "$SYNC_BACK" "--$sync_mode" "${excl[@]+"${excl[@]}"}" "$mdir/manifest-one" || true
    fi
    manifest_drop "${copy:-$upper}"
  fi

  if [ "$(record_get "$rec" hookscheck)" = "1" ]; then
    jail_hookspath_check "$(record_get "$rec" host)" "$(record_get "$rec" hookspath)" "mount $guest"
  fi

  # Never attached: a launch whose attach-fixed did not get this far. The
  # topmost mount at the point is then the anchor, which must stay.
  if [ "$(record_get "$rec" attached)" = "1" ]; then
    # Plain umount first, so a clean detach stays quiet. It fails with EBUSY
    # when anything in the jail still has the tree open (a shell sitting in
    # it is enough), because the propagated copy counts as a user of the
    # holder's mount; the lazy fallback detaches the whole propagation tree
    # and leaves that process with a dangling cwd, which is the documented
    # cost of unmounting under it. Both act on the topmost mount at the
    # point, so a fixed mount's anchor below the tree stays.
    if ! holder umount -R "$point" 2>/dev/null; then
      if holder umount -l "$point"; then
        warn "$guest was busy inside the jail - detached lazily, a process still in it keeps a dangling cwd"
      else
        die "umount of $guest failed"
      fi
    fi
  fi
  git_detach "$mdir"
  if [ "$fixed" != "1" ]; then
    if [ -d "$point" ]; then rmdir "$point" 2>/dev/null || true; else rm -f "$point"; fi
  fi
  rm -rf "$mdir"
  kick_watcher
  log "unmounted $guest ($name, mode $mode)"
  [ "$fixed" != "1" ] || vlog "$guest stays an empty slot: add --guest $guest HOSTPATH fills it again"
}

# remove, then add the same host path at the same guest path under the same
# name in another mode. A fixed mount keeps its anchor through remove, so
# the add finds the slot again.
cmd_remount() {
  local newmode="" want="" mdir rec host guest name mode
  local -a rmargs=() addargs=()
  while [ $# -gt 0 ]; do
    case "$1" in
    --mode)
      [ $# -ge 2 ] || die "--mode needs a value"
      newmode="$2"
      shift 2
      ;;
    --auto | --discard)
      rmargs+=("$1")
      shift
      ;;
    -h | --help) usage ;;
    -*) die "remount: unknown option: $1" ;;
    *)
      [ -z "$want" ] || die "remount takes exactly one mount"
      want="$1"
      shift
      ;;
    esac
  done
  [ -n "$newmode" ] || die "remount: which mode? (--mode ro|full|limited|nogit|overlay)"
  [ "$newmode" != "copy" ] || newmode="limited"
  case "$newmode" in
  ro | full | limited | nogit | overlay) ;;
  *) die "remount: --mode expects ro|full|limited|nogit|overlay, got: $newmode" ;;
  esac
  [ -n "$want" ] || die "remount: which mount? (see: list)"
  want="${want%/}"
  mdir=$(find_mount "$want") || die "no mount named or at $want (see: list)"
  rec="$mdir/record"
  [ "$(record_get "$rec" pwd)" != "1" ] || die "the launch directory cannot be remounted, its mode is set at launch"
  host=$(record_get "$rec" host)
  guest=$(record_get "$rec" guest)
  name=$(record_get "$rec" name)
  mode=$(record_get "$rec" mode)
  [ "$newmode" != "$mode" ] || die "$guest is already mode $mode"
  [ -e "$host" ] || die "host path $host is gone, nothing to mount again"
  [ "$(record_get "$rec" nomask)" != "1" ] || addargs+=(--no-mask)
  cmd_remove "${rmargs[@]+"${rmargs[@]}"}" "$name"
  if ! cmd_add --mode "$newmode" --guest "$guest" --name "$name" "${addargs[@]+"${addargs[@]}"}" -- "$host" >/dev/null; then
    err "$guest was removed, but mounting it again in mode $newmode failed"
    exit 1
  fi
}

# sync, reset, discard and diff of one tree: the sync-back of a live
# session, restricted to that tree and to that one answer.
cmd_tree() {
  local action="$1" yes=0 want="" mdir rec guest
  local -a args=()
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
    --yes)
      case "$action" in
      sync | diff) die "$action: --yes is not an option, the review is the point of it" ;;
      esac
      yes=1
      shift
      ;;
    -h | --help) usage ;;
    -*) die "$action: unknown option: $1" ;;
    *)
      [ -z "$want" ] || die "$action takes exactly one mount"
      want="$1"
      shift
      ;;
    esac
  done
  [ -n "$want" ] || die "$action: which mount? (see: list)"
  want="${want%/}"
  mdir=$(find_mount "$want") || die "no mount named or at $want (see: list)"
  rec="$mdir/record"
  guest=$(record_get "$rec" guest)
  if { [ "$action" = "reset" ] || [ "$action" = "discard" ]; } && [ -z "$(record_get "$rec" copy)" ]; then
    if [ -n "$(record_get "$rec" upper)" ]; then
      die "$guest is an overlay: its upper layer cannot change while mounted (sync it, or remove it)"
    fi
    die "$guest is bound directly (mode $(record_get "$rec" mode)): there is no copy to $action"
  fi
  manifest_one "$mdir" || die "$guest is bound directly (mode $(record_get "$rec" mode)): nothing to $action"
  for g in "${SYNC_EXCLUDES[@]+"${SYNC_EXCLUDES[@]}"}"; do args+=(--exclude "$g"); done
  for g in "${MASK_PATTERNS[@]+"${MASK_PATTERNS[@]}"}"; do args+=(--mask "$g"); done
  [ "$yes" = "0" ] || args+=(--yes)
  local rc=0
  "$SYNC_BACK" --prompt --live --only "$action" "${args[@]+"${args[@]}"}" "$mdir/manifest-one" || rc=$?
  kick_watcher
  return "$rc"
}

cmd_list() {
  local dir rec name guest mode host fixed found=0 n tail
  local -a dirs=("$MOUNTS_DIR/$PWD_NAME/")
  # The launch directory first, then the mounts in name order.
  for dir in "$MOUNTS_DIR"/*/; do
    [ "$dir" = "$MOUNTS_DIR/$PWD_NAME/" ] || dirs+=("$dir")
  done
  for dir in "${dirs[@]}"; do
    rec="$dir/record"
    [ -r "$rec" ] || continue
    name=$(record_get "$rec" name)
    found=1
    guest=$(record_get "$rec" guest)
    mode=$(record_get "$rec" mode)
    host=$(record_get "$rec" host)
    fixed=$(record_get "$rec" fixed)
    case "$mode" in
    full) mode="${C_RED}full${C_RESET}" ;;
    overlay) mode="${C_YELLOW}overlay${C_RESET}" ;;
    *) mode="${C_GREEN}$mode${C_RESET}" ;;
    esac
    n=""
    if [ -n "$(record_get "$rec" copy)" ] && command -v git >/dev/null 2>&1; then
      # --ignore-submodules=all: see the tracking-dir note in lib/sync-back.sh.
      n=$(GIT_DIR="$(record_get "$rec" track)" GIT_WORK_TREE="$(record_get "$rec" copy)" \
        git --no-optional-locks status --porcelain --ignore-submodules=all --untracked-files=all 2>/dev/null | wc -l) || n=""
      if [ "${n:-0}" = "0" ]; then n=""; else n=", $n unsynced"; fi
    fi
    tail=""
    [ "$fixed" != "1" ] || tail=", fixed"
    [ -z "$(record_get "$rec" gitdock)" ] || tail="$tail, worktree"
    [ "$(record_get "$rec" nomask)" != "1" ] || tail="$tail, unmasked"
    [ "$(record_get "$rec" pwd)" != "1" ] || tail=", launch directory"
    printf '%s%-18s%s %s  %s %s<- %s%s%s\n' \
      "$C_BOLD" "$name" "$C_RESET" "$mode" "$guest" "$C_DIM" "$host" "$tail$n" "$C_RESET"
  done
  # Slots a removed fixed mount left: anchored guest paths nothing is on.
  for rec in "$ANCHORS_DIR"/*/record; do
    [ -r "$rec" ] || continue
    guest=$(record_get "$rec" guest)
    find_mount "$guest" >/dev/null && continue
    found=1
    printf '%s%-18s%s %s  %s %s(empty fixed slot, add --guest %s HOSTPATH)%s\n' \
      "$C_BOLD" "-" "$C_RESET" "-" "$guest" "$C_DIM" "$guest" "$C_RESET"
  done
  [ "$found" = "1" ] || log "no extra mounts in this session"
}

cmd_docks() {
  local i
  for i in "${!DOCK_GUESTS[@]}"; do
    printf '%s\n' "${DOCK_GUESTS[$i]}"
  done
}

case "${1:-}" in
add | mount)
  shift
  cmd_add "$@"
  ;;
remove | rm | umount)
  shift
  cmd_remove "$@"
  ;;
remount)
  shift
  cmd_remount "$@"
  ;;
sync | reset | discard | diff)
  cmd_tree "$@"
  ;;
attach-fixed) cmd_attach_fixed ;;
attach-git)
  shift
  cmd_attach_git "$@"
  ;;
list | ls) cmd_list ;;
docks) cmd_docks ;;
"" | -h | --help) usage ;;
*) die "unknown command: $1 (try --help)" ;;
esac
