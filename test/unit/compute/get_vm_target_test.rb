# frozen_string_literal: true

require 'test_helper'

# Get-VM takes a -ComputerName, and rendering one makes the endpoint machine
# re-authenticate and hop on to the target — a delegated credential WinRM's
# double-hop restriction refuses, so cross-node reads answered AccessDenied
# while the very same call against the endpoint succeeded. The request must
# hand the name to run_cmd, which dials that machine directly, instead of
# letting it render into the cmdlet's arguments.
class UnitGetVmTargetTest < Minitest::Test
  # fog-core requires a provider's request files only when the service class
  # itself is first instantiated. This client is a bare Real subclass that
  # never travels that path, so without this line get_vm exists only when some
  # other test file happened to build a real client first — a coin flip on the
  # random seed, not a contract.
  Fog::Hyperv::Compute.send(:setup_requirements)

  class RecordingClient < Fog::Hyperv::Compute::Real
    attr_reader :calls

    def connect(_endpoint = nil)
      nil
    end

    def run_cmd(cmd, **options)
      (@calls ||= []) << [cmd, options]
      []
    end
  end

  def setup
    @client = RecordingClient.new(
      hyperv_endpoint: 'http://route.invalid:5985/wsman',
      hyperv_username: 'test',
      hyperv_password: 'test'
    )
  end

  def test_a_named_machine_routes_the_dial_and_never_renders_a_hop
    @client.get_vm(computer_name: 'hv-node2', id: '0FA9C1D4-2F9E-4F04-9A9A-6F2A1B000002')

    cmd, options = @client.calls.first

    assert_equal 'Get-VM', cmd
    assert_equal 'hv-node2', options[:_target_computer]
    refute_includes options.keys, :computer_name
  end

  def test_a_call_without_a_named_machine_stays_on_the_endpoint
    @client.get_vm

    _cmd, options = @client.calls.first

    assert_nil options[:_target_computer]
  end
end
