require "./spec_helper"

class CommandTest < Minitest::Test
  private def build(mode : Symbol = :sender,
                    *,
                    host : String = "example.org",
                    rsync : Core::Options = Core::Options.new,
                    ssh : SshOptions = SshOptions.new,
                    sources : Array(String) = [] of String,
                    sink : String? = nil,
                    verbose : Int32 = 0,
                    protocol : Int32 = Core::Session::DEFAULT_PROTOCOL) : Array(String)
    OpenRsyncCrystalSsh::Command.build(rsync, mode, host: host, ssh: ssh,
      sources: sources, sink: sink, verbose: verbose, protocol: protocol)
  end

  def test_a_push_builds_the_remote_receiver_command
    assert_equal ["ssh", "--", "example.org", "rsync", "--server", ".", "/srv/dest"],
      build(sink: "/srv/dest")
  end

  def test_a_pull_asks_the_remote_end_to_be_the_sender
    assert_equal ["ssh", "--", "example.org", "rsync", "--server", "--sender", ".", "/srv/src/"],
      build(:receiver, sources: ["/srv/src/"])
  end

  def test_ssh_options_go_before_the_host
    argv = build(ssh: SshOptions.new(port: 2222, user: "deploy"), sink: "/d")

    assert_equal ["ssh", "-p", "2222", "-l", "deploy", "--", "example.org", "rsync"],
      argv.first(8)
  end

  def test_the_shared_flags_come_from_the_core_builder
    rsync = Core::Options.new(recursive: true, preserve_times: true)
    argv = build(rsync: rsync, sink: "/d")

    assert_equal ["ssh", "--", "example.org", "rsync", "--server", "-r", "-t", ".", "/d"], argv
  end

  def test_verbose_adds_another_v_on_the_remote_side
    assert_equal 2, build(verbose: 2, sink: "/d").count("-v")
  end

  # The remote words are joined by ssh with spaces and split again by the
  # remote login shell, so the core quotes a path that needs it.
  def test_a_remote_path_with_a_space_travels_as_one_quoted_word
    assert_equal "'/srv/my dest'", build(sink: "/srv/my dest").last
  end

  # `-4`/`-6` and the `--` guard are ssh's own; an `-e`-style wrapper with a
  # different name gets neither, exactly as `fargs_is_ssh()` decides upstream.
  def test_a_wrapper_program_gets_no_ssh_only_words
    rsync = Core::Options.new(ipf: 4)
    argv = build(rsync: rsync, ssh: SshOptions.new(program: "/opt/wrap/myssh"), sink: "/d")

    assert_equal ["/opt/wrap/myssh", "example.org", "rsync", "--server", ".", "/d"], argv
  end

  def test_a_real_ssh_still_gets_the_family_flag_and_the_guard
    rsync = Core::Options.new(ipf: 4)
    argv = build(rsync: rsync, sink: "/d")

    assert_equal ["ssh", "-4", "--", "example.org"], argv.first(4)
  end

  def test_a_remote_path_with_a_control_byte_is_refused_by_the_core
    assert_raises(Core::Error) { build(sink: "/srv/des\nt") }
  end

  def test_a_host_that_looks_like_an_option_is_refused
    assert_raises(Core::Error) { build(host: "-oProxyCommand=evil", sink: "/d") }
  end

  # The program reaches the core as `ssh_prog`, which is split on whitespace and
  # then spliced out for the full ssh argv. A spaced program would become two
  # core words, so the second one would land where the host belongs; the build
  # has to refuse it rather than produce that argv silently.
  def test_a_program_with_a_space_is_refused
    assert_raises(ArgumentError) do
      build(ssh: SshOptions.new(program: "/opt/my tools/ssh"), sink: "/d")
    end
  end

  def test_an_unknown_mode_is_refused
    assert_raises(ArgumentError) { build(:sideways, sink: "/d") }
  end

  # From protocol 30 the server derives what it may announce from the letters
  # in `-e`, so a caller that chose a newer protocol has to see them travel.
  # At 27 rsync sends no such word at all.
  def test_a_protocol_30_transfer_carries_the_capability_string
    assert_includes build(protocol: 30, sink: "/d"),
      "-#{Core::Session.capability_string(30, negotiate: true)}"
  end

  def test_a_protocol_27_transfer_carries_no_capability_string
    assert_equal ["ssh", "--", "example.org", "rsync", "--server", ".", "/d"],
      build(protocol: 27, sink: "/d")
  end
end
