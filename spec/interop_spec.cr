require "./spec_helper"
require "file_utils"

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
        Core::Receiver.new(session, options, dest).run
      end

      assert_equal 0, outcome.status, outcome.stderr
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
        Core::Receiver.new(session, options, dest).run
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

  # A real host is not available to CI, so this runs only when the operator
  # names one. It covers exactly the Phase 1b check: push and pull against
  # stock rsync on a remote machine over ssh.
  def test_push_and_pull_over_a_real_ssh
    host = ENV["OPENRSYNC_SSH_HOST"]?
    skip "set OPENRSYNC_SSH_HOST (and optionally OPENRSYNC_SSH_PATH) to run" unless host

    # The host is one an operator named, so ssh must not stop to ask about its
    # key: accept it the first time and fail if it changes later. An identity
    # file can be named for a host that does not fall back to the usual ones,
    # and naming one also turns off the agent's keys: a server with a low
    # MaxAuthTries counts every wrong offer and a working key can arrive too
    # late.
    identity = ENV["OPENRSYNC_SSH_IDENTITY"]?
    config = ["StrictHostKeyChecking=accept-new"]
    config << "IdentitiesOnly=yes" if identity
    ssh = SshOptions.new(
      port: ENV["OPENRSYNC_SSH_PORT"]?.try(&.to_i),
      identity_files: identity ? [identity] : [] of String,
      batch_mode: true,
      config: config)
    base = ENV["OPENRSYNC_SSH_PATH"]? || "/tmp"
    remote = File.join(base, "openrsync-ssh-#{Random::Secure.hex(4)}")
    root = File.join(Dir.tempdir, "openrsync-ssh-#{Random::Secure.hex(4)}")
    source = File.join(root, "source")
    pulled = File.join(root, "pulled")
    options = transfer_options

    begin
      build_fixture(source)
      Dir.mkdir_p(pulled)

      push = OpenRsyncCrystalSsh::Transport.connect(options, :sender,
        host: host, ssh: ssh, sink: remote) do |session|
        Core::Sender.new(session, options, ["#{source}/"]).run
      end
      assert_equal 0, push.status, push.stderr

      pull = OpenRsyncCrystalSsh::Transport.connect(options, :receiver,
        host: host, ssh: ssh, sources: ["#{remote}/"]) do |session|
        Core::Receiver.new(session, options, pulled).run
      end
      assert_equal 0, pull.status, pull.stderr

      assert_equal contents(source), contents(pulled)
    ensure
      FileUtils.rm_rf(root)
      cleanup_remote(ssh, host, remote)
    end
  end

  # The stand-in runs as `/bin/sh -c '<body>' stand-in`, so `$0` is the
  # stand-in's name, `$1` is the host and the rest is the remote command the
  # way a remote login shell would see it.
  private def stand_in(body : String) : SshOptions
    SshOptions.new(program: "/bin/sh", extra_args: ["-c", body, "stand-in"])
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
    Dir.glob("#{prefix}**/*").sort!.each do |path|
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

  private def cleanup_remote(ssh : SshOptions, host : String, path : String) : Nil
    ::Process.run(ssh.program, ssh.argv + [host, "rm", "-rf", path],
      output: ::Process::Redirect::Close, error: ::Process::Redirect::Close)
  rescue
    # Best effort: a host that refuses the cleanup is not a test failure.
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
