require "openrsync-crystal-core/openrsync_crystal_core"

module OpenRsyncCrystalSsh
  # What one ssh-carried session left behind when it ended.
  record Outcome,
    # ssh's exit status. 0 means both ssh and the remote rsync were happy. A
    # -1 is not a status ssh chose: it is what a wait reports when ssh was
    # killed after `Transport.connect`'s deadline ran out, and also what a
    # death on a signal reads as, because neither is a normal exit.
    status : Int32,

    # What ssh said on stderr, capped at `Transport::STDERR_LIMIT`. These are
    # ssh's and the remote's own words, so treat them as untrusted display and
    # log content: they can carry terminal escape sequences or lines crafted to
    # forge a log entry. The value can also be short at the tail: when a
    # process ssh left behind still holds the stderr pipe, teardown gives up
    # after `Transport::DRAIN_JOIN` and the bytes that had not yet arrived are
    # not kept.
    stderr : String,

    # Bytes ssh wrote past that cap and that were therefore not kept.
    stderr_dropped : Int64 = 0_i64 do
    # Whether the whole session succeeded.
    def ok? : Bool
      status == 0
    end

    # Whether ssh itself failed, rather than the transfer.
    def ssh_failed? : Bool
      status == Transport::SSH_FAILURE
    end
  end

  # A live ssh child carrying an rsync server session: the protocol bytes on
  # its stdout and stdin, ssh's own diagnostics on stderr, and its exit status.
  #
  # The core's `Transport::Child` already spawns an argv, forwards a read
  # deadline and reaps a peer that will not go; this adds what is specific to
  # ssh. Its stderr is drained from the moment the child starts, into a
  # bounded copy and, if asked, out to a live sink: ssh writes there while the
  # protocol is busy with a file, and a pipe nobody reads would eventually stop
  # ssh writing. Its exit status is kept apart from the transfer's, because
  # status 255 means ssh never got a session.
  class Transport < IO
    include OpenRsyncCrystalCore::TimedRead

    # The status ssh exits with when it could not connect, authenticate or run
    # the remote command. The rsync protocol keeps its own codes below this, so
    # a 255 is never a transfer result.
    SSH_FAILURE = 255

    # Bytes of stderr kept for #stderr_text. ssh prints a handful of lines; the
    # cap only stops a `-v` run or a talkative remote shell from growing the
    # buffer without bound. Bytes past it are counted, not stored.
    STDERR_LIMIT = 64 * 1024

    # How long #finish waits for ssh after the writing side is closed. The same
    # bound the core's child uses for teardown, so a wedged peer cannot keep a
    # caller stuck.
    DEFAULT_TIMEOUT = 30.seconds

    # How long #finish waits for the stderr pipe to reach EOF once ssh has
    # exited. A process ssh left behind can hold the write end open, and
    # waiting forever for it would wedge teardown for a diagnostic only.
    DRAIN_JOIN = 1.second

    # The argv ssh was started with.
    getter command : Array(String)

    # The words a `--secluded-args` run has to write on the connection before
    # anything else, or nil when this run did not ask for it. They are the
    # command line's tail -- the value options, the full stop and the paths --
    # as the core built it (`Command.protected_arguments`), and they travel to
    # the peer raw, ended by an empty word. `Transport.connect` writes them
    # itself; a caller that drives the handshake with `Transport.open` passes
    # them to `Handshake.client(arguments:)` before its first write.
    getter protected_arguments : Array(String)?

    # Whether this run really asks for a chunked file list, which is the answer
    # both the remote command line and the session are built from
    # (`Command.asks_inc_recurse?`): false when the caller asked for nothing,
    # and false when the options cannot carry one either. A caller that builds
    # its own session after `Transport.open` passes this as
    # `Session#inc_recurse_requested`, or the session and the peer disagree
    # about whether the list arrives in chunks.
    getter? inc_recurse : Bool

    @child : OpenRsyncCrystalCore::Transport::Child
    @capture : Capture
    @drained : Channel(Nil)
    @status : Int32?
    @closed : Bool
    @drain_joined : Bool

    # Starts ssh on *command*, the argv `Command.build` produced.
    #
    # `stderr_sink` receives every stderr byte as it arrives, for a caller
    # that wants to show ssh's warnings while the transfer runs; the bounded
    # copy is kept either way. What the sink gets is ssh's and the remote's own
    # stderr, which is untrusted display and log content (it can carry terminal
    # escape sequences or lines crafted to forge a log entry), so a caller that
    # shows or records it is responsible for sanitising it. A failure in the
    # sink is deliberately ignored rather than propagated: the drain has to
    # keep taking bytes or a chatty child would fill its stderr pipe and stop
    # writing the protocol, so a sink that raises is disabled after its first
    # failure and the bytes still go into the bounded copy. A slow sink
    # therefore throttles ssh, exactly as a slow reader of the pipe would.
    #
    # There is no finalizer. A caller that starts a transport with `new` or
    # with `Transport.open` must call #close on every path, a raised exception
    # included, or the ssh child is left unreaped; `Transport.connect` already
    # guarantees this for the callers that use it.
    def initialize(@command : Array(String), *,
                   stderr_limit : Int32 = STDERR_LIMIT,
                   stderr_sink : IO? = nil,
                   @protected_arguments : Array(String)? = nil,
                   @inc_recurse : Bool = false)
      # Built, and so validated, before anything is spawned: a negative
      # `stderr_limit` has to raise ArgumentError with no child to clean up.
      @capture = Capture.new(stderr_limit, stderr_sink)
      @child = OpenRsyncCrystalCore::Transport::Child.new(@command)
      @drained = Channel(Nil).new(1)
      @status = nil
      @closed = false
      @drain_joined = false
      spawn { drain }
    end

    # Builds the command line for this mode and host and starts ssh. Nothing is
    # sent yet: the caller drives the protocol over the returned stream.
    #
    # *protect_args* is the one half of a `--secluded-args` run that the argv
    # cannot carry: the words it took off the command line have to be written
    # on the stream before the version banner, so what they are is reported
    # back on the transport (`#protected_arguments`) for a caller that drives
    # the handshake itself.
    #
    # *inc_recurse* asks for a chunked file list, and what that really came to
    # is reported back the same way (`#inc_recurse?`) for the session such a
    # caller builds.
    #
    # Every decision that can be refused is taken before ssh starts, so a
    # request this transport cannot honour leaves no child to reap: a protocol
    # that cannot carry a chunked list is an ArgumentError here, not a transfer
    # that quietly ran without it.
    def self.open(rsync : OpenRsyncCrystalCore::Options,
                  mode : Symbol,
                  *,
                  host : String,
                  ssh : Options = Options.new,
                  sources : Array(String) = [] of String,
                  sink : String? = nil,
                  verbose : Int32 = 0,
                  stderr_sink : IO? = nil,
                  protocol : Int32 = OpenRsyncCrystalCore::Session::DEFAULT_PROTOCOL,
                  inc_recurse : Bool = false,
                  protect_args : Bool = false) : Transport
      asked = Command.asks_inc_recurse?(rsync, protocol, mode, inc_recurse)
      command = Command.build(rsync, mode, host: host, ssh: ssh,
        sources: sources, sink: sink, verbose: verbose, protocol: protocol,
        inc_recurse: asked, protect_args: protect_args)
      arguments = protected_args(rsync, mode, sources, sink, protect_args)
      new(command, stderr_sink: stderr_sink, protected_arguments: arguments,
        inc_recurse: asked)
    end

    # The secluded-argument words this run owes its peer, or nil when the run
    # did not ask for them. Built before ssh starts, so a `--secluded-args` run
    # can never reach the spawn without the list it will have to write.
    private def self.protected_args(rsync : OpenRsyncCrystalCore::Options,
                                    mode : Symbol,
                                    sources : Array(String),
                                    sink : String?,
                                    protect_args : Bool) : Array(String)?
      return unless protect_args

      Command.protected_arguments(rsync, mode, sources: sources, sink: sink)
    end

    # Builds the command line, starts ssh, runs the client half of the opening
    # exchange and yields the core session to the block. Afterwards the writing
    # side is closed, ssh is reaped and its status is reported; the stream is
    # closed whether the block returned or raised.
    #
    # `timeout` bounds the handshake and the teardown: a peer that connects but
    # never answers the opening exchange, or one that will not go when its
    # writing side closes, cannot hold the call past this span. It is not a
    # deadline on the block itself, because the transfer can legitimately run
    # for as long as it has data to move; a caller that wants one sets
    # `session.wire.timeout` itself inside the block. A stream failure raised
    # anywhere, during the handshake or in the block, is turned into the
    # library's own error for a dead ssh (`ConnectionFailure` or
    # `RemoteFailure`) rather than surfacing as a bare end of stream.
    # `protocol` is the version this side announces and therefore the ceiling
    # the handshake negotiates under; the default is the core's own.
    #
    # `on_transport` receives the transport as soon as ssh is running, before
    # the handshake, so a caller can stop a connect that has not reached the
    # block yet: `#terminate` on that transport kills ssh, the handshake then
    # fails with the stream error it sees, and `connect` closes and reaps the
    # child as it does on every path. The caller's own signal handling decides
    # what to do with that error; nothing here turns it into a success.
    #
    # *inc_recurse* asks for a chunked file list and *protect_args* for
    # `--secluded-args`, and both are forwarded to the command line *and* to the
    # session or the stream, because a request either one only half honours is
    # worse than no request: see `Transport.open` for what each reports back.
    # A checksum named with `--checksum-choice` needs no parameter of its own --
    # it is a field of the options record, which is also what the peer's command
    # line is built from -- but it is forwarded to the session here so both ends
    # skip the name lists together.
    def self.connect(rsync : OpenRsyncCrystalCore::Options,
                     mode : Symbol,
                     *,
                     host : String,
                     ssh : Options = Options.new,
                     sources : Array(String) = [] of String,
                     sink : String? = nil,
                     verbose : Int32 = 0,
                     timeout : Time::Span = DEFAULT_TIMEOUT,
                     stderr_sink : IO? = nil,
                     protocol : Int32 = OpenRsyncCrystalCore::Session::DEFAULT_PROTOCOL,
                     inc_recurse : Bool = false,
                     protect_args : Bool = false,
                     on_transport : Proc(Transport, Nil)? = nil,
                     &) : Outcome
      transport = open(rsync, mode, host: host, ssh: ssh, sources: sources,
        sink: sink, verbose: verbose, stderr_sink: stderr_sink,
        protocol: protocol, inc_recurse: inc_recurse, protect_args: protect_args)
      begin
        on_transport.try(&.call(transport))

        # Every method the session has to know before it reads a byte comes from
        # the same record the peer's command line was built from. A chunked file
        # list is one decision with two halves, so it is read back off the
        # transport rather than being asked a second time, and a checksum named
        # with `--checksum-choice` travels on the peer's command line instead of
        # through the name lists, which only works if this side knows not to
        # read a list it will never be sent. `--remove-source-files` makes a
        # receiving side report per file, so its session frames what it writes
        # as well (`generator_messages`); the same option is on the peer's
        # command line. A sending side reports nothing, and below protocol 30 its
        # peer reads it unframed.
        # `--write-batch` records this side's stream, so its session is built to
        # be recorded (`recording`): the methods a replay can read are pinned.
        session = OpenRsyncCrystalCore::Session.new(
          OpenRsyncCrystalCore::Wire.new(transport), local_version: protocol,
          wants_compression: rsync.compress,
          compression_choice: rsync.compress_choice,
          compression_level_request: rsync.compress_level,
          compression_workers: rsync.compress_workers,
          inc_recurse_requested: transport.inc_recurse?,
          checksum_choice: rsync.checksum_choice,
          generator_messages: mode == :receiver && rsync.removes_sources?,
          recording: rsync.recording?)
        begin
          negotiate(transport, session, timeout)
          # Only a stream failure is the transport's to explain, so only that is
          # classified against ssh's death; anything else the block raises is
          # the caller's own failure and must reach them untouched. The core's
          # `StreamError` is the wire's name for a stream failure -- a read
          # deadline the caller set or a stream that broke under the reader --
          # so it is classified here too, while the protocol, filter and file
          # errors the block's own work raises are not. The `ensure` below still
          # closes the child on that path.
          begin
            yield session
          rescue ex : IO::Error | OpenRsyncCrystalCore::StreamError
            raise died(transport, timeout, ex)
          end
          # Closing the writing side flushes any buffered request bytes into
          # ssh's stdin, and that flush fails when the peer is already gone. A
          # clean exit means the bytes it needed were already read, so a broken
          # flush is dropped and the Outcome stands; otherwise the failure is
          # classified against ssh's death like any other stream failure
          # instead of escaping as a raw IO::Error with no Outcome.
          close_error : IO::Error? = nil
          begin
            transport.close_write
          rescue ex : IO::Error
            close_error = ex
          end
          code = transport.finish(timeout)
          if failure = close_error
            raise died(transport, timeout, failure) unless code == 0
          end
          Outcome.new(code, transport.stderr_text, transport.stderr_dropped)
        ensure
          # The zstd codec spans the whole transfer, so the session is what
          # releases it.
          session.close
        end
      ensure
        transport.close
      end
    end

    # The opening exchange, with ssh's own failure turned into one error. A
    # stream that dies before the version byte arrives is a dead ssh far more
    # often than it is a dead rsync, and ssh's reason is on its stderr, not on
    # the stream, so the two are joined here instead of surfacing as a bare
    # end of file. Either end of the exchange can find the child gone: the
    # first write fails when ssh never started at all, the read when it exited
    # before answering.
    #
    # The read deadline is applied for the duration of the exchange only, so a
    # remote that connects but never writes its version and seed cannot block
    # the caller for ever; it is cleared once the exchange succeeds so the
    # block that follows runs without the caller's handshake budget hanging
    # over a long transfer.
    private def self.negotiate(transport : Transport,
                               session : OpenRsyncCrystalCore::Session,
                               timeout : Time::Span) : Nil
      session.wire.timeout = timeout
      begin
        # A `--secluded-args` run writes its word list before the version
        # banner, which is where a stock rsync 3.5.0 client puts it: a peer
        # told `-s` reads its arguments first and its version second. Nil for a
        # run that did not ask for it, and then nothing is written at all.
        OpenRsyncCrystalCore::Handshake.client(session,
          arguments: transport.protected_arguments)
      ensure
        session.wire.timeout = nil
      end
    rescue ex : IO::Error
      raise died(transport, timeout, ex)
    rescue ex : OpenRsyncCrystalCore::Error
      # While the handshake is still reading raw bytes the wire turns a stream
      # deadline into its own timeout error, so a peer that connects but never
      # answers arrives here as a core error rather than an IO::TimeoutError.
      # That is the transport's own hang, not the peer's answer. A protocol
      # error, by contrast, is what the peer said, so it is left to propagate.
      raise ex if ex.is_a?(OpenRsyncCrystalCore::ProtocolError)

      raise died(transport, timeout, ex)
    end

    # Collects a dead ssh and decides what the caller sees: a
    # `ConnectionFailure` naming ssh's reason when ssh itself died -- either
    # with its own failure status or from a signal -- a `RemoteFailure` when
    # ssh lived long enough to run the command but the peer exited with some
    # other status, or the original failure when it is not ssh that died.
    #
    # Closing the writing side can itself raise when a buffered write reaches a
    # peer that is already gone; that failure is dropped rather than allowed to
    # mask the one that got us here.
    private def self.died(transport : Transport,
                          timeout : Time::Span,
                          failure : Exception) : Exception
      begin
        transport.close_write
      rescue IO::Error
        # The peer is gone; there is nothing left to flush and its reason is
        # already in hand.
      end
      status = transport.finish(timeout)
      stderr = transport.stderr_text
      # A stream deadline the caller set is the real cause whenever it fired,
      # including when the peer then exits nonzero (the usual rsync failure
      # shape) or dies on a signal during teardown; naming the peer's status or
      # signal would bury the timeout, so the timeout wins. The deadline can
      # arrive bare, from a raw read or a flush, or wrapped in the core's
      # `StreamError` by the wire's reader, which keeps it as the cause.
      return failure if failure.is_a?(IO::TimeoutError)
      return failure if failure.is_a?(OpenRsyncCrystalCore::StreamError) &&
                        failure.cause.is_a?(IO::TimeoutError)

      reason = stderr.strip
      suffix = reason.empty? ? "" : ": #{reason}"
      # A status of -1 is a wait that killed a still-live ssh after the
      # deadline, or a death on a signal: not an answer the peer gave. A
      # signal death is still a dead ssh, so it is named with its reason
      # rather than surfacing as the bare end of stream the library exists to
      # avoid; a peer we killed at our own deadline is best described by the
      # failure that got us there. Exit 0 with a stream failure is a protocol
      # error, not the transport's to explain either.
      if status <= 0
        if transport.signaled?
          return ConnectionFailure.new("ssh was killed by a signal#{suffix}",
            status, stderr, cause: failure)
        end

        return failure
      end

      return ConnectionFailure.new("ssh failed with status #{status}#{suffix}",
        status, stderr, cause: failure) if status == SSH_FAILURE

      RemoteFailure.new("remote command failed with status #{status}#{suffix}",
        status, stderr, cause: failure)
    end

    def read(slice : Bytes) : Int32
      @child.read(slice)
    end

    def write(slice : Bytes) : Nil
      @child.write(slice)
    end

    # Forwards a read deadline to the pipe ssh's stdout comes from, so
    # `Wire#timeout` reaches the child as it reaches a bare descriptor.
    def read_timeout=(value : Time::Span?) : Time::Span?
      @child.read_timeout = value
    end

    def flush : Nil
      @child.flush
    end

    # Closes ssh's stdin, which is how the peer learns the request is complete.
    def close_write : Nil
      @child.close_write
    end

    # Whether #close has run.
    def closed? : Bool
      @closed
    end

    # ssh's process id.
    def pid : Int64
      @child.pid
    end

    # What ssh said on stderr so far, capped at the limit this transport was
    # built with. The bytes are ssh's and the remote's own words, so they are
    # untrusted display and log content (terminal escape sequences, lines
    # crafted to forge a log entry) and a caller that shows or records them is
    # responsible for sanitising them.
    #
    # The capture is filled by the drain fiber and read here with no lock: it
    # is safe on the default single-thread scheduler, where this read can only
    # land between the drain's steps, but not across threads. Moving the
    # transport between threads needs external synchronisation.
    def stderr_text : String
      @capture.to_s
    end

    # Bytes ssh wrote past that cap, and which were not kept. Read without a
    # lock like #stderr_text: safe on the default scheduler, not across
    # threads.
    def stderr_dropped : Int64
      @capture.dropped
    end

    # ssh's exit status, once a wait, a finish or a close has seen it. A -1 is
    # not a status ssh chose: it is what a wait reports when ssh was killed
    # after the deadline ran out, and also what a death on a signal reads as,
    # since neither is a normal exit. #signaled? tells the two apart, and
    # `Transport.connect` turns a signal death into a `ConnectionFailure`
    # rather than reporting it as -1.
    def status : Int32?
      @status
    end

    # Whether ssh itself failed. False until the status is known, so a caller
    # asks it after #finish or #close.
    def connection_failure? : Bool
      @status == SSH_FAILURE
    end

    # Whether ssh was killed by a signal rather than exiting on its own, as
    # opposed to being killed by this transport after its own deadline. False
    # until the child's death has been seen, so a caller asks it after #finish
    # or #close.
    def signaled? : Bool
      @child.signaled?
    end

    # Waits for ssh to exit and returns its status. A peer an earlier wait or
    # close already collected does not wait again.
    def wait : Int32
      if seen = @status
        return seen
      end

      @status = @child.wait
    end

    # Waits with a deadline, then kills ssh and reports -1.
    def wait(timeout : Time::Span) : Int32
      if seen = @status
        return seen
      end

      @status = @child.wait(timeout)
    end

    # Waits for ssh to exit, then for its stderr to reach EOF, and returns the
    # exit status. Call it after #close_write: ssh exits when its stdin closes.
    def finish(timeout : Time::Span = DEFAULT_TIMEOUT) : Int32
      code = wait(timeout)
      join_drain
      code
    end

    # Closes the pipes, reaps ssh and stops the stderr drain. Idempotent. The
    # reaped code is remembered, so #status and #connection_failure? still see
    # a child this closed rather than returning nil and false.
    def close : Nil
      return if @closed

      @closed = true
      @child.close
      # A wait before close may already have the code; close's own reap fills
      # it in otherwise.
      @status ||= @child.exit_code
      join_drain
    end

    # Terminates ssh without waiting for it.
    def terminate : Nil
      @child.terminate
    end

    # Feeds ssh's stderr into the capture until the pipe ends. Closing the pipe
    # during teardown ends it with an error, which is not a failure: what
    # arrived has already been captured.
    private def drain : Nil
      IO.copy(@child.stderr, @capture)
    rescue IO::Error
      # The pipe was closed under us during teardown.
    ensure
      @drained.send(nil)
    end

    # Waits for the drain to end, bounded by #DRAIN_JOIN. Runs once: a later
    # close after a finish has nothing left to join.
    private def join_drain : Nil
      return if @drain_joined

      @drain_joined = true
      select
      when @drained.receive?
        # ssh's stderr reached EOF.
      when timeout(DRAIN_JOIN)
        # Something ssh left behind still holds the pipe; give up on it.
      end
    end

    # Collects ssh's stderr into a bounded copy and, when a sink was given,
    # forwards each piece as it arrives so a terminal can show ssh's warnings
    # while the transfer runs. Write-only: it is the far end of an `IO.copy`.
    #
    # It is written by the transport's single drain fiber and read only from
    # the transport's own methods, so it is not synchronised: that is safe on
    # the default single-thread scheduler, but not across threads.
    class Capture < IO
      getter limit : Int32
      getter dropped : Int64

      @buffer : IO::Memory
      @sink : IO?

      def initialize(@limit : Int32, @sink : IO? = nil)
        raise ArgumentError.new("stderr limit must not be negative") if @limit < 0

        @buffer = IO::Memory.new
        @dropped = 0_i64
      end

      def write(slice : Bytes) : Nil
        keep = Math.min(@limit - @buffer.size, slice.size)
        @buffer.write(slice[0, keep]) if keep > 0
        @dropped += slice.size - keep
        write_sink(slice)
      end

      # Forwards a piece to the live sink, or drops the sink on its first
      # failure. A sink that raises (a full disk, a closed terminal) must not
      # stop the drain: if it did, ssh's stderr pipe would fill and ssh would
      # block writing it while the protocol is still running. The bytes are
      # still captured in the bounded buffer and counted as dropped past it, so
      # only the live mirror is lost.
      private def write_sink(slice : Bytes) : Nil
        sink = @sink
        return if sink.nil?

        sink.write(slice)
        sink.flush
      rescue
        # Any failure, not just a broken pipe: the sink is only a mirror of
        # diagnostics, and none of its failures are worth wedging the drain
        # for or surfacing through the spawned fiber.
        @sink = nil
      end

      def read(slice : Bytes) : Int32
        raise IO::Error.new("ssh stderr capture is write-only")
      end

      def to_s(io : IO) : Nil
        # The peer's stderr is untrusted bytes: the limit can cut the last
        # multi-byte character in half, and a non-rsync peer can write invalid
        # UTF-8 anywhere (including overlong forms, surrogates and code points
        # past U+10FFFF). Let the stdlib's UTF-8 tables scrub every invalid
        # byte, so the String handed to a caller (a JSON log, say) is always
        # valid UTF-8.
        io << String.new(@buffer.to_slice, "UTF-8", invalid: :skip)
      end
    end
  end
end
