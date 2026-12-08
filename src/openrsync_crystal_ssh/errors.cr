require "openrsync-crystal-core/openrsync_crystal_core"

module OpenRsyncCrystalSsh
  # Raised when ssh itself failed, so no rsync session ever started.
  #
  # ssh exits 255 when it could not resolve or reach the host, could not
  # authenticate, or the remote login shell refused the command. That is not a
  # transfer failing; it is the transport failing, and the two deserve
  # different words. The base class is the core's, so a caller can still rescue
  # the whole stack with one clause.
  class ConnectionFailure < OpenRsyncCrystalCore::Error
    # The status ssh exited with. Always ssh's own failure code.
    getter status : Int32

    # What ssh said on stderr, which is where the reason is: "Permission
    # denied (publickey)", "Could not resolve hostname", and so on. These are
    # ssh's own words, so treat them as untrusted display and log content:
    # they can carry terminal escape sequences or lines crafted to forge a log
    # entry.
    getter stderr : String

    def initialize(message : String, @status : Int32, @stderr : String,
                   cause : Exception? = nil)
      super(message, cause: cause)
    end
  end

  # Raised when ssh ran the remote command but the peer exited with a status
  # that is not ssh's own failure code.
  #
  # ssh exits with whatever the remote command exited with once a session is
  # up, so a status here means the remote side ran and then failed: a missing
  # `rsync` on the remote `PATH` (the login shell exits 127 after "command not
  # found"), a remote rsync that rejected the request, or a remote that chose
  # to fail for its own reason. Unlike `ConnectionFailure` this is not always
  # ssh's fault, so it is a separate class the caller can tell apart; the base
  # class is still the core's, so one rescue still catches the whole stack.
  #
  # ssh passes a remote command's exit code through verbatim, so a remote that
  # exits 255 is indistinguishable from ssh's own failure at this boundary and
  # is reported as `ConnectionFailure` instead. The split is best-effort: 255
  # is assumed to be ssh's own failure, not proven to be.
  class RemoteFailure < OpenRsyncCrystalCore::Error
    # The status the peer exited with. Any nonzero code other than ssh's own
    # failure code of 255.
    getter status : Int32

    # What ssh said on stderr, which is where the remote's reason usually is
    # ("rsync: command not found"). These are the remote's own words, so treat
    # them as untrusted display and log content: they can carry terminal
    # escape sequences or lines crafted to forge a log entry.
    getter stderr : String

    def initialize(message : String, @status : Int32, @stderr : String,
                   cause : Exception? = nil)
      super(message, cause: cause)
    end
  end
end
