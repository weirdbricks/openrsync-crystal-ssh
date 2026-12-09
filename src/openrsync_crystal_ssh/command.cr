require "openrsync-crystal-core/openrsync_crystal_core"

module OpenRsyncCrystalSsh
  # Builds the argv that starts ssh for a remote rsync server.
  #
  # The body of the command line -- the remote program, `--server`, `--sender`
  # and every flag and path -- is the core's `ServerArgs` builder, which ports
  # openrsync `fargs_cmdline()`. This adds only what `fargs.c` leaves generic:
  # it hands that builder the ssh program and then replaces the single program
  # word with the whole ssh invocation, so ssh's own options (`-p`, `-l`, `-i`,
  # `-o`) sit in front of the host where ssh expects them.
  #
  # The remote words stay quoted by the core, because ssh joins them with
  # spaces and a remote login shell splits them again. Our ssh words do not go
  # through that join: they are our own argv elements, exec'd intact.
  #
  # An `ssh_prog` already set on the rsync options is replaced by the ssh
  # record's program: this shard is the remote shell, so it is the one that
  # says how the shell is invoked.
  module Command
    extend self

    # The argv for the remote server. *host* is required: this shard carries a
    # remote-shell connection, and the local (forked) form is the core's.
    #
    # *protocol* is the version this side will announce on the handshake. It is
    # not a word on the remote command line: the server announces its own and
    # the transfer settles on the lower of the two. From protocol 30 it does
    # change the argv, because the `-e` capability string the core appends is
    # derived from it.
    #
    # *protect_args* is rsync's `--secluded-args` (`-s`, `--protect-args`): the
    # command line stops where rsync stops it and everything after it -- the
    # value options, the full stop and the paths -- travels over the connection
    # instead. The argv is what ssh runs, so the words that left the command
    # line are not lost: `protected_arguments` is the list to write on the
    # stream, and the two calls belong together or the peer waits for arguments
    # that never arrive.
    def build(rsync : OpenRsyncCrystalCore::Options,
              mode : Symbol,
              *,
              host : String,
              ssh : Options = Options.new,
              sources : Array(String) = [] of String,
              sink : String? = nil,
              verbose : Int32 = 0,
              protocol : Int32 = OpenRsyncCrystalCore::Session::DEFAULT_PROTOCOL,
              protect_args : Bool = false) : Array(String)
      # The core decides the order of the ssh words, the host and the remote
      # words (and whether it is safe to add `--` before the host), so it is
      # given the program name and the replacement happens afterwards. That
      # splice is exact only because the program is exactly one word: the core
      # splits `ssh_prog` on spaces and tabs, the way openrsync splits an `-e`
      # command, so a spaced program would arrive as two core words and
      # `argv[0, 1] = ...` would leave the second fragment sitting where the
      # host belongs. `Options#argv` refuses a spaced program for that reason,
      # and it is called below before the result can escape.
      core = rsync.copy_with(ssh_prog: ssh.program)
      argv = OpenRsyncCrystalCore::ServerArgs.build(core, mode,
        sources: sources, sink: sink, host: host, verbose: verbose,
        protocol: protocol, protect_args: protect_args)
      argv[0, 1] = ssh.argv
      argv
    end

    # The words a `--secluded-args` run sends over the connection instead of
    # putting them on the command line, built by the core's own helper so this
    # side never re-derives an ordering, a spelling or a quoting the peer's
    # parser has an opinion about. `rsync` itself is the first word, as rsync's
    # writer puts it (its parser skips `argv[0]`), and the empty word that ends
    # the list is written by the handshake.
    #
    # The words travel raw, with no quoting: no login shell ever sees them, so
    # a path with a space arrives as it is rather than quoted, which is what
    # the option is for. They are the same tail `build` would have written on
    # the command line, in the same order, so the two cannot drift.
    def protected_arguments(rsync : OpenRsyncCrystalCore::Options,
                            mode : Symbol,
                            *,
                            sources : Array(String) = [] of String,
                            sink : String? = nil) : Array(String)
      OpenRsyncCrystalCore::ServerArgs.protected_arguments(rsync, mode,
        sources: sources, sink: sink)
    end
  end
end
