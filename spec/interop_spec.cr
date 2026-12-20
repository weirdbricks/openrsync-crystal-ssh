require "./spec_helper"
require "file_utils"
require "socket"

class InteropTest < Minitest::Test
  include TreeAssertions

  # A stand-in for ssh: the host is consumed, the remaining words are joined
  # with spaces and handed to a shell, which is what ssh does with a remote
  # command. That makes the core's quoting of the remote words observable: a
  # path with a space gets there in one piece only because it was quoted.
  #
  # It runs as `/bin/sh -c '<body>' stand-in`, so `$0` is the stand-in's name
  # and `$1` is the host, where ssh would find it. A shell body is one line
  # because the ssh options refuse a control byte: newlines are not a way to
  # phrase an argv.
  STAND_IN = %q(host="$1"; shift; exec /bin/sh -c "$*")

  # The stand-in that also records the command line ssh would have run. Its
  # positional parameters are the host and then the remote words, so writing
  # them out is a direct measurement of what this shard asked the peer to
  # execute -- the same line a logging `-e` script shows for stock rsync.
  RECORDING = %q(printf '%s\n' "$@" > 'LOGFILE'; host="$1"; shift; exec /bin/sh -c "$*")

  # The stand-in that records the first bytes the client writes and then dies:
  # a `--secluded-args` run puts its word list there, before the version
  # banner.
  SNIFFING = %q(printf '%s\n' "$@" > 'LOGFILE.argv'; timeout 2 cat > 'LOGFILE.stream'; exit 255)

  # The same stand-in, but chatty on stderr, the way a real ssh is about keys
  # and known hosts while the transfer runs.
  BANNER = %q(echo "Warning: Permanently added 'example.org' to the known hosts." >&2; host="$1"; shift; exec /bin/sh -c "$*")

  # ssh's own failure: no session is ever established, and the reason is on
  # stderr rather than on the protocol stream.
  REFUSED = %q(echo "Permission denied (publickey)." >&2; exit 255)

  def test_push_through_a_stand_in_for_ssh
    with_trees do |source, dest|
      options = transfer_options
      outcome = OpenRsyncCrystalSsh::Transport.connect(options, :sender,
        host: "example.org", ssh: stand_in(STAND_IN), sink: dest) do |session|
        Core::Sender.new(session, options, ["#{source}/"]).run
      end

      assert_equal 0, outcome.status, outcome.stderr
      assert_equal "", outcome.stderr
      assert_same_tree source, dest
    end
  end

  def test_pull_through_a_stand_in_for_ssh
    with_trees do |source, dest|
      options = transfer_options
      outcome = OpenRsyncCrystalSsh::Transport.connect(options, :receiver,
        host: "example.org", ssh: stand_in(STAND_IN), sources: ["#{source}/"]) do |session|
        Core::Receiver.new(session, options, dest, sources: ["#{source}/"]).run
      end

      assert_equal 0, outcome.status, outcome.stderr
      assert_same_tree source, dest
    end
  end

  # A caller that asks for a newer protocol has to reach it through the
  # handshake, which is what makes the capability string and every gate above
  # 27 matter. The suite's stock rsync announces 32, so 31 is the lower of the
  # two and the version both ends settle on.
  def test_push_at_a_newer_protocol_negotiates_it
    with_trees do |source, dest|
      options = transfer_options
      settled = 0
      outcome = OpenRsyncCrystalSsh::Transport.connect(options, :sender,
        host: "example.org", ssh: stand_in(STAND_IN), sink: dest,
        protocol: 31) do |session|
        Core::Sender.new(session, options, ["#{source}/"]).run
        settled = session.protocol
      end

      assert_equal 0, outcome.status, outcome.stderr
      assert_equal 31, settled
      assert_same_tree source, dest
    end
  end

  def test_pull_at_a_newer_protocol_negotiates_it
    with_trees do |source, dest|
      options = transfer_options
      settled = 0
      outcome = OpenRsyncCrystalSsh::Transport.connect(options, :receiver,
        host: "example.org", ssh: stand_in(STAND_IN), sources: ["#{source}/"],
        protocol: 31) do |session|
        Core::Receiver.new(session, options, dest, sources: ["#{source}/"]).run
        settled = session.protocol
      end

      assert_equal 0, outcome.status, outcome.stderr
      assert_equal 31, settled
      assert_same_tree source, dest
    end
  end

  # `--secluded-args` (`-s`) moves the tail of the remote command line onto the
  # connection. The stock rsync 3.5.0 server the stand-in runs parses the words
  # there, so a transfer that lands the whole tree is the proof that they
  # arrived in the shape its parser wants.
  def test_push_over_secluded_arguments
    with_trees do |source, dest|
      options = transfer_options
      log = File.join(File.dirname(dest), "command.txt")
      outcome = OpenRsyncCrystalSsh::Transport.connect(options, :sender,
        host: "example.org", ssh: recording_stand_in(log), sink: dest,
        protocol: 31, protect_args: true) do |session|
        Core::Sender.new(session, options, ["#{source}/"]).run
      end

      assert_equal 0, outcome.status, outcome.stderr
      assert_equal "", outcome.stderr
      assert_same_tree source, dest
      # Measured against stock rsync 3.5.0: `-a -s` asks its peer for
      # `rsync --server -s...` and nothing follows the letter, so no path is on
      # this line at all. The paths went over the connection instead.
      assert_equal ["example.org", "rsync", "--server", "-l", "-p", "-r", "-t",
                    "-e.fxCv", "-s"], File.read_lines(log)
    end
  end

  def test_pull_over_secluded_arguments
    with_trees do |source, dest|
      options = transfer_options
      log = File.join(File.dirname(dest), "command.txt")
      outcome = OpenRsyncCrystalSsh::Transport.connect(options, :receiver,
        host: "example.org", ssh: recording_stand_in(log), sources: ["#{source}/"],
        protocol: 31, protect_args: true) do |session|
        Core::Receiver.new(session, options, dest, sources: ["#{source}/"]).run
      end

      assert_equal 0, outcome.status, outcome.stderr
      assert_same_tree source, dest
      assert_equal ["example.org", "rsync", "--server", "--sender", "-l", "-p",
                    "-r", "-t", "-e.fxCv", "-s"], File.read_lines(log)
    end
  end

  # The point of the option: a path never passes the remote login shell, so a
  # space in it needs no quoting and cannot be split. The recorded command line
  # has no path on it, and the tree lands under the spaced name.
  def test_a_secluded_push_into_a_sink_whose_path_holds_a_space
    with_trees do |source, dest|
      spaced = File.join(File.dirname(dest), "a dest")
      options = transfer_options
      log = File.join(File.dirname(dest), "command.txt")
      outcome = OpenRsyncCrystalSsh::Transport.connect(options, :sender,
        host: "example.org", ssh: recording_stand_in(log), sink: spaced,
        protocol: 31, protect_args: true) do |session|
        Core::Sender.new(session, options, ["#{source}/"]).run
      end

      assert_equal 0, outcome.status, outcome.stderr
      assert_same_tree source, spaced
      assert_equal "-s", File.read_lines(log).last
    end
  end

  # What actually goes on the wire first, measured off the connection rather
  # than inferred: the word list one word per NUL, ended by an empty word, and
  # only then the version banner. Stock rsync 3.5.0 opens with
  # `rsync\0.\0<dest>\0\0` for the same run, and this side has to match it or
  # a peer told `-s` reads the version as an argument.
  def test_secluded_arguments_are_written_before_the_version_banner
    with_trees do |_, dest|
      options = transfer_options
      log = File.join(File.dirname(dest), "capture")
      assert_raises(OpenRsyncCrystalSsh::ConnectionFailure) do
        OpenRsyncCrystalSsh::Transport.connect(options, :sender,
          host: "example.org", ssh: sniffing_stand_in(log), sink: dest,
          protocol: 31, protect_args: true) do |session|
          session.wire.read_int
        end
      end

      words = OpenRsyncCrystalSsh::Command.protected_arguments(options, :sender, sink: dest)
      expected = String.build do |io|
        words.each { |word| io << word << '\0' }
        io << '\0'
      end
      stream = File.read("#{log}.stream")

      assert stream.starts_with?(expected), "the word list did not open the stream"
      # The version banner follows the empty word that ends the list.
      version = IO::ByteFormat::LittleEndian.decode(Int32,
        stream.to_slice[expected.bytesize, 4])
      assert_equal 31, version
      # The paths never reached the command line, which is why the list has to
      # carry them.
      refute_includes File.read_lines("#{log}.argv"), dest
    end
  end

  # `--inc-recursive` carries the file list in chunks during the transfer: a
  # push writes them, a pull reads them, and the peer only sends them because
  # the `i` letter asked. The transfer landing the whole tree is the proof that
  # both halves of the decision agreed -- the letter on the peer's command line
  # and the session built to read or write what it promised.
  def test_push_with_a_chunked_file_list
    with_trees do |source, dest|
      options = transfer_options
      log = File.join(File.dirname(dest), "command.txt")
      chunked = false
      outcome = OpenRsyncCrystalSsh::Transport.connect(options, :sender,
        host: "example.org", ssh: recording_stand_in(log), sink: dest,
        protocol: 31, inc_recurse: true) do |session|
        Core::Sender.new(session, options, ["#{source}/"]).run
        chunked = session.inc_recurse?
      end

      assert_equal 0, outcome.status, outcome.stderr
      assert chunked, "the session did not settle on a chunked list"
      assert_same_tree source, dest
      # Measured against stock rsync 3.5.0: the letter sits first in the
      # capability string (`-logDtpre.iLsfxCIvu`), which is where the core puts
      # it too.
      assert_includes File.read_lines(log), "-e.ifxCv"
    end
  end

  def test_pull_with_a_chunked_file_list
    with_trees do |source, dest|
      options = transfer_options
      log = File.join(File.dirname(dest), "command.txt")
      chunked = false
      outcome = OpenRsyncCrystalSsh::Transport.connect(options, :receiver,
        host: "example.org", ssh: recording_stand_in(log), sources: ["#{source}/"],
        protocol: 31, inc_recurse: true) do |session|
        Core::Receiver.new(session, options, dest, sources: ["#{source}/"]).run
        chunked = session.inc_recurse?
      end

      assert_equal 0, outcome.status, outcome.stderr
      assert chunked, "the session did not settle on a chunked list"
      assert_same_tree source, dest
      assert_includes File.read_lines(log), "-e.ifxCv"
    end
  end

  # A requested chunked list that the options cannot carry is narrowed, not
  # refused: the transfer still runs, with one whole list. The session is built
  # from the same answer, so it reads the one list the peer was asked for.
  def test_a_delete_before_the_transfer_narrows_the_chunked_list_away
    with_trees do |source, dest|
      options = transfer_options.copy_with(del: Core::DeleteMode::Before)
      chunked = true
      outcome = OpenRsyncCrystalSsh::Transport.connect(options, :sender,
        host: "example.org", ssh: stand_in(STAND_IN), sink: dest,
        protocol: 31, inc_recurse: true) do |session|
        Core::Sender.new(session, options, ["#{source}/"]).run
        chunked = session.inc_recurse?
      end

      assert_equal 0, outcome.status, outcome.stderr
      refute chunked, "the options cannot carry a list that arrives mid-transfer"
      assert_same_tree source, dest
    end
  end

  # Below protocol 30 the letter has nowhere to go, so the request is refused
  # before anything is spawned: the stand-in would have written its own argv,
  # and it never runs.
  def test_a_chunked_list_below_protocol_30_is_refused_before_ssh_starts
    with_trees do |source, dest|
      options = transfer_options
      log = File.join(File.dirname(dest), "command.txt")
      error = assert_raises(ArgumentError) do
        OpenRsyncCrystalSsh::Transport.connect(options, :sender,
          host: "example.org", ssh: recording_stand_in(log), sink: dest,
          protocol: 27, inc_recurse: true) do |session|
          Core::Sender.new(session, options, ["#{source}/"]).run
        end
      end

      assert_includes error.message.to_s, "--inc-recursive"
      refute File.exists?(log), "ssh was started for a request that was refused"
      assert_empty Dir.children(dest)
    end
  end

  # `--checksum-choice` names the strong checksum and skips the name lists on
  # both ends. The session has to be built with the name too, or it would wait
  # for a list the peer was never asked to write: the settled digest is what
  # says the two ends ran the same one, and the tree is what says the digests
  # were right.
  def test_push_with_a_named_checksum_skips_the_negotiation
    with_trees do |source, dest|
      options = transfer_options.copy_with(checksum_choice: Core::Checksum::Algorithm::MD5)
      log = File.join(File.dirname(dest), "command.txt")
      settled = ""
      negotiated = true
      outcome = OpenRsyncCrystalSsh::Transport.connect(options, :sender,
        host: "example.org", ssh: recording_stand_in(log), sink: dest,
        protocol: 31) do |session|
        Core::Sender.new(session, options, ["#{source}/"]).run
        settled = session.checksum_algorithm.name
        negotiated = session.negotiates_checksum?
      end

      assert_equal 0, outcome.status, outcome.stderr
      assert_equal "md5", settled
      refute negotiated, "a named checksum must not exchange a list"
      assert_same_tree source, dest
      lines = File.read_lines(log)
      assert_includes lines, "--checksum-choice"
      assert_includes lines, "md5"
      refute_includes lines, "-e.fxCv", "the lists were still asked for"
    end
  end

  # Below protocol 30 there is no list negotiation at all, so the only way the
  # name reaches both ends is the peer's command line. A digest whose width
  # differs from the protocol's own (8 bytes for xxh64 against the 16 md4 would
  # use) is the sharpest check that the session honoured it.
  def test_pull_with_a_named_checksum_below_protocol_30
    with_trees do |source, dest|
      options = transfer_options.copy_with(checksum_choice: Core::Checksum::Algorithm::XXH64)
      settled = ""
      outcome = OpenRsyncCrystalSsh::Transport.connect(options, :receiver,
        host: "example.org", ssh: stand_in(STAND_IN), sources: ["#{source}/"],
        protocol: 27) do |session|
        Core::Receiver.new(session, options, dest, sources: ["#{source}/"]).run
        settled = session.checksum_algorithm.name
      end

      assert_equal 0, outcome.status, outcome.stderr
      assert_equal "xxh64", settled
      assert_same_tree source, dest
    end
  end

  # The sink is a remote word, so a space in it only survives if the core
  # quoted it before ssh joined the words for the remote login shell.
  def test_push_into_a_sink_whose_path_holds_a_space
    with_trees do |source, dest|
      spaced = File.join(File.dirname(dest), "a dest")
      options = transfer_options
      outcome = OpenRsyncCrystalSsh::Transport.connect(options, :sender,
        host: "example.org", ssh: stand_in(STAND_IN), sink: spaced) do |session|
        Core::Sender.new(session, options, ["#{source}/"]).run
      end

      assert_equal 0, outcome.status, outcome.stderr
      assert_same_tree source, spaced
    end
  end

  def test_pull_from_a_source_whose_path_holds_a_space
    with_trees do |source, dest|
      spaced = File.join(File.dirname(source), "a source")
      FileUtils.mv(source, spaced)
      options = transfer_options
      outcome = OpenRsyncCrystalSsh::Transport.connect(options, :receiver,
        host: "example.org", ssh: stand_in(STAND_IN), sources: ["#{spaced}/"]) do |session|
        Core::Receiver.new(session, options, dest, sources: ["#{spaced}/"]).run
      end

      assert_equal 0, outcome.status, outcome.stderr
      assert_same_tree spaced, dest
    end
  end

  def test_ssh_chatter_is_kept_apart_from_the_transfer
    with_trees do |source, dest|
      options = transfer_options
      sink = IO::Memory.new
      outcome = OpenRsyncCrystalSsh::Transport.connect(options, :sender,
        host: "example.org", ssh: stand_in(BANNER), sink: dest, stderr_sink: sink) do |session|
        Core::Sender.new(session, options, ["#{source}/"]).run
      end

      assert_equal 0, outcome.status, outcome.stderr
      assert_includes outcome.stderr, "Permanently added"
      assert_equal outcome.stderr, sink.to_s
      assert_same_tree source, dest
    end
  end

  def test_a_refused_connection_is_named_with_ssh_reason
    with_trees do |source, dest|
      options = transfer_options
      error = assert_raises(OpenRsyncCrystalSsh::ConnectionFailure) do
        OpenRsyncCrystalSsh::Transport.connect(options, :sender,
          host: "example.org", ssh: stand_in(REFUSED), sink: dest) do |session|
          Core::Sender.new(session, options, ["#{source}/"]).run
        end
      end

      assert_equal 255, error.status
      assert_includes error.stderr, "Permission denied (publickey)."
      assert_includes error.message.to_s, "Permission denied"
    end
  end

  # A peer that connects but never answers the opening exchange has to be
  # bounded by the caller's timeout, or a build that regresses this would hang
  # the suite rather than fail. `sleep 30` also ignores a closed stdin, so this
  # checks that the deadline bounds the teardown too, not just the read: the
  # child only goes because the failure path kills it within the budget.
  #
  # The stream's own read deadline is what the wire applies here, so the
  # failure arrives as the core's timeout error ("timed out reading ... from
  # the peer"); what matters is that it is a timeout and the call returns.
  def test_the_handshake_is_bounded_by_the_connect_timeout
    with_trees do |source, dest|
      options = transfer_options
      started = Time.instant
      error = assert_raises(OpenRsyncCrystalCore::Error) do
        OpenRsyncCrystalSsh::Transport.connect(options, :sender,
          host: "example.org", ssh: stand_in("sleep 30"), sink: dest,
          timeout: 200.milliseconds) do |session|
          Core::Sender.new(session, options, ["#{source}/"]).run
        end
      end
      elapsed = Time.instant - started

      assert_includes error.message.to_s, "timed out"
      assert elapsed < 5.seconds, "the deadline did not bound the call"
    end
  end

  # A peer that exits with a status other than ssh's own failure code during
  # the handshake is still a dead transport, and its stderr carries the reason,
  # so it is named as a RemoteFailure instead of surfacing as a bare end of
  # stream.
  def test_a_non_255_peer_death_during_the_handshake_is_named
    with_trees do |source, dest|
      options = transfer_options
      error = assert_raises(OpenRsyncCrystalSsh::RemoteFailure) do
        OpenRsyncCrystalSsh::Transport.connect(options, :sender,
          host: "example.org", ssh: stand_in(%q(echo "gone" >&2; exit 7)),
          sink: dest) do |session|
          Core::Sender.new(session, options, ["#{source}/"]).run
        end
      end

      assert_equal 7, error.status
      assert_includes error.stderr, "gone"
      assert_includes error.message.to_s, "gone"
    end
  end

  # A peer that answers the opening exchange and only then dies is the case a
  # bare `yield` used to lose: the block's read hits end of stream and the
  # reason on ssh's stderr is discarded. The stand-in reads the client's four
  # version bytes with `head -c 4`, echoes them straight back as its own
  # version (so the value is whatever the core sent, and no byte order has to
  # be assumed here), writes four NUL seed bytes, then says why and dies. That
  # leaves the handshake complete and the stream dead exactly when the block
  # reads, which is the mid-transfer death under test.
  MID_SESSION_DEATH = %q(head -c 4; printf '\000\000\000\000'; echo "gone" >&2; exit STATUS)

  def test_a_mid_session_ssh_death_is_a_connection_failure
    death = MID_SESSION_DEATH.gsub("STATUS", "255")
    with_trees do |_, dest|
      options = transfer_options
      error = assert_raises(OpenRsyncCrystalSsh::ConnectionFailure) do
        OpenRsyncCrystalSsh::Transport.connect(options, :sender,
          host: "example.org", ssh: stand_in(death), sink: dest) do |session|
          session.wire.read_int
        end
      end

      assert_equal 255, error.status
      assert_includes error.stderr, "gone"
    end
  end

  def test_a_mid_session_non_255_death_is_a_remote_failure
    death = MID_SESSION_DEATH.gsub("STATUS", "7")
    with_trees do |_, dest|
      options = transfer_options
      error = assert_raises(OpenRsyncCrystalSsh::RemoteFailure) do
        OpenRsyncCrystalSsh::Transport.connect(options, :sender,
          host: "example.org", ssh: stand_in(death), sink: dest) do |session|
          session.wire.read_int
        end
      end

      assert_equal 7, error.status
      assert_includes error.stderr, "gone"
    end
  end

  # A peer that answers the exchange, stalls, and then exits nonzero is the
  # usual rsync failure shape when the caller's own stream deadline fires
  # first. The deadline is the caller's policy and the real cause, so it wins
  # over the peer's exit status: the timeout reaches the caller even though
  # the peer's death would classify as a `RemoteFailure`.
  #
  # The deadline can reach a caller in two shapes, and the core's release moved
  # which one a read sees. The draining fiber is started by the roles now
  # (`Sender#run`, `Receiver#run`), not by the handshake, so a read taken
  # straight off the wire reports the pipe's own `IO::TimeoutError`, while one
  # taken through the running fiber reports the wire's `StreamError` with that
  # timeout as its cause. Both are the caller's deadline and neither may be
  # replaced by the peer's status, so both are covered here.
  STALLED_DEATH = %q(head -c 4; printf '\000\000\000\000'; sleep 1; echo "gone" >&2; exit 7)

  def test_a_stalled_peer_that_exits_nonzero_leaves_the_deadline_in_charge
    with_trees do |_, dest|
      options = transfer_options
      error = assert_raises(OpenRsyncCrystalCore::StreamError) do
        OpenRsyncCrystalSsh::Transport.connect(options, :sender,
          host: "example.org", ssh: stand_in(STALLED_DEATH), sink: dest) do |session|
          session.wire.start_reader
          session.wire.timeout = 200.milliseconds
          session.wire.read_int
        end
      end

      assert_includes error.message.to_s, "timed out"
      assert error.cause.is_a?(IO::TimeoutError), "the caller's deadline is the cause"
    end
  end

  # The same deadline, read before the draining fiber exists: the pipe raises
  # its timeout straight through, so the transport has to recognise a bare
  # `IO::TimeoutError` as the caller's deadline too rather than let the peer's
  # nonzero exit be named as the failure.
  def test_a_deadline_read_before_the_reader_starts_is_the_deadline_too
    with_trees do |_, dest|
      options = transfer_options
      error = assert_raises(IO::TimeoutError) do
        OpenRsyncCrystalSsh::Transport.connect(options, :sender,
          host: "example.org", ssh: stand_in(STALLED_DEATH), sink: dest) do |session|
          session.wire.timeout = 200.milliseconds
          session.wire.read_int
        end
      end

      assert_includes error.message.to_s, "timed out"
    end
  end

  # A real host is not available to CI, so these run only when the operator
  # names one. They cover the Phase 1b check: push and pull against stock rsync
  # on a remote machine over ssh.
  def test_push_and_pull_over_a_real_ssh
    with_real_host("openrsync-ssh") do |host, ssh, remote, source, pulled|
      options = transfer_options

      push = OpenRsyncCrystalSsh::Transport.connect(options, :sender,
        host: host, ssh: ssh, sink: remote) do |session|
        Core::Sender.new(session, options, ["#{source}/"]).run
      end
      assert_equal 0, push.status, push.stderr

      pull = OpenRsyncCrystalSsh::Transport.connect(options, :receiver,
        host: host, ssh: ssh, sources: ["#{remote}/"]) do |session|
        Core::Receiver.new(session, options, pulled, sources: ["#{remote}/"]).run
      end
      assert_equal 0, pull.status, pull.stderr

      assert_equal contents(source), contents(pulled)
    end
  end

  # The stand-in specs check that the core quotes a remote path holding a
  # space; here a real login shell does the splitting, so the same path is a
  # real one: the remote tree has to be created under the name with the space
  # in it and read back through the same quoting.
  def test_remote_paths_with_a_space_over_a_real_ssh
    with_real_host("openrsync ssh") do |host, ssh, remote, source, pulled|
      options = transfer_options

      push = OpenRsyncCrystalSsh::Transport.connect(options, :sender,
        host: host, ssh: ssh, sink: remote) do |session|
        Core::Sender.new(session, options, ["#{source}/"]).run
      end
      assert_equal 0, push.status, push.stderr

      pull = OpenRsyncCrystalSsh::Transport.connect(options, :receiver,
        host: host, ssh: ssh, sources: ["#{remote}/"]) do |session|
        Core::Receiver.new(session, options, pulled, sources: ["#{remote}/"]).run
      end
      assert_equal 0, pull.status, pull.stderr

      assert_equal contents(source), contents(pulled)
    end
  end

  # ssh's own failure over a real ssh rather than a stand-in: a port that
  # nothing listens on, so ssh exits 255 and its reason is on stderr. No host
  # is involved, so this runs wherever ssh is installed. The connect timeout
  # keeps the port TOCTOU from hanging: if another process grabs the port and
  # does not speak ssh, ssh gives up instead of waiting on the banner.
  def test_a_refused_real_ssh_is_a_connection_failure
    ssh = SshOptions.new(port: closed_port, batch_mode: true,
      connect_timeout: 5, config: ["StrictHostKeyChecking=accept-new"])
    skip "the ssh program is not installed" unless Process.find_executable(ssh.program)

    options = transfer_options
    error = assert_raises(OpenRsyncCrystalSsh::ConnectionFailure) do
      OpenRsyncCrystalSsh::Transport.connect(options, :sender,
        host: "127.0.0.1", ssh: ssh, sink: "/tmp/openrsync-ssh-nothing") do |session|
        session.wire.read_int
      end
    end

    assert_equal 255, error.status
    refute_empty error.stderr
  end

  # Sets up one run against the host the operator named: the ssh record built
  # from their environment, a remote scratch path named after *label*, and a
  # local source and sink. Both scratch sides are removed afterwards; the
  # remote cleanup is best effort, because a host cannot be made to fail the
  # spec by refusing it.
  #
  # The host is one an operator named, so ssh must not stop to ask about its
  # key: accept it the first time and fail if it changes later. An identity
  # file can be named for a host that does not fall back to the usual ones,
  # and naming one also turns off the agent's keys: a server with a low
  # MaxAuthTries counts every wrong offer and a working key can arrive too
  # late.
  private def with_real_host(label : String, &)
    host = ENV["OPENRSYNC_SSH_HOST"]?
    skip "set OPENRSYNC_SSH_HOST (and optionally OPENRSYNC_SSH_PATH) to run" unless host

    identity = ENV["OPENRSYNC_SSH_IDENTITY"]?
    config = ["StrictHostKeyChecking=accept-new"]
    config << "IdentitiesOnly=yes" if identity
    ssh = SshOptions.new(
      port: ENV["OPENRSYNC_SSH_PORT"]?.try(&.to_i),
      identity_files: identity ? [identity] : [] of String,
      batch_mode: true,
      config: config)
    base = ENV["OPENRSYNC_SSH_PATH"]? || "/tmp"
    remote = File.join(base, "#{label}-#{Random::Secure.hex(4)}")
    root = File.join(Dir.tempdir, "openrsync-ssh-#{Random::Secure.hex(4)}")
    source = File.join(root, "source")
    pulled = File.join(root, "pulled")

    begin
      build_fixture(source)
      Dir.mkdir_p(pulled)
      yield host, ssh, remote, source, pulled
    ensure
      FileUtils.rm_rf(root)
      cleanup_remote(ssh, host, remote)
    end
  end

  # A port that was just free and is now closed: binding port 0 and closing it
  # again leaves a port nothing listens on, so ssh is refused at once instead
  # of waiting on a handshake that never comes.
  private def closed_port : Int32
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.port
    server.close
    port
  end

  # The stand-in runs as `/bin/sh -c '<body>' stand-in`, so `$0` is the
  # stand-in's name, `$1` is the host and the rest is the remote command the
  # way a remote login shell would see it.
  private def stand_in(body : String) : SshOptions
    SshOptions.new(program: "/bin/sh", extra_args: ["-c", body, "stand-in"])
  end

  # The stand-in that leaves its argv in *log*.
  private def recording_stand_in(log : String) : SshOptions
    stand_in(RECORDING.gsub("LOGFILE", log))
  end

  # The stand-in that leaves its argv and the first bytes it was sent beside
  # *log*: `<log>.argv` and `<log>.stream`.
  private def sniffing_stand_in(log : String) : SshOptions
    stand_in(SNIFFING.gsub("LOGFILE", log))
  end

  # The flags every interop check needs: recurse, and keep the attributes a
  # tree comparison looks at.
  private def transfer_options : Core::Options
    Core::Options.new(recursive: true, preserve_times: true,
      preserve_perms: true, preserve_links: true)
  end

  private def build_fixture(root : String) : Nil
    {
      "hello.txt"         => "hello\n",
      "empty.txt"         => "",
      "sub/nested.txt"    => "nested line\n" * 64,
      "sub/deep/more.txt" => "deeper\n" * 32,
    }.each do |name, text|
      path = File.join(root, name)
      Dir.mkdir_p(File.dirname(path))
      File.write(path, text)
    end
    File.symlink("hello.txt", File.join(root, "hello.link"))
  end

  # Paths and contents only: a real host's filesystem is free to disagree with
  # this one about permissions, and the real-ssh check is about the transport.
  private def contents(root : String) : Hash(String, String)
    prefix = root.ends_with?("/") ? root : "#{root}/"
    entries = {} of String => String
    # Dotfiles count too: two trees that differ only in a `.`-prefixed entry
    # must not compare equal.
    hidden = File::MatchOptions.glob_default | File::MatchOptions::DotFiles
    Dir.glob("#{prefix}**/*", match: hidden).sort!.each do |path|
      relative = path[prefix.size..]
      entries[relative] =
        if File.symlink?(path)
          "link:#{File.readlink(path)}"
        elsif File.directory?(path)
          "dir"
        else
          "file:#{File.read(path)}"
        end
    end
    entries
  end

  # Removes the remote scratch directory. `ssh.argv` already starts with the
  # program, so only the words after it are passed on; passing the whole argv
  # would make ssh read a second copy of the program name as the host and send
  # the cleanup to the wrong place. The path is a remote word: ssh joins the
  # remaining words with spaces and the remote login shell splits them again,
  # so it is single-quoted here to reach that shell as one word that does not
  # expand, even when a base from OPENRSYNC_SSH_PATH holds a space or a
  # metacharacter.
  private def cleanup_remote(ssh : SshOptions, host : String, path : String) : Nil
    ::Process.run(ssh.program, ssh.argv[1..] + [host, "rm", "-rf", shell_quote(path)],
      output: ::Process::Redirect::Close, error: ::Process::Redirect::Close)
  rescue
    # Best effort: a host that refuses the cleanup is not a test failure.
  end

  # Single-quotes a word for the remote login shell, so the shell passes it
  # through literally. An embedded single quote is closed, escaped and reopened,
  # which is the only way to put one inside a single-quoted shell word.
  private def shell_quote(word : String) : String
    "'#{word.gsub("'", "'\\''")}'"
  end

  private def with_trees(&)
    root = File.join(Dir.tempdir, "openrsync-ssh-#{Random::Secure.hex(6)}")
    parent = File.join(root, "trees")
    source = File.join(parent, "source")
    dest = File.join(parent, "dest")
    begin
      Dir.mkdir_p(parent)
      build_fixture(source)
      Dir.mkdir_p(dest)
      yield source, dest
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
