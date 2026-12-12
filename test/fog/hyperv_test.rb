# frozen_string_literal: true

require 'test_helper'

class Fog::HypervTest < Minitest::Test
  def test_that_it_has_a_version_number
    refute_nil ::Fog::Hyperv::VERSION
  end

  # The environment is part of the suite's contract: the gem ships
  # fog-core/fog-json/logging/winrm and no Rails environment. test_helper
  # turns minitest's plugin scan off so the runner's railties plugin cannot
  # leak ActiveSupport into the run (ADR 0003 §11.7's P1 class — a Rails
  # extension the deps never ship). If the isolation ever fails, the P1
  # class goes invisible in the standard suite again; this guard notices.
  # The §11.3 clean bundle remains the companion gate.
  def test_the_suite_runs_without_a_rails_environment
    refute Object.const_defined?(:ActiveSupport),
           'ActiveSupport loaded — the plugin-scan isolation failed; the P1 class is invisible again'
  end
end
