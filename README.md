# openrsync-crystal-ssh

The [ssh][ssh] transport for [`openrsync-crystal-core`][core]. It builds the
remote `rsync --server` command line openrsync would build, starts `ssh` on it,
and hands the child back as the stream the rsync protocol runs on: stdin and
stdout for the wire, stderr for ssh's own diagnostics, and the exit status kept
apart from the transfer's.

This is **not** an official openrsync project, and it is not a native SSH
client. It spawns the system `ssh`, exactly as `rsync -e ssh` does, so OpenSSH
configuration (`~/.ssh/config`, agents, host keys, `ProxyJump`) all apply.

| Shard | Role |
|---|---|
| [`openrsync-crystal-core`][core] | handshake, file list, checksums, delta algorithm, sender and receiver roles, filter rules, server argv builder |
| `openrsync-crystal-ssh` (this repo) | spawns `ssh` and exposes it as a transport |
| `openrsync-crystal-ssm` | SSM session plus bridge framing |
| `openrsync-crystal` | thin `rsync`-style command wiring core and transports |

## Status

The transport works in both directions: push and pull against stock `rsync`
over the ssh command line, checked by the suite through a stand-in that joins
the remote words with spaces and hands them to a shell, which is what ssh does
with a remote command. The optional real-host spec (see below) has been run
end to end against Atlantic.Net: Ubuntu 22.04, stock rsync, a freshly made
key, push and pull.

What it adds on top of the core's own process seam
(`Transport::Child`, which spawns an argv, forwards a read deadline and reaps
a peer that will not go):

- **The ssh invocation.** `-p`, `-l`, `-i`, `-o` values, batch mode, connect
  timeout, and an escape hatch for options with no field of their own, all in a
  fixed order in front of the host. Every element is our own argv, exec'd
  without a shell, so a path with a space stays one path. The one exception is
  the program itself, which must be exactly one word (the core splits it like
  an `-e` command): point a symlink or a wrapper at a spaced path instead.
- **The remote command line stays the core's.** `ServerArgs` still decides the
  `--server`/`--sender` flags, the shared flags and the quoting of the paths a
  remote login shell will split.
- **The requests that split a run in two are forwarded in both halves.**
  `--secluded-args` stops the command line and moves its tail onto the
  connection, `--inc-recursive` is a letter in the capability string plus a
  session built for chunks, and `--checksum-choice` is a word for the peer plus
  a session that reads no name list. Each one is asked for through this shard
  and the answer always comes from a single decision, because half of any of
  them leaves the peer waiting for something that never arrives.
- **stderr is drained, not left to fill.** ssh writes warnings about keys and
  known hosts while the transfer is busy; a pipe nobody reads would stop ssh
  writing. The bytes go into a bounded copy (`stderr_text`, `stderr_dropped`)
  and, if asked, out to a live sink. Those bytes are the peer's own words, so
  treat them as untrusted display and log content.
- **ssh's own failure has its own name.** Status 255 means ssh never got a
  session, and `Transport.connect` turns that into `ConnectionFailure` with
  ssh's stderr inside it, instead of a bare end of stream. A peer that ran the
  remote command and then died with any other status is `RemoteFailure`, again
  with ssh's stderr, and an ssh killed by a signal is a `ConnectionFailure` too,
  so a dead peer is never just an end of stream. Because ssh passes a remote
  exit code through verbatim, a remote that exits 255 lands in
  `ConnectionFailure` as well: the split is best-effort.

## Usage

Push a tree to a remote sink:

```crystal
require "openrsync-crystal-ssh"

options = OpenRsyncCrystalCore::Options.new(recursive: true, preserve_links: true)

outcome = OpenRsyncCrystalSsh::Transport.connect(options, :sender,
  host: "example.org", sink: "/srv/dest") do |session|
  OpenRsyncCrystalCore::Sender.new(session, options, ["/local/src/"]).run
end

raise "rsync failed: #{outcome.stderr}" unless outcome.ok?
```

Pull from a remote source:

```crystal
outcome = OpenRsyncCrystalSsh::Transport.connect(options, :receiver,
  host: "example.org", sources: ["/srv/src/"]) do |session|
  OpenRsyncCrystalCore::Receiver.new(session, options, "/local/dest").run
end
```

`Transport.connect` closes the writing side, reaps ssh and reports what it left
(`status`, `stderr`, `stderr_dropped`), and it closes the child even when the
block raises. A caller that wants to drive the session itself can use
`Transport.open`: it starts ssh on the built argv and returns the stream, and
the caller runs `Handshake.client` before its first write. The caller then owns
that child and must call `close` on every path: there is no finalizer.

Both take `protocol:` to choose the version this side announces; the default is
the core's oldest, 27, and the handshake settles on the lower of the two
announcements. It reaches the remote command line only as the `-e` capability
string from protocol 30 on. Compression is not a switch here either: the
`compress` flag on the core `Options` is what asks for the negotiated method,
which is why the session is built from those options.

Three options are neither a flag on `Options` nor a plain argv word, so each is
a parameter of its own and is forwarded to both halves of the run:

```crystal
OpenRsyncCrystalSsh::Transport.connect(options, :sender, host: "example.org",
  sink: "/srv/dest",
  protect_args: true,          # --secluded-args: the tail travels over the connection
  inc_recurse: true,           # --inc-recursive: the file list arrives in chunks
  protocol: 31) { |session| ... }
```

`protect_args:` is rsync's `--secluded-args` (`-s`, `--protect-args`). The
command line stops where rsync stops it, so `Transport.connect` writes the words
it would have carried on the stream before the version banner; a caller that
drives `Transport.open` itself passes `transport.protected_arguments` to
`Handshake.client(session, arguments: ...)` before its first write, and that
list is the core's own `ServerArgs.protected_arguments`, unquoted because no
login shell ever sees it.

`inc_recurse:` is `--inc-recursive`, and what it really comes to is the core's
own answer to whether its two roles can carry a list that arrives mid-transfer
(`ServerArgs.asks_for_inc_recurse?`): a run with a before- or after-timed
`--delete`, a bare `--delete`, no recursion, `--prune-empty-dirs`,
`--append-verify` or `--delay-updates` keeps one whole list, which is narrower
than stock rsync 3.5.0's own command line for all but the no-recursion case. A
run below protocol 30 is refused by name, because the letter it needs does not
exist to travel in. Both the letter and the session come from that one answer,
and a caller driving `Transport.open` passes `transport.inc_recurse?` to the
session it builds.

`--checksum-choice` needs no parameter: a named digest is `checksum_choice` on
the core `Options`, which is what puts it on the peer's command line, and the
session is built from the same record so neither end writes or reads a name
list. It works at every protocol, including below 30 where no list exists.

How ssh is invoked is a separate record, so the remote command line is never
confused with the way it is carried:

```crystal
ssh = OpenRsyncCrystalSsh::Options.new(
  port: 2222,
  user: "deploy",
  identity_files: ["/keys/id_ed25519"],
  batch_mode: true,
  connect_timeout: 10,
  config: ["StrictHostKeyChecking=accept-new"])

OpenRsyncCrystalSsh::Transport.connect(options, :sender, host: "example.org",
  ssh: ssh, sink: "/srv/dest") { |session| ... }
```

## Requirements

Crystal >= 1.21.0, and `ssh` on `PATH` (or named by `Options#program`). The
test suite spawns stock `rsync` as the reference peer, so it must be on `PATH`
too. The core dependency is pinned to a release line (`~> 0.7.0`) and recorded by
`shard.lock`, so `shards install` keeps the two in step; `shards update
openrsync-crystal-core` moves the core and rewrites the lock.

## Commands

```sh
shards install                       # once per clone
make -C lib/ameba                    # builds lib/ameba/bin/ameba, once
crystal run spec/all_spec.cr         # the whole suite (minitest, not std Spec)
lib/ameba/bin/ameba --no-color       # lint: must be fully clean
crystal tool format --check src spec # format gate
```

`spec/all_spec.cr` is the single entry point: minitest runs from an `at_exit`
hook, so a new spec file must be added to that glom.

The real-host check runs only when a host is named:

```sh
OPENRSYNC_SSH_HOST=root@example.org OPENRSYNC_SSH_PORT=2222 \
  OPENRSYNC_SSH_IDENTITY=/path/to/key OPENRSYNC_SSH_PATH=/tmp \
  crystal run spec/all_spec.cr
```

Without a remote machine, `sh spec/support/local_sshd.sh` starts stock `rsync`
and an sshd in a Docker container on `127.0.0.1` and prints the exports above;
`sh spec/support/local_sshd.sh stop` removes it. That is a real ssh session, so
a real login shell does the word splitting the in-suite stand-in imitates.

## Quality gates

Every commit must have ameba fully clean (no exclusions, no inline
`# ameba:disable`) and be compiler-warning-free, deprecations included. A
pre-commit hook enforces both over `src/` and the specs. Enable it once per
clone:

```sh
git config core.hooksPath .githooks
```

## Attribution

ISC; see `LICENSE` and `NOTICE`. The shard is original Crystal code; the ssh
command line it asks the core to build follows openrsync's `fargs.c`, and the
whole family derives from [kristapsdz/openrsync][openrsync].

[ssh]: https://www.openssh.com/
[core]: https://github.com/weirdbricks/openrsync-crystal-core
[openrsync]: https://github.com/kristapsdz/openrsync
