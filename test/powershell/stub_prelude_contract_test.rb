# frozen_string_literal: true

require 'test_helper'
require 'json'

# The semantics tests run against stand-in cmdlets. A stand-in that takes a
# parameter the real cmdlet does not have would hide a call that fails in SCVMM,
# so every stand-in parameter must be in the table recorded from the server.
class UnitStubPreludeContractTest < Minitest::Test
  PARAMS = JSON.parse(File.read(File.join(__dir__, 'scvmm_cmdlet_params.json'))).freeze
  PRELUDE = File.read(File.join(__dir__, 'stub_prelude.ps1')).freeze
  STAND_IN = /^function ([A-Z][a-z]+-SC\w+) \{.*?\bparam(\((?:[^()]|\g<2>)*\))/m

  def test_every_stand_in_takes_only_real_parameters
    stand_ins = PRELUDE.scan(STAND_IN)
    wrong = stand_ins.flat_map do |cmdlet, parameters|
      real = PARAMS.fetch(cmdlet).values.flatten.map(&:downcase)
      # InputObject is how a stand-in takes the object from the pipeline.
      names = parameters.scan(/\$(\w+)/).flatten - ['InputObject']
      names.reject { |name| real.include?(name.downcase) }.map { |name| "#{cmdlet} -#{name}" }
    end

    assert_equal PRELUDE.scan(/^function [A-Z][a-z]+-SC/).size, stand_ins.size, 'a stand-in was not read'
    assert_empty wrong, 'the real cmdlets do not take these'
  end
end
