# frozen_string_literal: true

# The suite runs on the gem's dependency surface, not the runner's. The
# runner's gem dir carries railties, whose minitest plugin (railties'
# minitest/rails_plugin.rb) minitest's own scan loads at Minitest.run — and
# that file requires active_support, so every run on this runner carried the
# full Rails test surface. The gemspec's deps ship no ActiveSupport, and a
# Rails extension in the gem is invisible in that environment (a real
# finding: a .presence revert stayed green on the harness and bit only in the
# clean bundle). minitest's documented switch turns the
# scan off (Minitest.run honors it); the gem ships no plugins of its own —
# the reporters below wire through Minitest::Reporters.use! and the suite's
# own registered plugin, not the runner's gems.
ENV['MT_NO_PLUGINS'] = '1'

# Configure simplecov for coverage reporting
if ENV['COVERAGE']
  require 'simplecov'
  # Minitest.after_run drives the floor check below; the constant arrives
  # with minitest core (the reporters require below re-enters it harmlessly).
  require 'minitest'

  begin
    require 'codecov'
    SimpleCov.formatter = SimpleCov::Formatter::Codecov
    SimpleCov.skip_token('no-coverage')
  rescue LoadError
    # The codecov formatter needs its gem (and a token); a run without it
    # still measures and still enforces the floor below.
  end

  # simplecov's own at_exit handler can fire BEFORE minitest's autorun has
  # run the suite (rake test's generated command requires the framework
  # first), memoizing a load-time-only result. Handing the exit to
  # Minitest.after_run keeps ONE driver, after the suite, in every entry
  # point — that is what `external_at_exit` asks for.
  SimpleCov.external_at_exit = true

  SimpleCov.start do
    add_filter '/test/'
  end

  # The SCVMM seam's coverage floor: the threshold is the
  # measured floor rounded down to the nearest 5, so the gate cannot regress.
  # It applies to full-suite runs; a --name-filtered run measures a slice and
  # is not the gate.
  SCVMM_COVERAGE_FLOOR = 95
  SCVMM_TARGETS = %r{\Afog/hyperv/(utils/[^/]*scvmm[^/]*\.rb|compute/(requests|models)/[^/]*scvmm[^/]*\.rb)\z}

  Minitest.after_run do
    result = SimpleCov.result
    files = result.files.select { |file| file.filename.sub(%r{\A.*/lib/}, '').match?(SCVMM_TARGETS) }
    if files.empty?
      puts 'no SCVMM coverage files measured'
      exit(1)
    end
    relevant = files.sum { |file| file.lines_of_code.to_i }
    covered = files.sum { |file| file.lines.count(&:covered?) }
    percent = relevant.zero? ? 0.0 : (covered * 100.0 / relevant)
    files.sort_by(&:filename).each do |file|
      puts "SCVMM coverage: #{file.covered_percent.to_f.round(2)}%  #{file.filename.sub(%r{\A.*/lib/}, '')}"
    end
    if percent < SCVMM_COVERAGE_FLOOR
      puts "SCVMM coverage floor: #{percent.round(2)}% is BELOW the #{SCVMM_COVERAGE_FLOOR}% floor"
      exit(1)
    end
    puts "SCVMM coverage floor: #{percent.round(2)}% over #{files.size} files — at or above the #{SCVMM_COVERAGE_FLOOR}% floor"
    result.format!
  end
end

require 'minitest/reporters'
Minitest::Reporters.use! [
  Minitest::Reporters::DefaultReporter.new,
  Minitest::Reporters::JUnitReporter.new
]

# The reporters above are the suite's reporting contract: the summary line
# and the JUnit XML the evidence chain reads. The runner's plugin scan used
# to wire them into minitest's composite at run time — minitest-reporters
# ships a plugin that does it — but the scan is off above, so the suite owns
# the wiring: minitest's register_plugin is the supported seam, and
# init_plugins calls this at run time, with the composite built and the run
# options in hand. DelegateReporter is minitest-reporters' own dispatcher
# (loading it defines the scan's init hook too — unregistered, inert): it
# merges Reporters.reporters into the composite, which is the chain the scan
# produced — the suite's own, minus the runner's gems.
module FogHypervSuitePlugin
  def self.minitest_plugin_init(options)
    Minitest.reporter.reporters = [Minitest::Reporters::DelegateReporter.new(Minitest.reporter.reporters, options)]
  end
end
Minitest.register_plugin(FogHypervSuitePlugin)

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

# Tests that subclass the client directly need its request methods.
Fog::Hyperv::Compute.send(:setup_requirements)

# The tests that run composed scripts need PowerShell. With REQUIRE_PWSH=1 a
# machine without it fails them, so CI cannot skip them unnoticed.
module PwshRequirement
  def require_pwsh!(pwsh)
    return if pwsh

    flunk 'pwsh is missing and REQUIRE_PWSH=1 is set' if ENV['REQUIRE_PWSH'] == '1'
    skip 'pwsh is missing; REQUIRE_PWSH=1 makes this a failure'
  end
end
Minitest::Test.include(PwshRequirement)

# The host-identity store is process-scoped on purpose; tests faking the wire
# must not inherit each other's endpoint answers.
Minitest::Test.prepend(Module.new do
  def before_setup
    super
    Fog::Hyperv::Utils::WinrmIdentity.clear_host_identity_cache!
  end
end)
