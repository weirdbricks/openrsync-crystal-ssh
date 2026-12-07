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

  def test_accepts_a_zero_connect_timeout
    assert_equal ["ssh", "-o", "ConnectTimeout=0"], SshOptions.new(connect_timeout: 0).argv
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
