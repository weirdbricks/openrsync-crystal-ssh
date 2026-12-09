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
                    protocol : Int32 = Core::Session::DEFAULT_PROTOCOL,
                    protect_args : Bool = false) : Array(String)
    OpenRsyncCrystalSsh::Command.build(rsync, mode, host: host, ssh: ssh,
      sources: sources, sink: sink, verbose: verbose, protocol: protocol,
      protect_args: protect_args)
  end

  private def secluded(rsync : Core::Options, mode : Symbol,
                       *, sources : Array(String) = [] of String,
                       sink : String? = nil) : Array(String)
    OpenRsyncCrystalSsh::Command.protected_arguments(rsync, mode,
      sources: sources, sink: sink)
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

  # `--secluded-args` (`-s`, `--protect-args`) stops the command line where
  # rsync stops it. Measured against stock rsync 3.5.0: `-a -s` asks a peer for
  # `rsync --server -slogDtpre.iLsfxCIvu` and writes nothing after it, while
  # the same run without `-s` writes the full stop and the destination. The
  # core keeps one element per option rather than rsync's single cluster, so
  # `-s` is a word of its own here; the peer's parser reads either.
  def test_a_secluded_args_push_stops_the_command_line_at_the_letter
    assert_equal ["ssh", "--", "example.org", "rsync", "--server", "-r", "-s"],
      build(rsync: Core::Options.new(recursive: true), sink: "/srv/dest",
        protect_args: true)
  end

  def test_a_secluded_args_pull_stops_the_command_line_at_the_letter
    assert_equal ["ssh", "--", "example.org", "rsync", "--server", "--sender", "-r", "-s"],
      build(:receiver, rsync: Core::Options.new(recursive: true),
        sources: ["/srv/src/"], protect_args: true)
  end

  # From protocol 30 the capability string is a word of the command line too,
  # and the letter still ends it: the peer reads the letters, then its
  # arguments off the connection.
  def test_a_secluded_args_run_at_protocol_30_keeps_the_capability_string
    argv = build(rsync: Core::Options.new(recursive: true), sink: "/d",
      protocol: 31, protect_args: true)

    assert_equal "-#{Core::Session.capability_string(31, negotiate: true)}", argv[-2]
    assert_equal "-s", argv[-1]
  end

  # The words the peer reads off the connection instead, built by the core's
  # own helper rather than re-derived here: rsync's name first (its own parser
  # skips `argv[0]`), then the tail the command line lost. Measured: stock
  # rsync 3.5.0 opens the connection with `rsync\0.\0<dest>\0\0` for this
  # run, and the handshake adds the empty word that ends it.
  def test_secluded_arguments_carry_the_tail_the_command_line_lost
    assert_equal ["rsync", ".", "/srv/dest"],
      secluded(Core::Options.new, :sender, sink: "/srv/dest")
  end

  def test_secluded_arguments_keep_the_receivers_direction_flags
    assert_equal ["rsync", "-L", ".", "/srv/src/"],
      secluded(Core::Options.new(copy_links: true), :receiver, sources: ["/srv/src/"])
  end

  # A secluded word never passes a login shell, so it travels raw: the space
  # stays a space instead of becoming quoting the peer would have to undo. The
  # very same path on the command line does get quoted, which is the contrast
  # the option exists for.
  def test_a_secluded_argument_is_not_quoted
    assert_equal ["rsync", ".", "/srv/my dest"],
      secluded(Core::Options.new, :sender, sink: "/srv/my dest")
    assert_equal "'/srv/my dest'", build(rsync: Core::Options.new, sink: "/srv/my dest").last
  end

  # An empty path is the current directory on the command line, and it has to
  # stay that on the wire: an empty word would end the list instead.
  def test_an_empty_sink_becomes_the_full_stop
    assert_equal ["rsync", ".", "."],
      secluded(Core::Options.new, :sender, sink: "")
  end

  # The two halves must not drift: whatever the builder would have written on
  # the command line is what the connection carries, in the same order.
  def test_secluded_arguments_are_the_tail_the_builder_would_have_written
    rsync = Core::Options.new(recursive: true, preserve_times: true,
      omit_link_times: true, size_only: true)
    words = secluded(rsync, :sender, sink: "/d")
    argv = build(rsync: rsync, sink: "/d")

    assert_equal ["ssh", "--", "example.org", "rsync", "--server"], argv.first(5)
    assert_equal words[1..], argv.last(words.size - 1)
  end

  def test_a_run_that_did_not_ask_for_secluded_arguments_keeps_its_paths
    argv = build(rsync: Core::Options.new(recursive: true), sink: "/srv/dest")

    refute_includes argv, "-s"
    assert_equal "/srv/dest", argv.last
  end
end
