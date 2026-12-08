require "./spec_helper"

class SshOptionsTest < Minitest::Test
  def test_defaults_to_plain_ssh
    assert_equal ["ssh"], SshOptions.new.argv
  end

  def test_spells_every_option_in_a_fixed_order
    options = SshOptions.new(
      program: "/usr/bin/ssh",
      port: 2222,
      user: "deploy",
      identity_files: ["/keys/id_ed25519", "/keys/id with space"],
      batch_mode: true,
      connect_timeout: 7,
      config: ["StrictHostKeyChecking=accept-new"],
      extra_args: ["-C"])

    assert_equal [
      "/usr/bin/ssh",
      "-p", "2222",
      "-l", "deploy",
      "-i", "/keys/id_ed25519",
      "-i", "/keys/id with space",
      "-o", "BatchMode=yes",
      "-o", "ConnectTimeout=7",
      "-o", "StrictHostKeyChecking=accept-new",
      "-C",
    ], options.argv
  end

  # A path with a space is one argv element here because ssh is exec'd, not
  # handed to a shell; only the remote words after the host are joined.
  def test_keeps_a_space_inside_an_identity_path
    options = SshOptions.new(identity_files: ["/keys/id with space"])

    assert_equal ["ssh", "-i", "/keys/id with space"], options.argv
  end

  def test_leaves_batch_mode_off_unless_asked
    refute SshOptions.new.argv.includes?("BatchMode=yes")
  end

  # Zero is not the absent option to ssh: `-o ConnectTimeout=0` means "wait
  # forever", so the field's "0 is ssh's own default" promise is kept by
  # leaving the option out rather than by spelling it with a zero.
  def test_a_zero_connect_timeout_omits_the_option
    assert_equal ["ssh"], SshOptions.new(connect_timeout: 0).argv
    refute SshOptions.new(connect_timeout: 0).argv.any?(&.includes?("ConnectTimeout"))
  end

  def test_rejects_a_port_outside_the_range
    assert_raises(ArgumentError) { SshOptions.new(port: 0).argv }
    assert_raises(ArgumentError) { SshOptions.new(port: 65_536).argv }
  end

  def test_rejects_a_negative_connect_timeout
    assert_raises(ArgumentError) { SshOptions.new(connect_timeout: -1).argv }
  end

  def test_rejects_an_empty_or_option_shaped_program
    assert_raises(ArgumentError) { SshOptions.new(program: "").argv }
    assert_raises(ArgumentError) { SshOptions.new(program: "-ssh").argv }
  end

  # The core splits the program word on whitespace and the splice replaces only
  # the first result, so a space would move the host out of place rather than
  # survive as one path. It is refused here instead of being handed on.
  def test_rejects_a_program_with_a_space
    error = assert_raises(ArgumentError) do
      SshOptions.new(program: "/opt/my tools/ssh").argv
    end

    assert_includes error.message.to_s, "extra_args"
  end

  # The core splits the program word on spaces and tabs, so a tab shifts the
  # host just as a space does and must be refused on its own, not only because
  # the control-byte check happens to catch it.
  def test_rejects_a_program_with_a_tab
    assert_raises(ArgumentError) { SshOptions.new(program: "/opt/my\ttools/ssh").argv }
  end

  # When the program is ssh, a word that is not an option becomes the
  # destination host and the real host slides into the remote command: the
  # connection goes somewhere the caller did not name.
  def test_rejects_a_non_option_extra_args_word_for_ssh
    assert_raises(ArgumentError) { SshOptions.new(extra_args: ["bastion"]).argv }
    assert_raises(ArgumentError) { SshOptions.new(extra_args: ["-C", "bastion"]).argv }
    assert_raises(ArgumentError) { SshOptions.new(extra_args: ["--"]).argv }
  end

  # An option's argument is legal as the word right after that option, and a
  # wrapper program's words are not ssh's to judge.
  def test_allows_an_option_argument_and_a_wrapper_word
    assert_equal ["ssh", "-J", "bastion"], SshOptions.new(extra_args: ["-J", "bastion"]).argv
    assert_equal ["/opt/wrap/myssh", "subcommand"],
      SshOptions.new(program: "/opt/wrap/myssh", extra_args: ["subcommand"]).argv
  end

  # A value-taking option at the end has no value, so it would swallow the
  # core's injected `-4`/`-6` or `--` guard as its argument.
  def test_rejects_a_dangling_value_option
    assert_raises(ArgumentError) { SshOptions.new(extra_args: ["-J"]).argv }
    assert_raises(ArgumentError) { SshOptions.new(extra_args: ["-C", "-o"]).argv }
  end

  # An empty word is not an option, and ssh stops its own option parsing at the
  # first non-option word: it would become the destination host.
  def test_rejects_an_empty_extra_args_word
    assert_raises(ArgumentError) { SshOptions.new(extra_args: [""]).argv }
    assert_raises(ArgumentError) { SshOptions.new(extra_args: ["-C", ""]).argv }
  end

  def test_rejects_an_empty_value_that_would_eat_the_next_word
    assert_raises(ArgumentError) { SshOptions.new(user: "").argv }
    assert_raises(ArgumentError) { SshOptions.new(identity_files: [""]).argv }
    assert_raises(ArgumentError) { SshOptions.new(config: [""]).argv }
  end

  def test_rejects_a_control_byte_anywhere
    assert_raises(ArgumentError) { SshOptions.new(user: "de\nploy").argv }
    assert_raises(ArgumentError) { SshOptions.new(identity_files: ["/keys/\tid"]).argv }
    assert_raises(ArgumentError) { SshOptions.new(config: ["ProxyCommand=foo\u0000"]).argv }
    assert_raises(ArgumentError) { SshOptions.new(extra_args: ["-o\u007f"]).argv }
  end

  # `extra_args` are ssh options, so a leading dash is normal there even
  # though it is refused for the program and for option values.
  def test_allows_option_shaped_extra_args
    assert_equal ["ssh", "-o", "Compression=no"], SshOptions.new(extra_args: ["-o", "Compression=no"]).argv
  end
end
