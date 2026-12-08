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
  # Every element here except the program lands in our own argv, exec'd
  # without a shell, so an identity path, a `-o` value or an `extra_args` word
  # keeps its exact bytes, spaces included. The remote words after the host
  # are the ones a remote login shell splits, and `ServerArgs` quotes those.
  #
  # The program is the one exception, and it is refused rather than documented
  # away: the core splits the program word on whitespace before
  # `Command.build` splices this argv in its place, so the program has to be
  # exactly one word for that splice to stay exact. See `check_program!`.
  record Options,
    # The ssh program, `ssh` by default. The last path component decides
    # whether the core adds ssh-only words (the `-4`/`-6` family option and
    # the `--` guard), the same test `fargs_is_ssh()` makes upstream, so a
    # wrapper named something else gets neither unless `extra_args` asks.
    #
    # It must be exactly one word: a space in it is rejected, because the core
    # splits this word like an `-e` command and `Command.build` replaces only
    # the first resulting element. A program that lives under a path with a
    # space needs a symlink or a wrapper whose own name has none, or the extra
    # words have to come through `extra_args`.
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
    #
    # A value here is a whole ssh configuration keyword, and some of them name a
    # local program to run: `ProxyCommand=...`, `LocalCommand=...` or a
    # `Match exec` are command execution, not mere reachability knobs. This
    # field is for the caller's own trusted configuration only, so never
    # forward untrusted input into it.
    config : Array(String) = [] of String,

    # Words appended verbatim, for options with no field of their own such as
    # `-C`, `-J` or `-v`. They must be ssh options: they are placed after the
    # fields above and before the host.
    #
    # When the program is ssh itself, every word must be option-shaped or the
    # argument of the option just before it. A stray non-option word would be
    # taken by ssh as the destination host, with the real host sliding into the
    # remote command, so `["bastion"]` or `["--"]` is refused rather than
    # allowed to redirect the connection. A wrapper program is exempt: its
    # option grammar is its own.
    #
    # The same trust rule as `config` applies, and for the same reason: these
    # words reach ssh's own option parser, so an `-o ProxyCommand=...` here runs
    # a local program just as it would through `config`. They are the caller's
    # words, never a place to pass along a value an end user supplied.
    extra_args : Array(String) = [] of String,

    # `-o BatchMode=yes`: fail instead of prompting for a password or a host
    # key. Off by default, because stock rsync leaves ssh's prompting alone;
    # an unattended caller (or a CI job) wants it on.
    batch_mode : Bool = false,

    # `-o ConnectTimeout=N`, in seconds. `nil` and 0 both mean ssh's own
    # default, and both leave the option out entirely: `-o ConnectTimeout=0` is
    # not the absent option to ssh, it means "no timeout at all", which would
    # let a dead peer hang the transfer forever.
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
      # Zero is spelled by saying nothing: ssh reads `-o ConnectTimeout=0` as
      # "wait forever", so the option is omitted instead of passed as a zero.
      if (timeout = connect_timeout) && timeout > 0
        args << "-o" << "ConnectTimeout=#{timeout}"
      end
      config.each { |value| args << "-o" << value }
      args.concat(extra_args)
      args
    end

    # Checks every element before it becomes our argv. A value that is empty
    # would let the next word be read as the option's argument (or as the
    # host), and a control byte has no business in a command line. The program
    # gets its own check because a space there breaks the splice the core's
    # split-then-replace arrangement depends on.
    private def validate! : Nil
      check_program!(program)
      if name = user
        check_value!(name, "ssh user")
      end
      identity_files.each { |file| check_value!(file, "ssh identity file") }
      config.each { |value| check_value!(value, "ssh -o value") }
      check_extra_args!(extra_args)

      if number = port
        unless PORT_RANGE.includes?(number)
          raise ArgumentError.new("ssh port #{number} is outside #{PORT_RANGE}")
        end
      end
      if timeout = connect_timeout
        raise ArgumentError.new("ssh connect timeout #{timeout} is negative") if timeout < 0
      end
    end

    # The program word, which is the only element with a shape rule of its own.
    #
    # The core receives this one string as `ssh_prog` and splits it on spaces
    # and tabs, the way openrsync splits an `-e` command, then `Command.build`
    # replaces the first word with this whole argv. A space would therefore cut
    # the program into two core words and the splice would put the second one
    # where the host belongs: ssh would treat that fragment as its destination
    # and hand the real host to the remote shell as part of the command. There
    # is no quoting that survives the split, so a spaced path is refused here
    # and the caller is pointed at the two shapes that do work.
    private def check_program!(value : String) : Nil
      # The core splits the program word on spaces and tabs. Both are refused
      # here directly and before `check_value!`, so a tab is caught by this
      # whitespace test rather than incidentally by the control-byte check and
      # the one-word invariant holds on its own.
      if value.each_char.any? { |char| char == ' ' || char == '\t' }
        raise ArgumentError.new(
          "ssh program holds whitespace, but it must be exactly one word: #{value.inspect}. " \
          "The core splits the program word like an `-e` command, so the extra words " \
          "would shift the host out of place. Point a symlink or a wrapper whose own " \
          "path has no whitespace at the real program, or pass the words ssh needs " \
          "through extra_args.")
      end

      check_value!(value, "ssh program")
    end

    # A value that follows one of our options. Every value is held to the same
    # shape, the `-o` ones included: a leading dash is refused there too, since
    # a dash-led `-o` value is not a configuration keyword ssh can use and the
    # test is cheap enough not to be worth carving out a case for. For `-i` and
    # `-l` the dash would be read as the next option outright. Only `extra_args`
    # is free to spell options, because that is its stated purpose.
    private def check_value!(value : String, label : String) : Nil
      check_control!(value, label)
      raise ArgumentError.new("#{label} is empty") if value.empty?

      return unless value.starts_with?('-')

      raise ArgumentError.new("#{label} starts with '-', which ssh would read as an option: #{value.inspect}")
    end

    # A word from `extra_args`. A leading dash is the normal case here, since
    # these are ssh options, so only the control-byte and empty-word checks
    # apply. An empty word is fatal rather than merely odd: ssh stops its own
    # option parsing at the first word that is not an option, so an empty word
    # would become the destination host and the real host would slide into the
    # remote command.
    #
    # The words are checked in sequence because a non-option word is only legal
    # as the argument of the option right before it.
    #
    # When the program really is ssh, ssh stops its own option parsing at the
    # first word that is not an option, so a stray word there becomes the
    # destination host and the real host slides into the remote command: the
    # connection would go somewhere the caller did not name. So for ssh every
    # word must be option-shaped or the argument of the option just before it,
    # and a `--` is refused outright, because the core already adds its own
    # `--` guard after these words and a caller's `--` would push that guard
    # into the host's place. A wrapper program is left alone: its option
    # grammar is not ssh's, and only its author knows it.
    private def check_extra_args!(words : Array(String)) : Nil
      strict = ssh_program?
      expecting_argument = false
      words.each do |word|
        check_control!(word, "ssh argument")
        if word.empty?
          raise ArgumentError.new(
            "ssh argument is empty, and ssh would read an empty word as the " \
            "destination host. Drop the empty element from extra_args.")
        end
        next unless strict

        if word.starts_with?("--")
          raise ArgumentError.new(
            "ssh argument #{word.inspect} starts with '--', but ssh has no long " \
            "options and the core already adds the `--` guard that ends option " \
            "parsing. A '--' here would move that guard into the host's place and " \
            "ssh would take the real host as part of the remote command.")
        end

        if word.starts_with?('-') && word != "-"
          expecting_argument = SSH_ARG_OPTIONS.includes?(word)
        else
          unless expecting_argument
            raise ArgumentError.new(
              "ssh argument #{word.inspect} is not an option, and ssh stops its " \
              "option parsing at the first non-option word: it would become the " \
              "destination host and the real host would slide into the remote " \
              "command. Put the value right after the option that takes it, or use " \
              "a wrapper program if these are not ssh's own words.")
          end
          expecting_argument = false
        end
      end

      # An option that takes an argument and left it off would swallow the
      # core's injected `-4`/`-6` or its `--` guard as its argument, corrupting
      # the family flag or the guard instead of failing here.
      if strict && expecting_argument
        raise ArgumentError.new(
          "the last ssh argument is an option that takes a value (#{words.last.inspect}), " \
          "but no value follows it. Add the value right after it in extra_args.")
      end
    end

    # ssh options that take their argument as the next, separate word. A word in
    # `extra_args` that is not option-shaped is allowed only when the word just
    # before it is one of these, which is how a caller passes an option's
    # argument as its own element.
    SSH_ARG_OPTIONS = {
      "-B", "-b", "-c", "-D", "-E", "-e", "-F", "-I", "-i", "-J", "-L",
      "-l", "-m", "-O", "-o", "-p", "-Q", "-R", "-S", "-W", "-w",
    }

    # Whether the program is ssh itself, the same last-path-component test the
    # core's `fargs_is_ssh()` makes. Only then does ssh's own option grammar
    # apply to `extra_args`; a wrapper's words are its own.
    private def ssh_program? : Bool
      File.basename(program) == "ssh"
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
