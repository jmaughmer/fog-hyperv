# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/compute/requests/move_vm'
require 'fog/hyperv/compute/requests/move_scvmm_vm'
require_relative '../../support/recording_client'

# The live-migration requests: a standalone Move-VM, a clustered role move,
# and the SCVMM Move-SCVirtualMachine pair, with and without a path. Every
# interpolated value is PsQuote-quoted and every move is non-retryable.
class UnitMoveVmTest < Minitest::Test
  VM_ID = '416e49fd-28dd-413c-9743-aa3e69e4807d'

  def build_client(scvmm: false)
    options = { hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
                hyperv_username: 'test', hyperv_password: 'test' }
    options[:hyperv_management_mode] = :scvmm if scvmm
    TestSupport::RecordingClient.new(**options)
  end

  def answer_with(client, body)
    client.exec_answer = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(body, '', 0)
  end

  # -- the standalone move ---------------------------------------------------

  def test_the_standalone_move_resolves_the_vm_and_never_repeats
    client = build_client
    answer_with(client, '')

    result = client.move_vm(id: VM_ID, destination_host: 'hv2.example.com', computer_name: 'hv1.example.com')

    assert_equal({ id: VM_ID, computer_name: 'hv2.example.com', moved: true }, result)
    _kind, script, options = client.recorded_shells.last

    assert_includes script, "Get-VM -Id '#{VM_ID}'"
    assert_includes script, "Move-VM -VM $fogVm -DestinationHost 'hv2.example.com'"
    assert_equal 'hv1.example.com', options[:_target_computer]
    refute options[:_retryable]
    assert options[:_skip_json]
  end

  def test_the_standalone_move_escapes_the_id_and_quotes_the_host
    client = build_client
    answer_with(client, '')

    client.move_vm(id: "vm'1", destination_host: 'hv2.example.com')

    _kind, script, = client.recorded_shells.last

    assert_includes script, "Get-VM -Id 'vm''1'"
  end

  # -- the clustered move ----------------------------------------------------

  def test_the_clustered_move_rides_the_group_name_without_the_role_helper
    client = build_client
    answer_with(client, '')

    result = client.move_vm(id: VM_ID, destination_host: 'hv2.example.com', clustered: true)

    assert_equal({ id: VM_ID, computer_name: 'hv2.example.com', moved: true }, result)
    _kind, script, options = client.recorded_shells.last

    refute_includes script, 'function Get-FogHypervGroupVmId', 'the unused role helper stays out of the script'
    assert_includes script, "Get-ClusterGroup -VMId ([guid]'#{VM_ID}')"
    assert_includes script, "Move-ClusterVirtualMachineRole -Name $fogGroup.Name -Node 'hv2.example.com'"
    refute options[:_retryable]
    assert options[:_skip_json]
  end

  def test_the_standalone_move_forwards_a_named_operation_timeout
    client = build_client
    answer_with(client, '')

    client.move_vm(id: VM_ID, destination_host: 'hv2.example.com', operation_timeout: 300)

    _kind, _script, options = client.recorded_shells.last

    assert_equal 300, options[:_operation_timeout]
  end

  # -- input refusals, before any wire ---------------------------------------

  def test_blank_or_invalid_destination_host_is_refused
    client = build_client

    assert_raises(ArgumentError) { client.move_vm(id: VM_ID, destination_host: '') }
    assert_raises(ArgumentError) { client.move_vm(id: VM_ID, destination_host: nil) }
    assert_raises(ArgumentError) { client.move_vm(id: VM_ID, destination_host: 'bad host;') }
    assert_empty client.recorded_shells, 'the refusals ride before any call'
  end

  def test_a_blank_id_is_refused
    client = build_client

    assert_raises(ArgumentError) { client.move_vm(id: '  ', destination_host: 'hv2.example.com') }
    assert_empty client.recorded_shells
  end

  # -- the SCVMM move --------------------------------------------------------

  def test_the_scvmm_move_resolves_vm_and_host_and_answers_the_verdict
    client = build_client(scvmm: true)
    answer_with(client, %({"id": "#{VM_ID}", "computer_name": "hv2.example.com", "moved": true}))

    result = client.move_scvmm_vm(id: VM_ID, destination_host: 'hv2.example.com')

    assert_equal({ id: VM_ID, computer_name: 'hv2.example.com', moved: true }, result)
    _kind, script, options = client.recorded_shells.last

    assert_includes script, 'Get-SCVirtualMachine -VMMServer $script:FogVmmServer',
                    'the shared either-id lookup rides the script'
    assert_includes script, "$fogHost = Get-SCVMHost -VMMServer $script:FogVmmServer -ComputerName 'hv2.example.com'"
    assert_includes script, 'if ($null -eq $fogHost)'
    assert_includes script, 'Move-SCVirtualMachine -VM $fogVM -VMHost $fogHost'
    refute_includes script, '-Path', 'no path rides when none is given'
    refute options[:_retryable]
  end

  def test_the_scvmm_move_rides_the_path_when_given
    client = build_client(scvmm: true)
    answer_with(client, %({"id": "#{VM_ID}", "computer_name": "hv2.example.com", "moved": true}))

    client.move_scvmm_vm(id: VM_ID, destination_host: 'hv2.example.com', path: 'C:\\VMs')

    _kind, script, = client.recorded_shells.last

    assert_includes script, "Move-SCVirtualMachine -VM $fogVM -VMHost $fogHost -Path 'C:\\VMs'"
  end

  def test_the_asynchronous_scvmm_move_answers_its_job_and_forwards_the_timeout
    client = build_client(scvmm: true)
    answer_with(client, %({"id": "#{VM_ID}", "computer_name": "hv2.example.com", "moved": true, "job_id": "job-1"}))

    result = client.move_scvmm_vm(id: VM_ID, destination_host: 'hv2.example.com',
                                  asynchronous: true, operation_timeout: 300)

    assert_equal 'job-1', result[:job_id]
    _kind, script, options = client.recorded_shells.last

    assert_includes script, "Move-SCVirtualMachine -VM $fogVM -VMHost $fogHost -RunAsynchronously -JobVariable 'fogJob'"
    assert_includes script, 'job_id = [string]$fogJob.ID'
    assert_equal 300, options[:_operation_timeout]
    refute options[:_retryable]
  end

  def test_the_scvmm_move_refuses_bad_hosts_and_paths_before_the_wire
    client = build_client(scvmm: true)

    assert_raises(ArgumentError) { client.move_scvmm_vm(id: VM_ID, destination_host: '') }
    assert_raises(ArgumentError) { client.move_scvmm_vm(id: VM_ID, destination_host: 'bad;host') }
    assert_raises(ArgumentError) { client.move_scvmm_vm(id: VM_ID, destination_host: 'hv2', path: '../VMs') }
    assert_raises(ArgumentError) { client.move_scvmm_vm(id: VM_ID, destination_host: 'hv2', path: 'C:/VMs') }
    assert_raises(ArgumentError) { client.move_scvmm_vm(id: VM_ID, destination_host: 'hv2', path: "C:\\VMs\n") }
    assert_raises(ArgumentError) { client.move_scvmm_vm(id: '', destination_host: 'hv2') }
    assert_empty client.recorded_shells, 'the refusals ride before any call'
  end

  # -- the mocks -------------------------------------------------------------

  def test_the_mocks_answer_the_move_verdict
    Fog.mock!
    mock = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test')

    assert_equal({ id: VM_ID, computer_name: 'hv2.example.com', moved: true },
                 mock.move_vm(id: VM_ID, destination_host: 'hv2.example.com'))
    assert_equal({ id: VM_ID, computer_name: 'hv2.example.com', moved: true },
                 mock.move_vm(id: VM_ID, destination_host: 'hv2.example.com', clustered: true))
    assert_equal({ id: VM_ID, computer_name: 'hv2.example.com', moved: true },
                 mock.move_scvmm_vm(id: VM_ID, destination_host: 'hv2.example.com'))
    assert_equal({ id: VM_ID, computer_name: 'hv2.example.com', moved: true },
                 mock.move_scvmm_vm(id: VM_ID, destination_host: 'hv2.example.com', path: 'C:\\VMs'))
    assert_raises(ArgumentError) { mock.move_vm(id: VM_ID) }
    assert_raises(ArgumentError) { mock.move_scvmm_vm(id: VM_ID) }
  ensure
    Fog.unmock!
  end
end
