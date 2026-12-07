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
    # denied (publickey)", "Could not resolve hostname", and so on.
    getter stderr : String

    def initialize(message : String, @status : Int32, @stderr : String)
      super(message)
    end
  end
end
