# Single entry point for the spec suite.
#
# minitest registers tests in-process and runs them from an `at_exit` hook, so
# one file has to require every spec: add a require here when adding a spec.
require "./spec_helper"
require "./ssh_options_spec"
require "./command_spec"
require "./transport_spec"
require "./interop_spec"
