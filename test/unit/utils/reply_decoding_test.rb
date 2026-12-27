# frozen_string_literal: true

require 'test_helper'
require 'support/recording_client'
require 'fog/hyperv/compute/requests/remove_files'

# Every place that reads what a script printed, and what each answers to
# silence, garbage and the wrong shape.
class UnitReplyDecodingTest < Minitest::Test
  Errors = Fog::Hyperv::Errors
  Utils = Fog::Hyperv::Utils
  SECRET = 'https://user:supersecret@foreman.example.com/x.iso'

  # A client whose shell prints +stdout+; everything above the shell is real.
  class PrintingClient < Fog::Hyperv::Compute::Real
    attr_accessor :stdout

    private

    def connect(_endpoint = nil)
      @connection = Struct.new(:logger).new(Struct.new(:level).new(nil))
      @ps_version = { major: 5 }
    end

    def with_reusable_shell(_conn, **_options)
      yield ->(_script) { Utils::Winrm::LocalExecOutput.new(stdout, '', 0) }
    end
  end

  def printing(stdout)
    PrintingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman').tap { |client| client.stdout = stdout }
  end

  def output(stdout) = Utils::Winrm::LocalExecOutput.new(stdout, '', 0)

  def remove_files(stdout)
    client = TestSupport::RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
    client.exec_answer = output(stdout)
    client.remove_files(targets: [{ path: 'C:\\store\\a.iso', root: 'C:\\store' }])
  end

  RAISES = :raises

  # site => [reader, error, blank, scalar, array, object]
  def sites
    row = { cluster_name: 'cl' }
    {
      'run_cmdlist' => [->(text) { printing(text).run_cmd('Get-VM') }, Errors::ServiceError, nil, 5, [row], row],
      'boot order' => [->(text) { Utils::BootOrder.decode(output(text)) }, Errors::ServiceError, [], 5, [row], row],
      'scvmm' => [->(text) { Utils::Scvmm.decode(output(text)) }, Errors::ServiceError, RAISES, RAISES, RAISES, row],
      'cluster' => [->(text) { Utils::ClusterAnswer.decode!(text, 'the read') },
                    Errors::RoleReadUninterpretable, RAISES, RAISES, RAISES, row],
      'compound create' => [->(text) { Utils::VmCompound.parse_answer(text) }, Errors::ServiceError, RAISES, RAISES, RAISES, row],
      'display summary' => [->(text) { Utils::DisplaySummary.decode(output(text)) },
                            Errors::ServiceError, RAISES, RAISES, RAISES, RAISES],
      'remove_files' => [->(text) { remove_files(text) }, Errors::RemovalVerdictUninterpretable, RAISES, RAISES,
                         [{ path: nil, removed: false, error: '' }], [{ path: nil, removed: false, error: '' }]]
    }
  end

  INPUTS = { blank: " \n", scalar: '5', array: '[{"ClusterName":"cl"}]', object: '{"ClusterName":"cl"}' }.freeze

  def test_every_site_answers_each_shape_as_declared
    sites.each do |name, (reader, error, *expected)|
      INPUTS.each_value.zip(expected) do |text, answer|
        if answer == RAISES
          assert_raises(error, "#{name} given #{text.inspect}") { reader.call(text) }
        elsif answer.nil?
          assert_nil reader.call(text), name
        else
          assert_equal answer, reader.call(text), "#{name} given #{text.inspect}"
        end
      end
    end
  end

  # Parsers quote what they could not read, and that can be a script's secret.
  def test_malformed_output_raises_the_sites_own_error_without_quoting_it
    sites.except('run_cmdlist', 'boot order').each do |name, (reader, error, *)|
      raised = assert_raises(error, name) { reader.call("oops #{SECRET}") }

      refute_includes raised.message, 'supersecret', name
      assert_nil raised.cause, name
    end
  end

  def test_the_scvmm_sentinels_become_their_errors
    { 'FOG_SCVMM_NOT_FOUND' => Fog::Errors::NotFound, 'FOG_SCVMM_REFUSED' => Errors::OperationRefused,
      'FOG_SCVMM_ERROR' => Errors::ServiceError }.each do |sentinel, error|
      raised = assert_raises(error) { Utils::Scvmm.decode(output(%({"fog_error":"#{sentinel}","message":"why"}))) }
      assert_equal 'why', raised.message
    end
  end
end
