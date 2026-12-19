# frozen_string_literal: true

require 'test_helper'
require 'json'
require_relative '../support/recording_client'

# The parameter contract gate: every SCVMM request composes its script, and every
# SCVMM cmdlet call it composes must ride parameters the live module actually
# carries — the table dumped from the VMM server itself (the Stage 0 probe,
# test/powershell/scvmm_cmdlet_params.json). A flag the binder rejects fails
# here, before the wire ever sees it; a cmdlet the module does not carry fails
# louder. The extraction runs on the REAL composed envelope (the preamble and
# the connection included), so the gate covers every script the client ships.
class UnitScvmmParamContractTest < Minitest::Test
  PARAMS = JSON.parse(File.read(File.join(__dir__, 'scvmm_cmdlet_params.json'))).freeze
  # The builder excluded common parameters from every set; the extraction
  # skips them on the script side too, or -ErrorAction alone would fail all.
  COMMON = %w[verbose debug erroraction warningaction informationaction
              errorvariable warningvariable informationvariable outvariable
              outbuffer pipelinevariable].freeze
  SC_CMDLET = /\b((?:Get|Set|New|Remove|Resize|Expand|Add|Grant|Revoke|Move|Start|Stop|Reset|Read)-SC[A-Za-z]+)\b/

  VM_ID = '416e49fd-28dd-413c-9743-aa3e69e4807d'
  SCVMM_ID = '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709'
  NIC_ID = '3a4b5c6d-7e8f-4091-a2b3-c4d5e6f70819'
  DISK_ID = '5c6d7e8f-9a0b-41c2-d3e4-f5a6b7c8d9e0'
  JOB_ID = '9e8d7c6b-5a49-4837-2c1b-0a9f8e7d6c5b'
  HOST = 'hv-host01.example.com'
  PATH = 'C:\ClusterStorage\Volume1\VirtualMachines'
  SET_FLAGS = PARAMS.transform_values { |sets| sets.values.flatten.map(&:downcase).uniq }.freeze

  def setup
    @client = TestSupport::RecordingClient.new(
      hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
      hyperv_username: 'test', hyperv_password: 'test',
      hyperv_management_mode: :scvmm
    )
    @client.exec_answer = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('{}', '', 0)
  end

  def test_the_read_surface_composes_only_real_parameters
    assert_no_violations('reads') do |c|
      c.get_scvmm_server_info
      c.get_scvmm_fabric
      c.get_scvmm_vm(id: VM_ID)
      c.get_scvmm_vm(id: nil)
      c.get_scvmm_vm(name: 'vm-1')
      c.get_scvmm_vm(id: VM_ID, scvmm_id: SCVMM_ID)
      c.get_scvmm_vm_display_summary(id: VM_ID)
      c.get_scvmm_job(id: JOB_ID)
      c.get_scvmm_vm_states
      c.get_scvmm_vm_network_adapters
      c.get_scvmm_vm_checkpoints(id: VM_ID)
    end
  end

  def test_the_create_composes_only_real_parameters
    disks = [{ bus: 0, lun: 1, controller_type: 'SCSI', path: PATH,
               file_name: 'disk1.vhdx', size: 134_217_728, storage_classification: 'sc-1' }]
    nics = [{ vm_network: 'net-1', vm_subnet: 'sub-1', port_classification: 'pc-1' }]
    assert_no_violations('create') do |c|
      c.new_scvmm_vm(name: 'vm-blank', vm_host: HOST, path: PATH, cloud: 'cloud-1',
                     host_group: 'group-1', hardware_profile: 'profile-1', generation: 2,
                     secure_boot_template: 'Microsoft Windows', secure_boot_enabled: true,
                     description: 'created by the contract gate', memory: 4_294_967_296,
                     cpu_count: 2, network_adapters: nics, hard_drives: disks)
      c.new_scvmm_vm(name: 'vm-clone', vm_template: 'template-1', path: PATH,
                     vm_host: '', cloud: 'cloud-1', hard_drives: disks)
      c.new_scvmm_vm(name: 'vm-rated', path: PATH, cloud: 'cloud-1', hard_drives: disks)
    end
  end

  def test_the_edit_and_power_verbs_compose_only_real_parameters
    assert_no_violations('edit+power') do |c|
      c.set_scvmm_vm(id: VM_ID, name: 'vm-renamed', description: 'cleared later',
                     memory: 2_147_483_648, cpu_count: 4, cloud: 'cloud-1',
                     secure_boot_enabled: false)
      c.remove_scvmm_vm(id: VM_ID, force: true, delete_vhd: true)
      c.remove_scvmm_vm_checkpoint(id: VM_ID, checkpoint_id: '9c1e4f2a-3b4c-4d5e-8f90-a1b2c3d4e5f6')
      c.start_scvmm_vm(id: VM_ID)
      c.stop_scvmm_vm(id: VM_ID, turn_off: true)
      c.restart_scvmm_vm(id: VM_ID)
      c.refresh_scvmm_vm(id: VM_ID)
    end
  end

  def test_the_nic_verbs_compose_only_real_parameters
    assert_no_violations('nic') do |c|
      c.add_scvmm_vm_network_adapter(id: VM_ID, vm_network: 'net-1', vm_subnet: 'sub-1',
                                     logical_network: 'lnd-1', port_classification: 'pc-1',
                                     vlans_enabled: true, vlan_id: 10,
                                     mac_address: '00155D0A0B0C', mac_address_type: 'Static')
      c.set_scvmm_vm_network_adapter(id: VM_ID, network_adapter_id: NIC_ID,
                                     vm_network: 'net-1', vlans_enabled: false, vlan_id: 0,
                                     mac_address_type: 'Dynamic')
      c.remove_scvmm_vm_network_adapter(id: VM_ID, network_adapter_id: NIC_ID)
      c.grant_scvmm_mac_address(id: VM_ID, network_adapter_id: NIC_ID, mac_address_pool: 'pool-1')
      c.grant_scvmm_ip_address(id: VM_ID, network_adapter_id: NIC_ID,
                               ip_address_pool: 'pool-1', ip_address: '192.0.2.10')
      c.revoke_scvmm_ip_address(id: VM_ID, network_adapter_id: NIC_ID, ip_address: '192.0.2.10')
    end
  end

  def test_the_disk_verbs_compose_only_real_parameters
    assert_no_violations('disks') do |c|
      c.add_scvmm_vm_hard_disk_drive(id: VM_ID, bus: 0, lun: 1, path: PATH,
                                     file_name: 'disk2.vhdx', size: 257_698_037_760,
                                     controller_type: 'SCSI', storage_classification: 'sc-1')
      c.add_scvmm_vm_hard_disk_drive(id: VM_ID, bus: 0, lun: 0, size: 134_217_728,
                                     file_name: 'disk3.vhdx')
      c.remove_scvmm_vm_hard_disk_drive(id: VM_ID, hard_disk_drive_id: DISK_ID)
      c.expand_scvmm_vm_hard_disk_drive(id: VM_ID, hard_disk_drive_id: DISK_ID,
                                        size: 8_589_934_592, scvmm_id: SCVMM_ID)
    end
  end

  def test_the_device_edit_composes_only_real_parameters
    assert_no_violations('devices') do |c|
      c.edit_scvmm_vm_devices(
        id: VM_ID, scvmm_id: SCVMM_ID, storage_classification: 'sc-1',
        network_adapters: [
          { action: 'remove', network_adapter_id: JOB_ID, revoke_ip_addresses: ['192.0.2.10'] },
          { action: 'set', network_adapter_id: NIC_ID, vm_network: 'net-1', vm_subnet: 'sub-1', port_classification: 'pc-1',
            vlans_enabled: true, vlan_id: 10, mac_address: '00155D0A0B0C' },
          { action: 'add', vm_network: 'net-1', mac_address_pool: 'pool-1',
            ipv4_address_pool: 'pool-4', ip_address: '192.0.2.10', ipv6_address_pool: 'pool-6' }
        ],
        hard_drives: [
          { action: 'remove', hard_disk_drive_id: DISK_ID },
          { action: 'expand', hard_disk_drive_id: VM_ID, size: 8_589_934_592 },
          { action: 'add', bus: 0, lun: 2, controller_type: 'SCSI', path: PATH, file_name: 'disk4.vhdx', size: 134_217_728 }
        ]
      )
    end
  end

  # The default pool and the host group resolve the MAC pool in two different ways.
  def test_the_finisher_composes_only_real_parameters
    finish = {
      id: VM_ID, scvmm_id: SCVMM_ID, cloud: 'cloud-1', avoid_macs: ['00155D0A0B0D'], existing_adapter_ids: [NIC_ID],
      preferred_owners: [HOST], dynamic_memory_enabled: true, memory_minimum: 1024, memory_maximum: 4096,
      highly_available: true, start: true,
      network_adapters: [
        { mac_address: '00155D0A0B0C', mac_address_pool: 'pool-1', vlan_id: 10, ipv4_address_pool: 'pool-4',
          ip_address: '192.0.2.10', ipv6_address_pool: 'pool-6', ip6_address: '2001:db8::10' },
        { mac_address_pool: 'pool-1', ipv4_address_pool: 'pool-4' }
      ]
    }
    assert_no_violations('finish') do |c|
      c.finish_scvmm_vm(**finish, default_mac_pool: 'pool-1')
      c.finish_scvmm_vm(**finish, host_group: 'group-1')
    end
  end

  # The settings call passes its parameters in a hashtable, so the gate must read that too.
  def test_the_gate_reads_parameters_passed_in_a_hashtable
    script = "$fogSplat['HighlyAvailable'] = $true\n$fogSplat['CPUCount'] = 2\n" \
             '$null = Set-SCVirtualMachine -VM $fogVM @fogSplat'

    assert_equal [['Set-SCVirtualMachine', %w[vm highlyavailable cpucount]]], calls_in(script)
  end

  def test_every_scvmm_request_is_in_this_file
    requests = Dir[File.expand_path('../../lib/fog/hyperv/compute/requests/*scvmm*.rb', __dir__)]
               .map { |path| File.basename(path, '.rb') }
    source = File.read(__FILE__)

    refute_empty requests
    assert_empty requests.reject { |request| source.match?(/\bc\.#{request}\b/) },
                 'these requests never pass through the parameter gate'
  end

  private

  # The gate's one assertion shape: compose, extract, compare. A violation
  # names the verb family, the cmdlet, and the missing flag — the whole set
  # rides in ONE failure so a RED run reads like a checklist.
  def assert_no_violations(family)
    @client.recorded_shells.clear
    yield @client
    violations = []
    @client.recorded_shells.each do |entry|
      calls_in(entry[1]).each do |cmdlet, flags|
        sets = PARAMS[cmdlet]
        if sets.nil?
          violations << "#{family}: #{cmdlet} is absent from the SCVMM 2025 parameter table"
          next
        end
        unknown = flags - SET_FLAGS.fetch(cmdlet)
        unknown.each { |flag| violations << "#{family}: #{cmdlet} has no -#{flag} on any parameter set" }
        next if unknown.any? || sets.values.any? { |set| (flags - set.map(&:downcase)).empty? }

        violations << "#{family}: no single parameter set of #{cmdlet} takes -#{flags.join(' -')} together"
      end
    end

    assert_empty violations, violations.join("\n")
  end

  # The composed scripts carry quoted values that could read as flags or pipe
  # boundaries; the quoted spans come out before the extraction runs. One
  # cmdlet call per segment: the call's flags stop at the first pipe,
  # semicolon, or newline — every composed call is one statement per line.
  def calls_in(script)
    stripped = script.gsub(/'(?:[^']|'')*'/, "''").gsub(/"[^"]*"/, '""')
    calls = []
    pos = 0
    while (match = SC_CMDLET.match(stripped, pos))
      segment = (stripped[match.end(0)..] || '').split(/[|;\n]/, 2).first.to_s
      flags = segment.scan(/-([A-Z][A-Za-z0-9]*)/).flatten
      segment.scan(/@([A-Za-z]\w*)/).flatten.each do |table|
        flags.concat(script.scan(/\$#{table}\['(\w+)'\]\s*=/).flatten)
      end
      flags = flags.map(&:downcase).uniq - COMMON
      calls << [match[1], flags]
      pos = match.end(0)
    end
    calls
  end
end
