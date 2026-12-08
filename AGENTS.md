# AGENTS.md

Guidance for AI agents working in this repository.

## What this project is

`openrsync-crystal-ssh` is the ssh transport for
[`openrsync-crystal-core`][core]. It builds the remote `rsync --server`
command line, starts `ssh` on it and exposes the child as the stream the rsync
protocol runs on. It is one shard of a larger workspace; the plan lives at
`../OPENRSYNC_PLAN.md` and is the source of truth for phases, gates and scope.

It is not a native SSH client. It spawns the system `ssh`, the way
`rsync -e ssh` does, so OpenSSH's own configuration applies.

## Hard rules

- **No protocol logic here.** Handshake, file list, checksums, sender,
  receiver, rules and the remote argv builder are the core's. This shard
  carries bytes, forwards ssh's diagnostics and reports its status. If
  something needs to know what a frame means, it belongs in core.
- **No CLI here.** Argument parsing and the `rsync`-style command line belong
  to `openrsync-crystal`. This shard is a library.
- **The ssh words are ours, the remote words are not.** Everything `ssh`
  receives before the host is our own argv, exec'd without a shell, so it
  keeps its exact bytes. Everything after the remote program is joined by ssh
  with spaces and split again by the remote login shell, so the core quotes
  it. Never move a path across that line.
- **Only ssh-specific words are added.** `-4`/`-6` and the `--` guard are
  added by the core, and only when the program really is ssh (last path
  component `ssh`), matching `fargs_is_ssh()`. Do not duplicate that test.
- **A hostile ssh or remote is not a crash.** Status 255 is ssh's own failure
  and is reported as `ConnectionFailure` with ssh's stderr, never as a bare
  end of stream. A peer that ran the command and then died with any other
  nonzero status is `RemoteFailure`, again with ssh's stderr. Stderr is
  drained from the first moment, so a chatty child cannot fill the pipe and
  stop the peer writing.
- **No `# ameba:disable`, no exclusions.** The hook enforces this.

## Commands

The suite spawns stock `rsync` as the reference peer, so it must be on `PATH`.

```sh
shards install                             # once per clone
make -C lib/ameba                          # builds lib/ameba/bin/ameba, once
crystal run spec/all_spec.cr               # full suite (minitest fork)
crystal run spec/all_spec.cr -- --seed 42  # reproduce a random order
lib/ameba/bin/ameba --no-color             # must be fully clean
crystal tool format --check src spec
```

Tests use `weirdbricks/minitest.cr` (`v1.8.2-weirdbricks.1`, bumped together
with krikri), **not** std `Spec`. minitest registers tests in-process and runs
them from an `at_exit` hook, so a new spec file has to be required from
`spec/all_spec.cr`.

The real-host check is opt-in:

```sh
OPENRSYNC_SSH_HOST=root@example.org OPENRSYNC_SSH_PORT=2222 \
  OPENRSYNC_SSH_IDENTITY=/path/to/key OPENRSYNC_SSH_PATH=/tmp \
  crystal run spec/all_spec.cr
```

When no remote host is at hand, `spec/support/local_sshd.sh` starts stock rsync
and an sshd in a container on `127.0.0.1` and prints the exports to run the
spec with. It is a real ssh session, so the login shell does the word splitting
the stand-in only imitates; `sh spec/support/local_sshd.sh stop` removes it.

## Gates

`git config core.hooksPath .githooks` enables the pre-commit hook: ameba over
the whole repo plus a warning-free `crystal build --no-codegen` of
`src/openrsync_crystal_ssh.cr` and `spec/all_spec.cr`. No exclusions, no
inline `# ameba:disable`, deprecations included. The hook is bash; Crystal is
used for everything else.

## How the suite reaches a remote end

The ssh interop specs run `/bin/sh -c '<body>' stand-in` as the program, with
the body named through `Options#extra_args`. The body takes the host in `$1`,
shifts it away and hands the remaining words to `/bin/sh -c`, which is what ssh
does with a remote command. That makes the core's quoting observable: a path
with a space reaches the remote side as one word only because it was quoted.
The stand-in also lets the specs run a stock `rsync --server` locally, so no
sshd is needed.

## Deliberate divergences from the C

- **Two pipes, not a socketpair.** openrsync forks, creates a `socketpair`,
  and gives the child the same descriptor on stdin and stdout; the parent
  speaks the protocol on the other end. Here the child is core's
  `Transport::Child`, which uses `Process`'s three pipes. The protocol only
  ever needs one duplex byte stream, and the separate stdin/stdout pipes behave
  identically for it.

- **ssh's stderr is captured, not inherited.** openrsync leaves the child's
  stderr alone, so it lands on the terminal. A library cannot assume a
  terminal, so stderr is drained into a bounded copy and optionally mirrored to
  a sink the caller provides. The bound exists because nothing reads a
  diagnostic buffer during a transfer; bytes past it are counted, not kept.

- **The `-e` splice is stricter than `strsep()`.** openrsync splits the
  remote-shell command on spaces and tabs and, on an empty token, steps past a
  byte of the next argument (the bug the core's `ServerArgs` documents). Here
  ssh is built from validated argv elements, so an empty value that would let
  the next word be read as an option or as the host is refused up front. The
  program is one word for the same reason: the core splits it like the `-e`
  string, so a spaced program would shift the host out of place.

- **A dead ssh is named.** openrsync takes `MAX()` of the transfer's status
  and the child's. This shard keeps both apart: `Outcome#status` is ssh's, and
  the error classes say who died: `ConnectionFailure` for a session that never
  started (255) or for an ssh killed by a signal, `RemoteFailure` for a command
  that ran and then failed with another status. ssh passes a remote command's
  exit code through verbatim, so a remote that exits 255 is reported as
  `ConnectionFailure` too; the split is best-effort, 255 assumed to be ssh's.

- **A wrapper is allowed.** openrsync only recognises the program named
  exactly `ssh` for the `-4`/`-6` family flag. That is kept, and a wrapper
  program simply gets neither those words nor the `--` guard; `extra_args`
  asks for what the wrapper needs. When the program is ssh itself, every
  `extra_args` word must be option-shaped or an option's argument, so a stray
  word cannot become the destination host; a wrapper is exempt because its
  option grammar is its own.

[core]: https://github.com/weirdbricks/openrsync-crystal-core
