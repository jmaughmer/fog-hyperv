# frozen_string_literal: true

require 'test_helper'
require 'fog/hyperv/compute/requests/get_scvmm_server_info'
require_relative '../../support/recording_client'
require_relative '../../support/winrm_budget_helper'

# The SCVMM-mode connection probe: one shell, the cached VMM connection's
# identity, and the mock answering it from the fixture through the
# method_missing path (no Mock method of its own ships).
class UnitGetScvmmServerInfoTest < Minitest::Test
  include WinRmBudgetHelper

  def setup
    @client = TestSupport::RecordingClient.new(
      hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
      hyperv_username: 'test', hyperv_password: 'test',
      hyperv_management_mode: :scvmm,
      hyperv_scvmm_server: 'scvmm.example.com'
    )
  end

  def test_the_server_probe_costs_one_shell_and_carries_the_cached_connection
    @client.exec_answer = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(
      '{"Name": "scvmm.example.com", "ProductVersion": "10.25.0.0"}', '', 0
    )

    assert_max_winrm_calls(@client, **WinRmBudgetHelper::BUDGETS[:scvmm_server_info]) do
      @client.get_scvmm_server_info
    end

    assert_equal 1, @client.recorded_shells.size
    script = @client.recorded_shells.first[1]

    assert_includes script, 'Import-Module -Name VirtualMachineManager'
    assert_includes script, "$fogServer = 'scvmm.example.com'"
    assert_includes script, 'Get-SCVMMServer -ComputerName $fogServer -TCPPort 8100'
    assert_includes script, '$script:FogVmmServer.Name'
  end

  def test_the_answer_decodes_to_the_server_identity
    @client.exec_answer = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(
      '{"Name": "scvmm.example.com", "ProductVersion": "10.25.0.0"}', '', 0
    )

    info = @client.get_scvmm_server_info

    assert_equal({ name: 'scvmm.example.com', product_version: '10.25.0.0' }, info)
  end

  def test_the_mock_answers_the_probe_from_its_fixture
    Fog.mock!
    mock = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test',
                            hyperv_management_mode: :scvmm)

    info = mock.get_scvmm_server_info

    assert_equal 'scvmm.example.com', info[:name]
    assert_equal 'scvmm.example.com', info[:fqdn]
    refute_empty info[:product_version]
  ensure
    Fog.unmock!
  end
end
