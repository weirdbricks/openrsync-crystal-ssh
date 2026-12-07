require "openrsync-crystal-core/openrsync_crystal_core"

module OpenRsyncCrystalSsh
  # What one ssh-carried session left behind when it ended.
  record Outcome,
    # ssh's exit status. 0 means both ssh and the remote rsync were happy.
    status : Int32,

    # What ssh said on stderr, capped at `Transport::STDERR_LIMIT`.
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

    @child : OpenRsyncCrystalCore::Transport::Child
    @capture : Capture
    @drained : Channel(Nil)
    @status : Int32?
    @closed : Bool
    @drain_joined : Bool

    # Starts ssh on *command*, the argv `Command.build` produced. `stderr_sink`
    # receives every stderr byte as it arrives, for a caller that wants to show
    # ssh's warnings while the transfer runs; the bounded copy is kept either
    # way.
    def initialize(@command : Array(String), *,
                   stderr_limit : Int32 = STDERR_LIMIT,
                   stderr_sink : IO? = nil)
      @child = OpenRsyncCrystalCore::Transport::Child.new(@command)
      @capture = Capture.new(stderr_limit, stderr_sink)
      @drained = Channel(Nil).new(1)
      @status = nil
      @closed = false
      @drain_joined = false
      spawn { drain }
    end

    # Builds the command line for this mode and host and starts ssh. Nothing is
    # sent yet: the caller drives the protocol over the returned stream.
    def self.open(rsync : OpenRsyncCrystalCore::Options,
                  mode : Symbol,
                  *,
                  host : String,
                  ssh : Options = Options.new,
                  sources : Array(String) = [] of String,
                  sink : String? = nil,
                  verbose : Int32 = 0,
                  stderr_sink : IO? = nil) : Transport
      new(Command.build(rsync, mode, host: host, ssh: ssh,
        sources: sources, sink: sink, verbose: verbose),
        stderr_sink: stderr_sink)
    end

    # Builds the command line, starts ssh, runs the client half of the opening
    # exchange and yields the core session to the block. Afterwards the writing
    # side is closed, ssh is reaped and its status is reported; the stream is
    # closed whether the block returned or raised.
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
                     &) : Outcome
      transport = open(rsync, mode, host: host, ssh: ssh, sources: sources,
        sink: sink, verbose: verbose, stderr_sink: stderr_sink)
      begin
        session = OpenRsyncCrystalCore::Session.new(OpenRsyncCrystalCore::Wire.new(transport))
        negotiate(transport, session, timeout)
        yield session
        transport.close_write
        transport.finish(timeout)
        Outcome.new(transport.status || -1, transport.stderr_text, transport.stderr_dropped)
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
    private def self.negotiate(transport : Transport,
                               session : OpenRsyncCrystalCore::Session,
                               timeout : Time::Span) : Nil
      OpenRsyncCrystalCore::Handshake.client(session)
    rescue ex : IO::Error
      raise died(transport, timeout, ex)
    end

    # Collects a dead ssh and decides what the caller sees: a
    # `ConnectionFailure` naming ssh's reason, or the original failure when it
    # is not ssh that died.
    private def self.died(transport : Transport,
                          timeout : Time::Span,
                          failure : IO::Error) : Exception
      transport.close_write
      status = transport.finish(timeout)
      stderr = transport.stderr_text
      return failure unless status == SSH_FAILURE

      ConnectionFailure.new("ssh failed with status #{status}: #{stderr.strip}", status, stderr)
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
    # built with.
    def stderr_text : String
      @capture.to_s
    end

    # Bytes ssh wrote past that cap, and which were not kept.
    def stderr_dropped : Int64
      @capture.dropped
    end

    # ssh's exit status, once a wait or a finish has seen it.
    def status : Int32?
      @status
    end

    # Whether ssh itself failed. False until the status is known, so a caller
    # asks it after #finish.
    def connection_failure? : Bool
      @status == SSH_FAILURE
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

    # Closes the pipes, reaps ssh and stops the stderr drain. Idempotent.
    def close : Nil
      return if @closed

      @closed = true
      @child.close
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
        if sink = @sink
          sink.write(slice)
          sink.flush
        end
      end

      def read(slice : Bytes) : Int32
        raise IO::Error.new("ssh stderr capture is write-only")
      end

      def to_s(io : IO) : Nil
        @buffer.to_s(io)
      end
    end
  end
end
