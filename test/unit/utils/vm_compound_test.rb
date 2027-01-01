# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/utils/vm_compound'
require 'fog/hyperv/compute/requests/new_vm_compound'
require_relative '../../support/recording_client'

# The compound create: every refuse rides BEFORE a single wire byte
# moves, the one script names its step so a mid-script failure answers
# FOG_ERROR with the step and the created machine's id, and the answer is
# ALWAYS the JSON — the caller rolls back without guessing.
class UnitVmCompoundTest < Minitest::Test
  SUBJECT = Fog::Hyperv::Utils::VmCompound
  GUID = '416e49fd-28dd-413c-9743-aa3e69e4807d'

  # -- the validators refuse before the wire -------------------------------------

  def test_the_minimal_create_needs_only_a_name_and_a_path
    vm = SUBJECT.normalize!(name: ' vm1 ', path: ' C:\\VMs\\vm1 ')

    assert_equal 'vm1', vm[:name]
    assert_equal 'C:\\VMs\\vm1', vm[:path]
    assert_equal 1, vm[:generation]
    assert_empty vm[:adapters]
    assert_empty vm[:disks]
    refute vm[:cluster_role]
    assert_nil vm[:auto_failback]
    refute vm[:start]
  end

  def test_a_missing_name_or_path_is_refused
    assert_raises(ArgumentError) { SUBJECT.normalize!(path: 'C:\\VMs\\vm1') }
    assert_raises(ArgumentError) { SUBJECT.normalize!(name: 'vm1') }
    assert_raises(ArgumentError) { SUBJECT.normalize!(name: '  ', path: 'C:\\VMs\\vm1') }
  end

  def test_a_generation_outside_one_and_two_is_refused
    assert_equal 2, SUBJECT.normalize!(name: 'vm1', path: 'p', generation: 2)[:generation]
    assert_equal 2, SUBJECT.normalize!(name: 'vm1', path: 'p', generation: '2')[:generation]
    assert_equal 2, SUBJECT.normalize!(name: 'vm1', path: 'p', generation: :UEFI)[:generation]
    assert_raises(ArgumentError) { SUBJECT.normalize!(name: 'vm1', path: 'p', generation: 3) }
  end

  # The memory rules: dynamic bounds need dynamic memory on, the bounds must
  # nest (min <= startup <= max), and the counts must be whole and positive.
  def test_the_memory_rules_refuse_an_incoherent_set
    coherent = { name: 'vm1', path: 'p', dynamic_memory_enabled: true,
                 memory_startup: 2_147_483_648, memory_minimum: 1_073_741_824,
                 memory_maximum: 8_589_934_592 }

    assert_equal 8_589_934_592, SUBJECT.normalize!(**coherent)[:memory_maximum]
    bounds_error = assert_raises(ArgumentError) { SUBJECT.normalize!(name: 'vm1', path: 'p', memory_minimum: 1) }

    assert_match(/require dynamic_memory_enabled/, bounds_error.message,
                 'bounds without dynamic memory on are refused')
    assert_raises(ArgumentError) { SUBJECT.normalize!(**coherent, memory_minimum: 9_999_999_999) }
    assert_raises(ArgumentError) { SUBJECT.normalize!(**coherent, memory_startup: 536_870_912) }
    assert_raises(ArgumentError) { SUBJECT.normalize!(**coherent, memory_maximum: 536_870_912) }
    assert_raises(ArgumentError) { SUBJECT.normalize!(name: 'vm1', path: 'p', processor_count: 0) }
    assert_raises(ArgumentError) { SUBJECT.normalize!(name: 'vm1', path: 'p', processor_count: 'four') }
  end

  # The Gen 2 gates: secure boot, a template, and a virtual TPM all demand a
  # generation 2 machine, and a template demands secure boot on it.
  def test_the_gen_two_gates_refuse_a_generation_one_machine
    assert_raises(ArgumentError) { SUBJECT.normalize!(name: 'vm1', path: 'p', firmware_secure_boot: true) }
    assert_raises(ArgumentError) { SUBJECT.normalize!(name: 'vm1', path: 'p', tpm_enabled: true) }
    gen2 = { name: 'vm1', path: 'p', generation: 2 }

    assert SUBJECT.normalize!(**gen2, firmware_secure_boot: true)[:firmware_secure_boot]
    assert_raises(ArgumentError) do
      SUBJECT.normalize!(**gen2, secure_boot_template: 'Microsoft UEFI Certificate Authority')
    end
    assert_equal 'Microsoft UEFI Certificate Authority',
                 SUBJECT.normalize!(**gen2, firmware_secure_boot: true,
                                            secure_boot_template: 'Microsoft UEFI Certificate Authority')[:secure_boot_template]
  end

  # The failback setting needs a role to ride, and the booleans are booleans:
  # a bare-word string from an interpolated template is not one.
  def test_the_role_and_boolean_rules_refuse_a_lone_setting
    assert_raises(ArgumentError) { SUBJECT.normalize!(name: 'vm1', path: 'p', auto_failback: true) }
    refute SUBJECT.normalize!(name: 'vm1', path: 'p',
                              cluster_role: true, auto_failback: false)[:auto_failback]
    assert_raises(ArgumentError) { SUBJECT.normalize!(name: 'vm1', path: 'p', cluster_role: 'yes') }
    assert_raises(ArgumentError) { SUBJECT.normalize!(name: 'vm1', path: 'p', start: 'true') }
  end

  # -- the adapter rows ----------------------------------------------------------

  def test_an_adapter_row_normalizes_its_mac_and_vlan
    vm = SUBJECT.normalize!(
      name: 'vm1', path: 'p',
      network_adapters: [{ name: 'nic-1', switch_name: 'sw0', static_mac_address: '00-15-5D-0A-0B-0C',
                           vlan_mode: 'access', vlan_id: 20 }]
    )

    nic = vm[:adapters].first

    assert_equal '00155D0A0B0C', nic[:static_mac_address], 'the MAC rides in the wire form'
    assert_equal 'Access', nic[:vlan_mode], 'the mode capitalizes to the cmdlet spelling'
    assert_equal 20, nic[:vlan_id]
  end

  def test_a_private_vlan_mode_is_refused_before_the_wire
    error = assert_raises(ArgumentError) do
      SUBJECT.normalize!(name: 'vm1', path: 'p',
                         network_adapters: [{ vlan_mode: 'Private', primary_vlan_id: 1 }])
    end

    assert_match(/private VLAN modes are an edit-time setting/, error.message)
  end

  def test_the_vlan_modes_demand_their_own_numbers
    assert_raises(ArgumentError) { SUBJECT.normalize!(name: 'vm1', path: 'p', network_adapters: [{ vlan_mode: 'Access' }]) }
    assert_raises(ArgumentError) do
      SUBJECT.normalize!(name: 'vm1', path: 'p',
                         network_adapters: [{ vlan_mode: 'Access', vlan_id: 5000 }])
    end
    assert_raises(ArgumentError) do
      SUBJECT.normalize!(name: 'vm1', path: 'p',
                         network_adapters: [{ vlan_mode: 'Trunk', native_vlan_id: 1 }])
    end
    trunk = SUBJECT.normalize!(name: 'vm1', path: 'p',
                               network_adapters: [{ vlan_mode: 'Trunk', allowed_vlan_ids: '10,20', native_vlan_id: 1 }])

    assert_equal [10, 20], trunk[:adapters].first[:allowed_vlan_ids]
    untagged = SUBJECT.normalize!(name: 'vm1', path: 'p', network_adapters: [{ vlan_mode: 'Untagged' }])

    assert_equal 'Untagged', untagged[:adapters].first[:vlan_mode]
  end

  def test_a_malformed_mac_or_row_shape_is_refused
    assert_raises(ArgumentError) do
      SUBJECT.normalize!(name: 'vm1', path: 'p', network_adapters: [{ static_mac_address: 'zz' }])
    end
    assert_raises(ArgumentError) { SUBJECT.normalize!(name: 'vm1', path: 'p', network_adapters: ['eth0']) }
  end

  # -- the disk rows ---------------------------------------------------------------

  def test_a_disk_row_needs_a_path_of_its_own_extension_and_defaults_dynamic
    disk = SUBJECT.normalize!(name: 'vm1', path: 'p',
                              hard_drives: [{ path: 'C:\\VMs\\vm1\\d1.VHDX', size_bytes: 536_870_912 }])[:disks].first

    assert_equal 'C:\\VMs\\vm1\\d1.VHDX', disk[:path]
    assert disk[:dynamic], 'a disk without a type is created dynamic'
    assert_raises(ArgumentError) { SUBJECT.normalize!(name: 'vm1', path: 'p', hard_drives: [{ size_bytes: 1 }]) }
    assert_raises(ArgumentError) do
      SUBJECT.normalize!(name: 'vm1', path: 'p', hard_drives: [{ path: 'C:\\VMs\\vm1\\d1.iso', size_bytes: 1 }])
    end
    assert_raises(ArgumentError) { SUBJECT.normalize!(name: 'vm1', path: 'p', hard_drives: 'd1.vhdx') }
  end

  def test_a_disk_without_a_size_is_refused_before_the_wire
    error = assert_raises(ArgumentError) do
      SUBJECT.normalize!(name: 'vm1', path: 'p', hard_drives: [{ path: 'C:\\VMs\\vm1\\d1.vhdx' }])
    end

    assert_match(/positive size_bytes/, error.message)
  end

  # -- the composed script ----------------------------------------------------------

  def test_the_minimal_script_creates_and_answers_without_any_leg
    script = SUBJECT.build_create_script(SUBJECT.normalize!(name: 'vm1', path: 'C:\\VMs\\vm1'))

    assert_includes script, "New-VM -Name 'vm1' -Path 'C:\\VMs\\vm1' -Generation 1 -NoVHD"
    refute_includes script, 'Set-VM '
    refute_includes script, 'Set-VMFirmware'
    refute_includes script, 'Enable-VMTPM'
    refute_includes script, 'Add-VMNetworkAdapter'
    refute_includes script, 'New-VHD'
    refute_includes script, 'Add-ClusterVirtualMachineRole'
    refute_includes script, 'Start-VM'
    assert_includes script, "$fogStep = 'answer'", 'every script names its steps'
    assert_includes script, "error = 'FOG_ERROR'", 'the failure answer is the structured verdict'
  end

  def test_the_full_script_composes_every_leg_in_order
    vm = SUBJECT.normalize!(
      name: 'vm1', path: 'C:\\VMs\\vm1', generation: 2,
      memory_startup: 2_147_483_648, memory_minimum: 1_073_741_824, memory_maximum: 8_589_934_592,
      dynamic_memory_enabled: true, processor_count: 4, notes: 'compound',
      firmware_secure_boot: true, tpm_enabled: true,
      network_adapters: [{ name: 'nic-1', switch_name: 'sw0', static_mac_address: '00155D0A0B0C',
                           vlan_mode: 'Access', vlan_id: 20 },
                         { is_legacy: true }],
      hard_drives: [{ path: 'C:\\VMs\\vm1\\d1.vhdx', size_bytes: 536_870_912 }],
      cluster_role: true, auto_failback: true, start: true
    )
    script = SUBJECT.build_create_script(vm)

    chain = ["$fogStep = 'tpm_preflight'", 'New-VM', 'Set-VM ', 'Set-VMFirmware', '$fogVM | Enable-VMTPM',
             'Add-VMNetworkAdapter', 'New-VHD', 'Add-ClusterVirtualMachineRole', 'Start-VM']

    chain.each_cons(2) { |first, second| assert_operator script.index(first), :<, script.index(second) }

    assert_includes script, 'Get-HgsClientConfiguration', 'checks Host Guardian Service attestation before New-VM'

    assert_includes script, '-DynamicMemory', 'dynamic memory is the Set-VM SWITCH, never a value parameter'
    assert_includes script, '-MemoryMinimumBytes 1073741824'
    assert_includes script, "-Notes 'compound'"
    assert_includes script, 'Set-VMFirmware -EnableSecureBoot On',
                    'the firmware leg rides the OnOffState value, not a bare boolean'
    assert_includes script, 'Set-VMKeyProtector -NewLocalKeyProtector'
    refute_includes script, '-NewLocalKeyProtector $true',
                    'the key protector rides the BARE switch — the value form fails the pipeline binder'
    assert_includes script, 'Remove-VMNetworkAdapter', 'the pre-created default NIC goes when adapters are named'
    assert_includes script, '-StaticMacAddress'
    assert_includes script, 'Add-VMNetworkAdapter -Passthru -Name',
                    'the adapter add carries the bare Passthru switch'
    assert_includes script, '-IsLegacy $true',
                    'the legacy flag rides the Boolean value form — the bare form is a missing argument'
    assert_includes script, 'Set-VMNetworkAdapterVlan -Access -VlanId 20'
    assert_includes script, 'New-VHD -Path'
    assert_includes script, '-Dynamic'
    assert_includes script, 'Add-VMHardDiskDrive'
    assert_includes script, 'Add-ClusterVirtualMachineRole -VMId $fogVM.Id'
    assert_includes script, '$fogGroup.AutoFailbackType = 1', 'the failback write rides the group object'
    assert_includes script, '$fogRoleCheck = $fogGroup', 'the failback read reuses the group it already fetched'
    assert_includes script, '$fogRoleOk = ($null -ne $fogRoleCheck)', 'the add is proven by its re-read'
    assert_includes script, 'Start-VM -VM $fogVM'
  end

  def test_the_role_proof_rereads_the_group_without_a_failback_write
    without = SUBJECT.build_create_script(SUBJECT.normalize!(name: 'vm1', path: 'p', cluster_role: true))
    with_fb = SUBJECT.build_create_script(SUBJECT.normalize!(name: 'vm1', path: 'p', cluster_role: true,
                                                             auto_failback: true))

    assert_includes without, '$fogRoleCheck = @(Get-ClusterGroup -VMId $fogVM.Id) | Select-Object -First 1'
    assert_equal 1, without.scan('Get-ClusterGroup -VMId $fogVM.Id').size
    assert_equal 1, with_fb.scan('Get-ClusterGroup -VMId $fogVM.Id').size
  end

  # Hyper-V turns Secure Boot on for every new generation 2 machine, so off has to be written.
  def test_secure_boot_is_written_on_off_or_not_at_all
    script = lambda do |**attrs|
      SUBJECT.build_create_script(SUBJECT.normalize!(name: 'vm1', path: 'p', **attrs))
    end

    assert_includes script.call(generation: 2, firmware_secure_boot: true), 'Set-VMFirmware -EnableSecureBoot On'
    assert_includes script.call(generation: 2, firmware_secure_boot: false),
                    '$null = $fogVM | Set-VMFirmware -EnableSecureBoot Off'
    refute_includes script.call(generation: 2), 'Set-VMFirmware', 'nil leaves the firmware alone'
    refute_includes script.call(generation: 1, firmware_secure_boot: false), 'Set-VMFirmware',
                    'a generation 1 machine has no Secure Boot to turn off'
  end

  def test_a_static_memory_machine_composes_the_static_switch
    script = SUBJECT.build_create_script(
      SUBJECT.normalize!(name: 'vm1', path: 'p', dynamic_memory_enabled: false, memory_startup: 1_073_741_824)
    )

    assert_includes script, '-StaticMemory'
    refute_includes script, '-DynamicMemory'
    assert_includes script, '-MemoryStartupBytes 1073741824'
  end

  def test_auto_start_stop_and_nested_virtualization_compose_and_validate
    script = SUBJECT.build_create_script(
      SUBJECT.normalize!(name: 'vm1', path: 'p', automatic_start_action: 'StartIfRunning',
                         automatic_stop_action: 'ShutDown', expose_virtualization_extensions: true)
    )

    assert_includes script, '-AutomaticStartAction StartIfRunning'
    assert_includes script, '-AutomaticStopAction ShutDown'
    assert_includes script, 'Set-VMProcessor -ExposeVirtualizationExtensions $true'
    assert_raises(ArgumentError) { SUBJECT.normalize!(name: 'vm1', path: 'p', automatic_start_action: 'Bogus') }
    assert_raises(ArgumentError) { SUBJECT.normalize!(name: 'vm1', path: 'p', automatic_stop_action: 'Bogus') }
  end

  # -- the answer decode -------------------------------------------------------------

  def test_the_success_answer_rides_and_the_error_answer_rides_too
    success = Fog::JSON.encode(vm: { id: GUID, name: 'vm1' }, network_adapters: [], hard_drives: [], role_added: false)

    assert_equal 'vm1', SUBJECT.parse_answer(success)[:vm][:name]

    failure = Fog::JSON.encode(error: 'FOG_ERROR', step: 'disks', vm_id: GUID, message: 'boom')

    assert_equal 'FOG_ERROR', SUBJECT.parse_answer(failure)[:error]
    assert_equal 'disks', SUBJECT.parse_answer(failure)[:step]
    assert_equal GUID, SUBJECT.parse_answer(failure)[:vm_id]
  end

  def test_silence_nonsense_and_non_objects_raise_the_service_error
    assert_raises(Fog::Hyperv::Errors::ServiceError) { SUBJECT.parse_answer('') }
    assert_raises(Fog::Hyperv::Errors::ServiceError) { SUBJECT.parse_answer('not json') }
    assert_raises(Fog::Hyperv::Errors::ServiceError) { SUBJECT.parse_answer('[1, 2]') }
  end

  # -- the request routes the node and never retries ----------------------------------

  def test_the_request_routes_the_node_and_declares_itself_unretryable
    Fog.mock!
    Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test')
    client = TestSupport::RecordingClient.new(
      hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
      hyperv_username: 'test', hyperv_password: 'test'
    )
    client.exec_answer = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(
      Fog::JSON.encode(vm: { id: GUID }, network_adapters: [], hard_drives: [], role_added: false), '', 0
    )

    reply = client.new_vm_compound(name: 'vm1', path: 'C:\\VMs\\vm1', computer_name: 'NODE2')
    _kind, _, options = client.recorded_shells.last

    assert_equal GUID, reply[:vm][:id]
    assert_equal 'NODE2', options[:_target_computer]
    refute options[:_retryable], 'a retried create builds the machine twice'
  ensure
    Fog.unmock!
  end

  def test_the_mock_answers_from_its_fixture
    Fog.mock!
    mock = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test')

    reply = mock.new_vm_compound(name: 'vm1', path: 'C:\\VMs\\vm1')

    assert_equal 'mockvm9', reply[:vm][:name]
    refute reply[:role_added]
  ensure
    Fog.unmock!
  end
end
