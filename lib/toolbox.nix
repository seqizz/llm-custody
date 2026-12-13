# Facts about the operator-managed toolbox profile, shared by everything that
# touches it: lib/mkBwrapRunner.nix (binds it, puts it on PATH),
# ../toolbox (the manager that installs into it) and the launchers (tell the
# agent how to ask for an addition). One file so the guest path and the
# request format cannot drift between them.
#
# Why a profile at all: inside the jail /nix/store is read-only and no binary
# cache is in the domain whitelist, so nothing there can realize a derivation -
# `nix build`, `nix-shell` and comma all fail. Packages therefore enter from the
# host, through a nix profile bound read-only at `guestDir`.
{
  # Real host directory bound into the sandbox. Holds nix's own `profile`
  # symlink plus `currentLink` below.
  guestDir = "/toolbox";

  # What goes on the jail's PATH. Deliberately *not* `profile/bin`: nix writes
  # the profile as `profile -> profile-N-link`, and whether that hop is
  # relative or absolute is nix's business - an absolute one points at a host
  # path the sandbox does not have. `current` is maintained by the runner and
  # the CLI as a symlink straight to the resolved /nix/store profile, and the
  # store is bound wholesale, so that target resolves identically on both
  # sides of the bind.
  binDir = "/toolbox/current/bin";

  # Pointer symlink described above.
  currentLink = "current";
  # The nix profile itself, i.e. what `nix profile install --profile` targets.
  profileLink = "profile";

  # Leases (the `leases/` directory under guestDir and the default lifetime)
  # are not described here: nothing on the Nix side reads them any more, and
  # the manager that does is ../toolbox, where they live in src/paths.rs.
  # Two copies of a constant that only one language consumes is how they drift.

  # Appended to the jailed tool's user-level memory file by each launcher, so
  # the agent knows it cannot install anything and knows the format the
  # operator wants the request in.
  notice = ''

    ## Sandbox: asking for packages

    This session runs inside llm-custody. `/nix/store` is read-only here and no
    binary cache is in the network whitelist, so nothing in this sandbox can
    realize a derivation: `nix build`, `nix-shell` and `,` (comma) all fail on
    that, and retrying them is wasted effort.

    Tools the operator has provisioned live in `/toolbox/current/bin` and are
    already on PATH. The operator can add to that while the session runs, and a
    newly added binary becomes usable without restarting anything.

    If a task needs a tool that is not on PATH, ask for it:

        custody-request <attr> [<attr>...] --reason "<why you need it>"

    Name every package the task needs in that one call: they reach the
    operator together, who answers each on its own, and the command prints
    one result line per package. A separate call per package makes the
    operator answer one prompt after another. With several packages the
    exit status is 0 only when all were approved, so read the lines.

    That blocks until the operator has approved or refused each one. On
    approval the
    command is on your PATH immediately and you can carry on; exit status 3
    means refused, and refused is a final answer, not something to retry.
    Exit status 4 is different: nobody answered in time, or the broker went
    away. That is not a refusal, but do not ask again in a loop either - say
    in your reply that the request went unanswered and carry on without the
    tool. Name nixpkgs attributes (`lua5_4`, `shellcheck`, `ripgrep`), not commands -
    `, -p <command>` works offline and prints which package ships a given
    binary. Only bare attribute names are accepted; flake references are the
    operator's call, not yours.

    Ask once, for what the task actually needs, and do everything that does
    not depend on the tool first - the operator may be away from the terminal.
    If `custody-request` is missing or reports no broker, fall back to closing
    your reply with a request block in exactly this form:

        required packages: <attr>, <attr>
        good-to-have packages: <attr>, <attr>

    Leave a line out rather than writing it empty, and leave the whole block
    out when nothing is missing.

    ## Sandbox: asking for a host directory

    Only the workspace and what the operator mounted are visible here. A
    directory the operator mounts, at launch or while the session runs,
    appears under `/workspace` next to the project, named after its last path
    component (under `/mnt` when the workspace sits at its host path instead
    of `/workspace`). When the operator says something was mounted, and
    before asking for a path, list those directories first: the tree may
    already be there.

    If the task needs another host path (a sibling checkout, a dataset, a
    config directory), ask for it the same way:

        custody-request --mount /absolute/host/path --reason "<why you need it>"

    The path is your best guess of where the tree lives on the host, and the
    operator may mount a different path for it. When you know what you need
    but not where it is, give a name with no slash in it instead and the
    operator picks the path:

        custody-request --mount igbackup --reason "<what it is and why you need it>"

    Both block like a package request and use the same exit codes. The
    operator decides whether it is attached and how: read-only by default, or
    as a synced copy, or as the real tree. On approval the command prints
    which host path was mounted and where it landed, and you can use it
    immediately. Read that line rather than assuming your guess was taken.
    Ask for a tree, not a mode, and for the narrowest directory that covers
    the task rather than a home directory or a secrets store. If
    `custody-request` is missing, name the path in your reply instead and
    carry on with what does not depend on it.

    A refusal of any request (exit status 3) can come with a line from the
    operator saying why, often naming what to use instead. Follow it.

    ## Sandbox: asking for a network domain

    Outbound network access is limited to a whitelist of domains. A name
    outside it resolves to `0.0.0.0` / `::`, or the connection fails outright.
    If the task needs such a domain, ask for it:

        custody-request --domain registry.npmjs.org --reason "<why you need it>"

    That blocks like a package request and uses the same exit codes. On
    approval the domain and its subdomains resolve and connect immediately.
    Name a plain hostname (no scheme, port, path, wildcard or IP address), the
    narrowest one that covers the task. A request that fails at once with "the
    network filter is off" means every domain is already reachable here, so
    the cause of the failure is something else. If `custody-request` is
    missing, name the domain in your reply instead.

    ## Sandbox: asking for a host command

    Some things exist only outside this sandbox: a service's state, a file
    under a path that is not mounted, a build that needs the host's nix. For
    one of those, ask the operator to run a single command on the host:

        custody-request --reason "<why you need it>" --exec <command> [<arg>...]

    This works only in a session the operator launched with
    `--allow-host-exec`. In any other session the request fails at once with
    "host commands are not enabled": that is a setting, so do not retry, and
    name the command in your reply instead.

    Everything after `--exec` is the command, so `--reason` goes before it.
    It is run without a shell, as exactly those arguments, in the host
    directory this session was launched from, with no input. The operator
    reads the command as you wrote it before deciding, so keep it short and
    plain. For a pipeline or a redirection ask for `sh -c '<script>'`, on
    one line. Paths are host paths: `/workspace` does not exist there.

    That blocks like a package request. Once the command has finished, its
    stdout and stderr are printed on this command's stdout and stderr, each
    stream whole and stdout first, followed by a line with its exit status.
    Exit status 0 means it ran and exited 0; 5 means it ran and failed, with
    the real status on that line; 3 and 4 mean what they mean for a package.
    Output past 1 MiB per stream is dropped, and a command still running
    after ten minutes is killed.

    Ask for a read-only command where one answers the question, one command
    per call, and never for something to work around a refusal. If
    `custody-request` is missing, put the command in your reply and let the
    operator run it.

    ## Sandbox: hidden files

    The operator can hide paths from this sandbox, typically secrets and
    credentials. A hidden path is either absent, or present as an empty,
    read-only file or directory. In a tree that is mounted with its real git
    history, git then reports such a path as modified or deleted although
    nothing in this session touched it.

    Ignore those entries: they are the mask, not a change. Do not stage,
    commit, restore or check out such a path, do not try to recreate its
    content, and do not read it out of git history instead. If the task
    cannot be done without the content, say so in your reply and let the
    operator decide.
  '';
}
