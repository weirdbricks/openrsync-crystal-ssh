require "minitest/autorun"
require "../src/openrsync_crystal_ssh"

# Shorthands for the specs; the two shards keep everything under one namespace
# each, so the core's name is shortened rather than aliased type by type.
alias Core = OpenRsyncCrystalCore
alias SshOptions = OpenRsyncCrystalSsh::Options

# Tree comparison shared by the interop specs: a transfer is checked by looking
# at what the sink holds, not at what either side claimed.
module TreeAssertions
  private def assert_same_tree(expected : String, actual : String) : Nil
    assert_equal tree(expected), tree(actual)
  end

  # Paths, contents, symlink targets, permission bits and file mtimes, which
  # only match when both sides preserved them.
  private def tree(root : String) : Hash(String, String)
    entries = {} of String => String
    prefix = root.ends_with?("/") ? root : "#{root}/"

    Dir.glob("#{prefix}**/*").sort!.each do |path|
      relative = path[prefix.size..]
      entries[relative] =
        if File.symlink?(path)
          "link:#{File.readlink(path)}"
        elsif File.directory?(path)
          "dir:#{perms(path)}"
        else
          info = File.info(path)
          "file:#{perms(path)}:#{info.modification_time.to_unix}:#{File.read(path)}"
        end
    end

    entries
  end

  private def perms(path : String) : String
    (File.info(path).permissions.value & 0o777).to_s(8)
  end
end
