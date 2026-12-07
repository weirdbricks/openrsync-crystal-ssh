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

  def test_outcome_reads_the_status
    assert OpenRsyncCrystalSsh::Outcome.new(0, "").ok?
    refute OpenRsyncCrystalSsh::Outcome.new(3, "").ok?
    refute OpenRsyncCrystalSsh::Outcome.new(3, "").ssh_failed?
    assert OpenRsyncCrystalSsh::Outcome.new(255, "").ssh_failed?
  end
end
