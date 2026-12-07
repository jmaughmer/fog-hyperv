# frozen_string_literal: true

# Configure simplecov for coverage reporting
if ENV['COVERAGE']
  require 'simplecov'

  require 'codecov'
  SimpleCov.formatter = SimpleCov::Formatter::Codecov
  SimpleCov.skip_token('no-coverage')

  SimpleCov.start do
    add_filter '/test/'
  end
end

require 'minitest/reporters'
Minitest::Reporters.use! [
  Minitest::Reporters::DefaultReporter.new,
  Minitest::Reporters::JUnitReporter.new
]

require 'minitest/mock'
require 'minitest/autorun'

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'fog/hyperv'
# before_setup below names WinrmIdentity directly, and the constant has no
# autoload of its own — it arrives through winrm.rb's requires, which only
# fire once something loads the compute surface. A test file that touches
# neither would die in before_setup on load-order luck; the suite names what
# it calls.
require 'fog/hyperv/utils/winrm_identity'

# The host-identity store is process-scoped on purpose; tests faking the wire
# must not inherit each other's endpoint answers.
Minitest::Test.prepend(Module.new do
  def before_setup
    super
    Fog::Hyperv::Utils::WinrmIdentity.clear_host_identity_cache!
  end
end)
