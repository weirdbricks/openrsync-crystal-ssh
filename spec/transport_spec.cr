require "./spec_helper"

class TransportTest < Minitest::Test
  # A sink that is gone as soon as it is written to, standing in for a full
  # disk or a closed terminal.
  class FailingSink < IO
    def read(slice : Bytes) : Int32
      raise IO::Error.new("the sink is unreadable")
    end

    def write(slice : Bytes) : Nil
      raise IO::Error.new("the sink is gone")
    end
  end

  # The same, for a sink that fails outside the `IO` error hierarchy: the
  # mirror is only diagnostics, so no failure of it may end the drain, and a
  # raise that escaped would land in the spawned fiber instead.
  class ExplodingSink < IO
    def read(slice : Bytes) : Int32
      raise RuntimeError.new("the sink is unreadable")
    end

    def write(slice : Bytes) : Nil
      raise RuntimeError.new("the sink exploded")
    end
  end

  def test_round_trips_bytes_through_the_child
    transport = OpenRsyncCrystalSsh::Transport.new(["cat"])
    transport.write("hello".to_slice)
    transport.close_write

    # A single read is allowed to return less than is available, so the whole
    # echo is read to the end rather than assuming one read holds it all.
    assert_equal "hello", transport.gets_to_end
    assert_equal 0, transport.finish(5.seconds)
    transport.close
  end

  def test_keeps_what_ssh_says_on_stderr_and_its_status
    transport = OpenRsyncCrystalSsh::Transport.new(["sh", "-c", "echo boom >&2; exit 3"])
    transport.close_write

    assert_equal 3, transport.finish(5.seconds)
    assert_equal "boom\n", transport.stderr_text
    assert_equal 3, transport.status
    refute transport.connection_failure?
    transport.close
  end

  # 255 is ssh saying the connection never happened, not rsync failing.
  def test_names_ssh_own_failure_status
    transport = OpenRsyncCrystalSsh::Transport.new(["sh", "-c", "echo denied >&2; exit 255"])
    transport.close_write

    assert_equal 255, transport.finish(5.seconds)
    assert transport.connection_failure?
    assert_equal "denied\n", transport.stderr_text
    transport.close
  end

  def test_mirrors_stderr_to_a_live_sink
    sink = IO::Memory.new
    transport = OpenRsyncCrystalSsh::Transport.new(
      ["sh", "-c", "echo first >&2; echo second >&2"], stderr_sink: sink)
    transport.close_write
    transport.finish(5.seconds)

    assert_equal "first\nsecond\n", sink.to_s
    assert_equal "first\nsecond\n", transport.stderr_text
    transport.close
  end

  def test_caps_the_copy_and_counts_what_it_dropped
    transport = OpenRsyncCrystalSsh::Transport.new(
      ["sh", "-c", "printf 'xxxxxxxxxx' >&2"], stderr_limit: 4)
    transport.close_write

    assert_equal 0, transport.finish(5.seconds)
    assert_equal "xxxx", transport.stderr_text
    assert_equal 6, transport.stderr_dropped
    transport.close
  end

  # A talkative peer must not fill the pipe and stop ssh writing; the drain
  # fiber keeps taking bytes while the protocol is busy.
  def test_a_flood_on_stderr_does_not_wedge_teardown
    transport = OpenRsyncCrystalSsh::Transport.new(
      ["sh", "-c", "yes y | head -c 1048576 >&2"], stderr_limit: 1024)
    transport.close_write
    started = Time.instant

    assert_equal 0, transport.finish(10.seconds)

    assert (Time.instant - started) < 10.seconds
    assert_equal 1024, transport.stderr_text.size
    assert transport.stderr_dropped > 0
    transport.close
  end

  # A sink that raises must not be allowed to stop the drain: if it did, ssh's
  # stderr pipe would fill and ssh would block writing it while the protocol is
  # still running. The bytes still land in the bounded copy, and the drain keeps
  # consuming until the pipe really closes.
  def test_a_failing_stderr_sink_does_not_wedge_the_drain
    transport = OpenRsyncCrystalSsh::Transport.new(
      ["sh", "-c", "yes y | head -c 204800 >&2"],
      stderr_sink: FailingSink.new, stderr_limit: 1024)
    transport.close_write

    assert_equal 0, transport.finish(10.seconds)
    assert_equal 1024, transport.stderr_text.size
    assert transport.stderr_dropped > 0
    transport.close
  end

  def test_a_sink_failure_outside_io_does_not_wedge_the_drain
    transport = OpenRsyncCrystalSsh::Transport.new(
      ["sh", "-c", "yes y | head -c 204800 >&2"],
      stderr_sink: ExplodingSink.new, stderr_limit: 1024)
    transport.close_write

    assert_equal 0, transport.finish(10.seconds)
    assert_equal 1024, transport.stderr_text.size
    transport.close
  end

  # A negative limit has to be refused before ssh is spawned, so a bad
  # argument never leaves an unreaped child behind.
  def test_rejects_a_negative_stderr_limit_before_spawning
    assert_raises(ArgumentError) do
      OpenRsyncCrystalSsh::Transport.new(["sleep", "30"], stderr_limit: -1)
    end
  end

  def test_finish_kills_a_wedged_child
    transport = OpenRsyncCrystalSsh::Transport.new(["sleep", "30"])
    started = Time.instant
    status = transport.finish(100.milliseconds)

    assert_equal(-1, status)
    assert (Time.instant - started) < 5.seconds
    transport.close
  end

  # Closing has to reap the child, not just close the pipes, and a second close
  # has to be harmless.
  def test_close_reaps_the_child_and_is_idempotent
    transport = OpenRsyncCrystalSsh::Transport.new(["cat"])
    pid = transport.pid

    transport.close
    assert transport.closed?
    refute ::Process.exists?(pid), "the child was not reaped"

    transport.close
    assert transport.closed?
  end

  def test_close_after_a_finish_is_harmless
    transport = OpenRsyncCrystalSsh::Transport.new(["sh", "-c", "exit 3"])
    transport.close_write
    assert_equal 3, transport.finish(5.seconds)

    transport.close
    assert transport.closed?
  end

  # `Wire#timeout` reaches a child process only if the deadline is forwarded to
  # the pipe ssh's stdout comes from.
  def test_forwards_a_read_deadline_to_the_child
    transport = OpenRsyncCrystalSsh::Transport.new(["sleep", "30"])
    transport.read_timeout = 100.milliseconds

    assert_raises(IO::TimeoutError) { transport.read(Bytes.new(1)) }
    transport.close
  end

  def test_open_builds_the_command_for_the_mode_and_host
    transport = OpenRsyncCrystalSsh::Transport.open(Core::Options.new, :sender,
      host: "example.org", ssh: SshOptions.new(program: "/bin/true"), sink: "/d")

    assert_equal ["/bin/true", "example.org", "rsync", "--server", ".", "/d"], transport.command
    transport.close
  end

  # A `--secluded-args` run wedges the paths out of the command line, so the
  # words they became have to travel on the stream instead. The transport
  # builds them before ssh starts and reports them, because a caller that
  # drives the handshake itself is the one that has to write them.
  def test_open_reports_the_secluded_arguments_and_keeps_the_paths_off_the_line
    transport = OpenRsyncCrystalSsh::Transport.open(Core::Options.new, :sender,
      host: "example.org", ssh: SshOptions.new(program: "/bin/true"), sink: "/d",
      protect_args: true)

    assert_equal ["/bin/true", "example.org", "rsync", "--server", "-s"], transport.command
    assert_equal ["rsync", ".", "/d"], transport.protected_arguments
    transport.close
  end

  def test_open_without_secluded_arguments_has_no_words_to_send
    transport = OpenRsyncCrystalSsh::Transport.open(Core::Options.new, :sender,
      host: "example.org", ssh: SshOptions.new(program: "/bin/true"), sink: "/d")

    assert_nil transport.protected_arguments
    assert_equal "/d", transport.command.last
    transport.close
  end

  # The chunked-list answer is reported as well, because a caller that builds
  # its own session after `open` has to pass it on: built from a different
  # answer, the session would read chunks the peer never wrote.
  def test_open_reports_whether_the_file_list_is_chunked
    transport = OpenRsyncCrystalSsh::Transport.open(Core::Options.new(recursive: true),
      :sender, host: "example.org", ssh: SshOptions.new(program: "/bin/true"),
      sink: "/d", protocol: 31, inc_recurse: true)

    assert transport.inc_recurse?
    assert_includes transport.command, "-e.ifxCv"
    transport.close
  end

  def test_open_narrows_a_chunked_list_the_options_cannot_carry
    # The rule is the reference's asymmetry: a delete timing narrows a pull's
    # list away and leaves a push's alone.
    transport = OpenRsyncCrystalSsh::Transport.open(
      Core::Options.new(recursive: true, del: Core::DeleteMode::Before),
      :receiver, host: "example.org", ssh: SshOptions.new(program: "/bin/true"),
      sources: ["/s"], protocol: 31, inc_recurse: true)

    refute transport.inc_recurse?
    transport.close
  end

  def test_open_refuses_a_chunked_list_below_protocol_30
    assert_raises(ArgumentError) do
      OpenRsyncCrystalSsh::Transport.open(Core::Options.new(recursive: true),
        :sender, host: "example.org", ssh: SshOptions.new(program: "/bin/true"),
        sink: "/d", protocol: 27, inc_recurse: true)
    end
  end

  def test_outcome_reads_the_status
    assert OpenRsyncCrystalSsh::Outcome.new(0, "").ok?
    refute OpenRsyncCrystalSsh::Outcome.new(3, "").ok?
    refute OpenRsyncCrystalSsh::Outcome.new(3, "").ssh_failed?
    assert OpenRsyncCrystalSsh::Outcome.new(255, "").ssh_failed?
  end

  # The zstd worker count is a local knob: it never travels on the wire or on
  # the peer's command line, so the session `connect` builds is the only place
  # it can be observed. A peer that answers the opening exchange and exits lets
  # the spec look at that session without running a transfer.
  def test_connect_forwards_the_zstd_worker_count_to_the_session
    script = "dd bs=4 count=1 of=/dev/null 2>/dev/null; " \
             "printf '\\037\\000\\000\\000\\000\\000\\000\\000'"
    workers = 0
    outcome = OpenRsyncCrystalSsh::Transport.connect(
      Core::Options.new(compress: true, compress_workers: 4), :sender,
      host: "example.org", ssh: stand_in(script),
      sink: "/tmp/openrsync-ssh-workers") do |session|
      workers = session.compression_workers
    end

    assert_equal 0, outcome.status, outcome.stderr
    assert_equal 4, workers
  end

  def test_connect_defaults_the_zstd_worker_count_to_one
    script = "dd bs=4 count=1 of=/dev/null 2>/dev/null; " \
             "printf '\\037\\000\\000\\000\\000\\000\\000\\000'"
    workers = 0
    outcome = OpenRsyncCrystalSsh::Transport.connect(
      Core::Options.new(compress: true), :sender,
      host: "example.org", ssh: stand_in(script),
      sink: "/tmp/openrsync-ssh-workers-default") do |session|
      workers = session.compression_workers
    end

    assert_equal 0, outcome.status, outcome.stderr
    assert_equal 1, workers
  end

  # The stand-in program: `/bin/sh -c <body> stand-in`, followed by the argv the
  # core built for it. That is what ssh does with a remote command, so the body
  # sees the host in $1 and can act on it.
  private def stand_in(script : String) : SshOptions
    SshOptions.new(program: "/bin/sh", extra_args: ["-c", script, "stand-in"])
  end

  # A peer killed by a signal mid-session is a dead ssh, so the caller sees a
  # named failure with ssh's reason, not the bare end of stream the library
  # exists to avoid. -1 alone cannot say this: a wait our own deadline killed
  # also reads as -1, and that case keeps the original failure instead.
  def test_a_signal_killed_ssh_is_a_connection_failure
    error = assert_raises(OpenRsyncCrystalSsh::ConnectionFailure) do
      OpenRsyncCrystalSsh::Transport.connect(Core::Options.new, :sender,
        host: "example.org", ssh: stand_in("kill -9 $$"),
        sink: "/tmp/openrsync-ssh-signal") do |session|
        session.wire.read_int
      end
    end

    assert_includes error.message.to_s, "signal"
    assert_equal(-1, error.status)
  end

  # A caller that is handed the transport before the handshake can stop the
  # connect: terminating ssh ends the handshake's read, the connect raises
  # instead of waiting for a peer that never answers, and the child is reaped
  # with no process left behind.
  def test_a_connect_stopped_before_the_handshake_reaps_ssh
    pid_file = File.join(Dir.tempdir, "openrsync-ssh-stop-#{Random::Secure.hex(4)}")
    script = "echo $$ > #{pid_file}; exec sleep 30"
    begin
      assert_raises(IO::Error) do
        OpenRsyncCrystalSsh::Transport.connect(Core::Options.new, :sender,
          host: "example.org", ssh: stand_in(script),
          sink: "/tmp/openrsync-ssh-stop",
          on_transport: ->(transport : OpenRsyncCrystalSsh::Transport) {
            spawn do
              sleep 200.milliseconds
              transport.terminate
            end
            nil
          }) do |session|
          session.wire.read_int
        end
      end

      pid = File.read(pid_file).strip.to_i64
      refute Process.exists?(pid)
    ensure
      File.delete(pid_file) if File.exists?(pid_file)
    end
  end

  # ssh passes a remote command's exit code through verbatim, so a remote that
  # exits 255 cannot be told apart from ssh's own failure. It is reported as
  # `ConnectionFailure` (best-effort, by status), not silently as success.
  def test_a_remote_that_exits_255_is_reported_as_ssh_failure
    # Answer the handshake (server version 31, seed 0) and then exit 255, so
    # the failure lands after a live session, the case the status cannot name.
    script = "dd bs=4 count=1 of=/dev/null 2>/dev/null; " \
             "printf '\\037\\000\\000\\000\\000\\000\\000\\000'; exit 255"
    error = assert_raises(OpenRsyncCrystalSsh::ConnectionFailure) do
      OpenRsyncCrystalSsh::Transport.connect(Core::Options.new, :sender,
        host: "example.org", ssh: stand_in(script),
        sink: "/tmp/openrsync-ssh-remote-255") do |session|
        session.wire.read_int
      end
    end

    assert_equal 255, error.status
  end

  # ssh's stderr is untrusted bytes. A non-rsync peer can write invalid UTF-8
  # anywhere, and the capture must hand a caller a String a strict consumer
  # (a JSON log) can accept, so stray bytes are dropped rather than passed on.
  # The bytes include a lone continuation, an out-of-range byte, an overlong
  # NUL (C0 80) and a surrogate (ED A0 80), which a structural check would miss.
  def test_stderr_text_is_valid_utf8_even_for_invalid_bytes
    transport = OpenRsyncCrystalSsh::Transport.new(
      ["sh", "-c", "printf 'a\\200b\\377c\\300\\200d\\355\\240\\200e' >&2"])
    transport.close_write
    transport.finish(5.seconds)

    text = transport.stderr_text
    assert text.valid_encoding?
    assert_equal "abcde", text
    transport.close
  end

  # A limit that lands inside a multi-byte character must not leave half of it.
  def test_a_limit_inside_a_multibyte_character_drops_the_partial
    transport = OpenRsyncCrystalSsh::Transport.new(
      ["sh", "-c", "printf '\\303\\251' >&2"], stderr_limit: 1)
    transport.close_write
    transport.finish(5.seconds)

    text = transport.stderr_text
    assert text.valid_encoding?
    assert_equal "", text
    transport.close
  end
end
