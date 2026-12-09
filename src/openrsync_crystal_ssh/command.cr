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
    #
    # *inc_recurse* is rsync's `--inc-recursive`: ask the peer for a file list
    # that arrives in chunks during the transfer instead of in one piece before
    # it. It travels as the `i` letter of the protocol-30 capability string, so
    # `asks_inc_recurse?` decides what really happens -- the request narrowed by
    # the core's rule for whether the options and the protocol can carry a
    # chunked list -- and the session that reads or writes the chunks has to be
    # built with that same answer.
    def build(rsync : OpenRsyncCrystalCore::Options,
              mode : Symbol,
              *,
              host : String,
              ssh : Options = Options.new,
              sources : Array(String) = [] of String,
              sink : String? = nil,
              verbose : Int32 = 0,
              protocol : Int32 = OpenRsyncCrystalCore::Session::DEFAULT_PROTOCOL,
              inc_recurse : Bool = false,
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
        protocol: protocol,
        inc_recurse: asks_inc_recurse?(rsync, protocol, mode, inc_recurse),
        protect_args: protect_args)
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

    # The oldest protocol that has the `i` letter at all, which is also the
    # core's own floor for a chunked file list (`Session#initialize` refuses a
    # session built to read one below this version).
    INC_RECURSE_PROTOCOL = 30

    # Whether this run really asks the peer for a chunked file list: the
    # caller's request narrowed by the core's own answer to whether the options
    # can carry one (`ServerArgs.asks_for_inc_recurse?`, which ports rsync's
    # `set_allow_inc_recurse()`).
    #
    # The narrowing is the core's rule rather than a decision taken here: a run
    # with `--delete-before`, `--delete-after` or a bare `--delete` cannot have
    # a list that arrives mid-transfer, `--prune-empty-dirs` judges emptiness
    # across the whole tree, `--append-verify` needs an index the peer has not
    # retired, `--delay-updates` needs the whole list to know which renames it
    # owes, and a run with no `-r` walks nothing to chunk. Both halves of the
    # answer -- the letter on the peer's command line and
    # `Session#inc_recurse_requested` -- come from here, so a session can never
    # be built to read chunks the peer was never asked to write.
    #
    # *mode* is the direction, because the core's rule is the reference's own
    # asymmetry: a receiving side loses the letter for `--delete-before`,
    # `--delete-after`, `--delay-updates` and `-m`, a sending side does not, a
    # bare `--delete` is settled by the protocol the run announces, and
    # `--use-qsort` or a run with no `-r` loses it in both directions. What is
    # still narrower than stock rsync 3.5.0 is `--append-verify`, which the
    # reference keeps the letter for and whose redo round under chunked framing
    # this port cannot serve yet, and `--list-only`, whose listing is read as one
    # list here. Both are the core's answer and the caller can see the result
    # (`Transport#inc_recurse?`, `Session#inc_recurse?`).
    #
    # The one part of the answer a caller can make before it knows the
    # direction: the protocol. Below 30 there is no capability string for the
    # letter to travel in, so a request made there could only be honoured by
    # quietly dropping it -- and the core refuses the matching session anyway. A
    # named refusal tells the caller that what they asked for was impossible,
    # which a one-list transfer would not.
    def require_inc_recurse_protocol!(protocol : Int32) : Nil
      return if protocol >= INC_RECURSE_PROTOCOL

      raise ArgumentError.new(
        "refusing --inc-recursive at protocol #{protocol}: a chunked file list " \
        "is asked for by the `i` letter of the protocol-#{INC_RECURSE_PROTOCOL} " \
        "capability string, so no version below #{INC_RECURSE_PROTOCOL} can carry " \
        "the request or the chunks. Ask for protocol #{INC_RECURSE_PROTOCOL} or " \
        "above, or leave incremental recursion off.")
    end

    def asks_inc_recurse?(rsync : OpenRsyncCrystalCore::Options,
                          protocol : Int32,
                          mode : Symbol = :sender,
                          requested : Bool = true) : Bool
      return false unless requested
      require_inc_recurse_protocol!(protocol)

      OpenRsyncCrystalCore::ServerArgs.asks_for_inc_recurse?(
        rsync, protocol, OpenRsyncCrystalCore::TransferRole.for(mode))
    end
  end
end
