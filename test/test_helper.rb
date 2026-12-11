# frozen_string_literal: true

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

  # The SCVMM seam's coverage floor (ADR 0003 §11.5): the threshold is the
  # measured floor rounded down to the nearest 5, so the gate cannot regress.
  # It applies to full-suite runs; a --name-filtered run measures a slice and
  # is not the gate.
  SCVMM_COVERAGE_FLOOR = 95
  SCVMM_TARGETS = %r{\Afog/hyperv/(utils/scvmm\.rb|compute/(requests|models)/[^/]*scvmm[^/]*\.rb)\z}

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
      puts format('SCVMM coverage: %6.2f%%  %s', file.covered_percent, file.filename.sub(%r{\A.*/lib/}, ''))
    end
    if percent < SCVMM_COVERAGE_FLOOR
      puts format('SCVMM coverage floor: %.2f%% is BELOW the %d%% floor', percent, SCVMM_COVERAGE_FLOOR)
      exit(1)
    end
    puts format('SCVMM coverage floor: %.2f%% over %d files — at or above the %d%% floor',
                 percent, files.size, SCVMM_COVERAGE_FLOOR)
    result.format!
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
