# frozen_string_literal: true

require 'test_helper'
require 'fog/hyperv/compute/requests/new_scvmm_vm'
require 'fog/hyperv/compute/requests/set_scvmm_vm'
require_relative '../../support/recording_client'

# SCVMM parameter-set combinations: the cmdlet binder rejects parameter
# combinations, not just unknown names, and the live server answers the
# mismatch as an opaque "unable to process one or more of the provided
# cmdlet parameters" — so each rule below names the combination that fails
# on the wire, and the composed script must never carry it.
class UnitScvmmParameterSetsTest < Minitest::Test
  VM_ID = '416e49fd-28dd-413c-9743-aa3e69e4807d'
  DISK = { bus: 0, lun: 0, controller_type: 'SCSI', path: 'C:\\VMs',
           file_name: 'vm.vhdx', size: 16_777_216_000, storage_classification: 'lab-csv' }.freeze

  def setup
    @client = TestSupport::RecordingClient.new(
      hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
      hyperv_username: 'test', hyperv_password: 'test',
      hyperv_management_mode: :scvmm
    )
  end

  def answer(json)
    @client.exec_answer = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(json, '', 0)
  end

  def last_script
    @client.recorded_shells.last[1]
  end

  # The New-SCVirtualMachine call line (the children ride earlier lines).
  def create_line(script)
    script.lines.find { |line| line.include?('New-SCVirtualMachine ') }
  end

  def create(**kwargs)
    answer('{"vm": null, "job": null, "completed": false}')
    @client.new_scvmm_vm(name: 'vm', vm_host: 'node1.example.com', path: 'C:\\VMs', **kwargs)
    create_line(last_script)
  end

  def edit(**kwargs)
    answer('{"vm": null}')
    @client.set_scvmm_vm(id: VM_ID, **kwargs)
    last_script.lines.find { |line| line.include?('Set-SCVirtualMachine ') }
  end

  # --- dynamic memory: the bounds need -DynamicMemoryEnabled $true ---------

  def test_create_bounds_ride_only_with_dynamic_memory_on
    assert_includes create(dynamic_memory_enabled: true, memory_minimum: 512, memory_maximum: 8192),
                    '-DynamicMemoryMinimumMB 512'
    refute_includes create(dynamic_memory_enabled: false, memory_minimum: 512, memory_maximum: 8192),
                    '-DynamicMemoryMinimumMB'
    refute_includes create(memory_minimum: 512, memory_maximum: 8192), '-DynamicMemoryMinimumMB'
  end

  def test_edit_bounds_drop_only_when_dynamic_memory_turns_off
    assert_includes edit(dynamic_memory_enabled: true, memory_minimum: 512), '-DynamicMemoryMinimumMB 512'
    refute_includes edit(dynamic_memory_enabled: false, memory_minimum: 512), '-DynamicMemoryMinimumMB'
    assert_includes edit(memory_minimum: 512), '-DynamicMemoryMinimumMB 512',
                    'a bounds-only edit keeps them: the machine may already be dynamic'
  end

  # --- Secure Boot: Gen 2 and enabled only ----------------------------------

  def test_create_secure_boot_template_needs_enabled
    error = assert_raises(ArgumentError) do
      create(generation: 2, secure_boot_enabled: false, secure_boot_template: 'Microsoft Windows')
    end
    assert_includes error.message, 'secure_boot_template requires secure_boot_enabled'
  end

  def test_create_secure_boot_on_gen1_is_refused
    error = assert_raises(ArgumentError) { create(generation: 1, secure_boot_enabled: true) }
    assert_includes error.message, 'generation 2'
  end

  def test_create_secure_boot_template_rides_with_gen2_and_enabled
    assert_includes create(generation: 2, secure_boot_enabled: true,
                           secure_boot_template: 'Microsoft Windows'),
                    "-SecureBootTemplate 'Microsoft Windows'"
  end

  # --- disk classification: template creates only ---------------------------

  def test_create_disk_classification_rides_template_creates_only
    answer('{"vm": null, "job": null, "completed": false}')
    @client.new_scvmm_vm(name: 'vm', vm_host: 'node1.example.com', path: 'C:\\VMs', hard_drives: [DISK])

    refute_includes last_script, '-StorageClassification'
    answer('{"vm": null, "job": null, "completed": false}')
    @client.new_scvmm_vm(name: 'vm', vm_host: 'node1.example.com', path: 'C:\\VMs',
                         vm_template: 'lab-golden-template', hard_drives: [DISK])

    assert_includes last_script, '-StorageClassification $fogStorageClass'
  end

  # --- the create always names a placement ----------------------------------

  def test_create_always_carries_a_path
    assert_includes create, "-Path 'C:\\VMs'"
  end

  def test_create_without_a_path_uses_the_placement_prelude
    answer('{"vm": null, "job": null, "completed": false}')
    @client.new_scvmm_vm(name: 'vm', vm_host: 'node1.example.com')

    assert_includes create_line(last_script), '-Path $fogPath'
  end
end
