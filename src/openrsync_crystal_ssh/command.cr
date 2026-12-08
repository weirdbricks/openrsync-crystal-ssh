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
    def build(rsync : OpenRsyncCrystalCore::Options,
              mode : Symbol,
              *,
              host : String,
              ssh : Options = Options.new,
              sources : Array(String) = [] of String,
              sink : String? = nil,
              verbose : Int32 = 0,
              protocol : Int32 = OpenRsyncCrystalCore::Session::DEFAULT_PROTOCOL) : Array(String)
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
        protocol: protocol)
      argv[0, 1] = ssh.argv
      argv
    end
  end
end
