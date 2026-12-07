require "openrsync-crystal-core/openrsync_crystal_core"
require "./openrsync_crystal_ssh/errors"
require "./openrsync_crystal_ssh/ssh_options"
require "./openrsync_crystal_ssh/command"
require "./openrsync_crystal_ssh/transport"

# The ssh transport for the openrsync Crystal port.
#
# The core speaks the rsync protocol on any `IO`; this shard builds the remote
# `rsync --server` command line openrsync would, starts ssh on it, and hands
# back that child as the stream. Nothing here parses the protocol or picks
# files: it carries bytes, forwards ssh's diagnostics and reports its status.
module OpenRsyncCrystalSsh
  VERSION = "0.1.0"
end
