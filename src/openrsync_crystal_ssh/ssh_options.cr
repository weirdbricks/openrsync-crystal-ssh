module OpenRsyncCrystalSsh
  # How the ssh process itself is invoked, as opposed to what the remote rsync
  # server is told to do.
  #
  # The remote command line belongs to the core's `ServerArgs` builder, which
  # reproduces openrsync `fargs_cmdline()`: the ssh words, the host, the remote
  # program, `--server`, then the shared flags and paths. This record only
  # decides the ssh words that go in front of the host, so the two concerns
  # stay apart: the core says what the peer runs, this says how to reach it.
  #
  # Every element here lands in our own argv, exec'd without a shell, so it
  # keeps its exact bytes, spaces included. The remote words after the host
  # are the ones a remote login shell splits, and `ServerArgs` quotes those.
  record Options,
    # The ssh program, `ssh` by default. The last path component decides
    # whether the core adds ssh-only words (the `-4`/`-6` family option and
    # the `--` guard), the same test `fargs_is_ssh()` makes upstream, so a
    # wrapper named something else gets neither unless `extra_args` asks.
    program : String = "ssh",

    # `-p`: the remote port. rsync has no port option of its own in
    # remote-shell mode, so this is where one goes.
    port : Int32? = nil,

    # `-l`: the remote user name. Pass a `user@host` host instead if that is
    # how the site names its account; both reach ssh.
    user : String? = nil,

    # `-i`: identity files, in the order given.
    identity_files : Array(String) = [] of String,

    # `-o` values, each passed as one ssh option (`BatchMode=yes`,
    # `StrictHostKeyChecking=accept-new`, `ProxyJump=bastion`, and so on).
    config : Array(String) = [] of String,

    # Words appended verbatim, for options with no field of their own such as
    # `-C`, `-J` or `-v`. They must be ssh options: they are placed after the
    # fields above and before the host.
    extra_args : Array(String) = [] of String,

    # `-o BatchMode=yes`: fail instead of prompting for a password or a host
    # key. Off by default, because stock rsync leaves ssh's prompting alone;
    # an unattended caller (or a CI job) wants it on.
    batch_mode : Bool = false,

    # `-o ConnectTimeout=N`, in seconds. 0 means ssh's own default.
    connect_timeout : Int32? = nil do
    # The smallest and largest port ssh accepts.
    PORT_RANGE = 1..65_535

    # The ssh words, in front of the host: the program, its options in a
    # fixed order (port, user, identities, batch mode, connect timeout,
    # `-o` values, then the verbatim words).
    def argv : Array(String)
      validate!

      args = [program]
      if number = port
        args << "-p" << number.to_s
      end
      if name = user
        args << "-l" << name
      end
      identity_files.each { |file| args << "-i" << file }
      args << "-o" << "BatchMode=yes" if batch_mode
      if timeout = connect_timeout
        args << "-o" << "ConnectTimeout=#{timeout}"
      end
      config.each { |value| args << "-o" << value }
      args.concat(extra_args)
      args
    end

    # Checks every element before it becomes our argv. A value that is empty
    # would let the next word be read as the option's argument (or as the
    # host), and a control byte has no business in a command line.
    private def validate! : Nil
      check_value!(program, "ssh program")
      if name = user
        check_value!(name, "ssh user")
      end
      identity_files.each { |file| check_value!(file, "ssh identity file") }
      config.each { |value| check_value!(value, "ssh -o value") }
      extra_args.each { |word| check_control!(word, "ssh argument") }

      if number = port
        unless PORT_RANGE.includes?(number)
          raise ArgumentError.new("ssh port #{number} is outside #{PORT_RANGE}")
        end
      end
      if timeout = connect_timeout
        raise ArgumentError.new("ssh connect timeout #{timeout} is negative") if timeout < 0
      end
    end

    # A value that follows one of our options. A leading dash is left alone
    # where it is harmless (an `-o` value, say), but the program itself is
    # argv[0] and must not look like an option.
    private def check_value!(value : String, label : String) : Nil
      check_control!(value, label)
      raise ArgumentError.new("#{label} is empty") if value.empty?

      return unless value.starts_with?('-')

      raise ArgumentError.new("#{label} starts with '-', which ssh would read as an option: #{value.inspect}")
    end

    # The one check every element gets: no NUL, no other control byte.
    private def check_control!(value : String, label : String) : Nil
      value.to_slice.each_with_index do |byte, index|
        next unless byte < 0x20 || byte == 0x7f

        code = byte.to_s(16).rjust(2, '0')
        raise ArgumentError.new("#{label} holds a control byte (0x#{code}) at offset #{index}: #{value.inspect}")
      end
    end
  end
end
