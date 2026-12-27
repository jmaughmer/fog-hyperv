# frozen_string_literal: true

require 'test_helper'
require 'json'
require 'tmpdir'
require 'fileutils'
require 'fog/hyperv/compute/models/network_adapter'
require_relative '../support/pwsh_transport'

# Runs every request built on run_cmdlist under pwsh, against the direct stand-in cmdlets.
# Each entry names the call and the cmdlets it must reach, in order, with what they bind.
class UnitDirectRequestsTest < Minitest::Test
  REQUESTS = File.expand_path('../../lib/fog/hyperv/compute/requests', __dir__)
  PRELUDE = File.read(File.join(__dir__, 'direct_stub_prelude.ps1')).freeze

  VM_ID = '416e49fd-28dd-413c-9743-aa3e69e4807d'
  DEVICE = 'a3b1c2d4-0000-4000-8000-000000000001'
  OTHER = 'a3b1c2d4-0000-4000-8000-000000000002'
  NIC = { vm_id: VM_ID, id: DEVICE }.freeze
  PATH = 'C:\\VMs\\web1\\disk.vhdx'
  ISO = 'C:\\boot-disks\\web1.iso'

  # Every read answers two rows, so a request that forgets to select its device is caught.
  ROWS = [{ 'Id' => DEVICE, 'Name' => 'first', 'Path' => '' }, { 'Id' => OTHER, 'Name' => 'second', 'Path' => '' }].freeze
  READS = %w[Get-VMNetworkAdapter Get-VMHardDiskDrive Get-VMDvdDrive Get-VMFloppyDiskDrive Get-VMComPort Get-VMSwitch
             Get-VMIntegrationService Get-VMKeyProtector Get-Cluster].freeze
  FIRMWARE = [{ 'SecureBoot' => 'On', 'SecureBootTemplate' => 'MicrosoftWindows', 'BootOrder' => [] }].freeze
  FIXTURES = READS.to_h { |cmdlet| [cmdlet, ROWS] }.merge(
    'Get-VM' => [{ 'Id' => VM_ID, 'Name' => 'web1', 'State' => 'Off', 'Generation' => 1 }],
    'Get-VMDvdDrive' => ROWS.map { |row| row.merge('Path' => ISO) },
    'Add-VMHardDiskDrive' => ROWS.first(1), 'Add-VMNetworkAdapter' => ROWS.first(1),
    'Get-ClusterGroup' => [{ 'VMId' => VM_ID, 'Name' => 'web1', 'GroupType' => 'VirtualMachine' }],
    'Get-VMFirmware' => FIRMWARE, 'Get-VMBios' => [{ 'StartupOrder' => %w[CD IDE] }],
    'Get-VMSecurity' => [{ 'TpmEnabled' => true }], 'Get-ClusterNode' => [{ 'Name' => 'node1' }],
    'Get-VMNetworkAdapterVlan' => [{ 'OperationMode' => 'Access', 'AccessVlanId' => 20 }]
  ).freeze

  VM = "Get-VM Id=#{VM_ID}".freeze
  ON_VM = "VM=#{VM_ID}".freeze
  ON_NIC = "VMNetworkAdapter=#{DEVICE}".freeze
  SYNC = 'Update-ClusterVirtualMachineConfiguration'
  READ_NIC = "Get-VMNetworkAdapter #{ON_VM}".freeze

  CALLS = {
    add_vm_dvd_drive: [{ vm_id: VM_ID, controller_number: 1 }, [VM, "Add-VMDvdDrive ControllerNumber=1 Passthru=True #{ON_VM}"]],
    add_vm_hard_disk_drive: [{ vm_id: VM_ID, path: PATH },
                             [VM, "Add-VMHardDiskDrive ErrorAction=Stop Passthru=True Path=#{PATH} #{ON_VM}", SYNC]],
    add_vm_network_adapter: [{ vm_id: VM_ID, switch_name: 'sw0', is_legacy: false },
                             [VM, "Add-VMNetworkAdapter ErrorAction=Stop IsLegacy=False Passthru=True SwitchName=sw0 #{ON_VM}", SYNC]],
    attach_vm_boot_dvd: [{ vm_id: VM_ID, path: ISO },
                         [VM, "Get-VMDvdDrive #{ON_VM}", "Set-VMDvdDrive ErrorAction=Stop Path=#{ISO} VMDvdDrive=#{DEVICE}",
                          "Set-VMBios StartupOrder=CD,IDE #{ON_VM}", SYNC]],
    connect_vm_network_adapter: [{ **NIC, switch_name: 'sw0' },
                                 [VM, READ_NIC, "Connect-VMNetworkAdapter SwitchName=sw0 #{ON_NIC}"]],
    convert_vm_network_adapter: [NIC, [VM, READ_NIC]],
    disable_vm_integration_service: [{ vm_id: VM_ID, name: 'VSS' }, [VM, "Disable-VMIntegrationService Name=VSS #{ON_VM}"]],
    disable_vm_tpm: [{ vm_id: VM_ID }, [VM, "Disable-VMTPM #{ON_VM}"]],
    disconnect_vm_network_adapter: [NIC, [VM, READ_NIC, "Disconnect-VMNetworkAdapter #{ON_NIC}"]],
    eject_vm_dvd_drive: [{ vm_id: VM_ID, id: DEVICE },
                         [VM, "Get-VMDvdDrive #{ON_VM}", "Set-VMDvdDrive ErrorAction=Stop Path=$null VMDvdDrive=#{DEVICE}", SYNC]],
    enable_vm_integration_service: [{ vm_id: VM_ID, name: 'VSS' }, [VM, "Enable-VMIntegrationService Name=VSS #{ON_VM}"]],
    enable_vm_tpm: [{ vm_id: VM_ID }, [VM, "Enable-VMTPM #{ON_VM}"]],
    get_cluster_node: [{ id: DEVICE }, ['Get-Cluster', "Get-ClusterNode InputObject=#{DEVICE}"]],
    get_vm_bios: [{ vm_id: VM_ID }, [VM, "Get-VMBios #{ON_VM}"]],
    get_vm_com_port: [{ vm_id: VM_ID, id: DEVICE }, [VM, "Get-VMComPort #{ON_VM}"]],
    get_vm_dvd_drive: [{ vm_id: VM_ID, id: DEVICE }, [VM, "Get-VMDvdDrive #{ON_VM}"]],
    get_vm_firmware: [{ vm_id: VM_ID }, [VM, "Get-VMFirmware #{ON_VM}"]],
    get_vm_floppy_disk_drive: [{ vm_id: VM_ID, id: DEVICE }, [VM, "Get-VMFloppyDiskDrive #{ON_VM}"]],
    get_vm_hard_disk_drive: [{ vm_id: VM_ID, id: DEVICE }, [VM, "Get-VMHardDiskDrive #{ON_VM}"]],
    get_vm_integration_service: [{ vm_id: VM_ID }, [VM, "Get-VMIntegrationService #{ON_VM}"]],
    get_vm_key_protector: [{ vm_id: VM_ID }, [VM, "Get-VMKeyProtector #{ON_VM}"]],
    get_vm_network_adapter: [NIC, [VM, READ_NIC]],
    get_vm_network_adapter_vlan: [NIC, [VM, READ_NIC, "Get-VMNetworkAdapterVlan #{ON_NIC}"]],
    get_vm_security: [{ vm_id: VM_ID }, [VM, "Get-VMSecurity #{ON_VM}"]],
    remove_cluster_virtual_machine_role: [{ id: VM_ID, expected_node: 'node1' }, %w[Get-ClusterGroup Remove-ClusterGroup]],
    remove_vm: [{ id: VM_ID }, [VM, "Remove-VM Force=True #{ON_VM}"]],
    remove_vm_dvd_drive: [{ vm_id: VM_ID, id: DEVICE },
                          [VM, "Get-VMDvdDrive #{ON_VM}", "Remove-VMDvdDrive VMDvdDrive=#{DEVICE}"]],
    remove_vm_hard_disk_drive: [{ vm_id: VM_ID, id: DEVICE },
                                [VM, "Get-VMHardDiskDrive #{ON_VM}",
                                 "Remove-VMHardDiskDrive ErrorAction=Stop VMHardDiskDrive=#{DEVICE}", SYNC]],
    remove_vm_network_adapter: [NIC, [VM, READ_NIC, "Remove-VMNetworkAdapter ErrorAction=Stop #{ON_NIC}", SYNC]],
    remove_vm_switch: [{ id: DEVICE }, ['Get-VMSwitch', "Remove-VMSwitch Force=True VMSwitch=#{DEVICE}"]],
    rename_vm_network_adapter: [{ **NIC, new_name: 'lan' },
                                [VM, READ_NIC, "Rename-VMNetworkAdapter NewName=lan #{ON_NIC}"]],
    rename_vm_switch: [{ id: DEVICE, new_name: 'lan' }, ['Get-VMSwitch', "Rename-VMSwitch NewName=lan VMSwitch=#{DEVICE}"]],
    restart_vm: [{ id: VM_ID }, [VM, "Restart-VM Force=True #{ON_VM}"]],
    set_vm: [{ id: VM_ID, notes: 'x' }, [VM, 'Set-VM Notes=x Passthru=True']],
    set_vm_bios: [{ vm_id: VM_ID, startup_order: %w[CD IDE] }, [VM, "Set-VMBios Passthru=True StartupOrder=CD,IDE #{ON_VM}"]],
    set_vm_com_port: [{ vm_id: VM_ID, id: DEVICE, path: '\\\\.\\pipe\\a' },
                      [VM, "Get-VMComPort #{ON_VM}", "Set-VMComPort Passthru=True Path=\\\\.\\pipe\\a VMComPort=#{DEVICE}"]],
    set_vm_dvd_drive: [{ vm_id: VM_ID, id: DEVICE, controller_number: nil, to_controller_number: 1 },
                       [VM, "Get-VMDvdDrive #{ON_VM}", "Set-VMDvdDrive ToControllerNumber=1 VMDvdDrive=#{DEVICE}",
                        "Get-VMDvdDrive #{ON_VM}"]],
    set_vm_firmware: [{ vm_id: VM_ID, enable_secure_boot: 'On' }, [VM, 'Set-VMFirmware EnableSecureBoot=On Passthru=True']],
    set_vm_floppy_disk_drive: [{ vm_id: VM_ID, id: DEVICE, path: 'C:\\a.vfd' },
                               [VM, "Get-VMFloppyDiskDrive #{ON_VM}",
                                "Set-VMFloppyDiskDrive Passthru=True Path=C:\\a.vfd VMFloppyDiskDrive=#{DEVICE}"]],
    set_vm_hard_disk_drive: [{ vm_id: VM_ID, id: DEVICE, path: PATH },
                             [VM, "Get-VMHardDiskDrive #{ON_VM}",
                              "Set-VMHardDiskDrive Passthru=True Path=#{PATH} VMHardDiskDrive=#{DEVICE}"]],
    set_vm_key_protector: [{ vm_id: VM_ID, new_local_key_protector: true },
                           [VM, 'Set-VMKeyProtector NewLocalKeyProtector=True']],
    set_vm_network_adapter: [{ **NIC, static_mac_address: '00155D0A0B0C' },
                             [VM, READ_NIC, "Set-VMNetworkAdapter Passthru=True StaticMacAddress=00155D0A0B0C #{ON_NIC}"]],
    set_vm_network_adapter_vlan: [{ **NIC, access: true, vlan_id: 20 },
                                  [VM, READ_NIC, "Set-VMNetworkAdapterVlan Access=True Adapter=#{DEVICE} Passthru=True VlanId=20"]],
    set_vm_security: [{ vm_id: VM_ID, encrypt_state_and_vm_migration_traffic: false },
                      [VM, 'Set-VMSecurity EncryptStateAndVmMigrationTraffic=False Passthru=True']],
    set_vm_switch: [{ id: DEVICE, notes: 'x' }, ['Get-VMSwitch', "Set-VMSwitch Notes=x Passthru=True VMSwitch=#{DEVICE}"]],
    start_vm: [{ id: VM_ID }, [VM, "Start-VM #{ON_VM}"]],
    stop_vm: [{ id: VM_ID, turn_off: true }, [VM, "Stop-VM Force=True TurnOff=True #{ON_VM}"]]
  }.freeze

  def setup
    require_pwsh!(TestSupport::PwshTransport.pwsh)
    @workspace = Dir.mktmpdir('direct-requests')
    @call_log = File.join(@workspace, 'calls.log')
    fixtures = File.join(@workspace, 'fixtures.json')
    File.write(fixtures, JSON.generate(FIXTURES))
    File.write(@call_log, '')
    env = { 'HV_SCVMM_FIXTURES' => fixtures, 'HV_SCVMM_CALLLOG' => @call_log, 'COMPUTERNAME' => 'node1' }
    @transport = TestSupport::PwshTransport.new(PRELUDE, env)
    @client = TestSupport::PwshClient.new(@transport)
  end

  def teardown
    FileUtils.remove_entry(@workspace) if @workspace
  end

  def self.on_run_cmdlist
    Dir[File.join(REQUESTS, '*.rb')].select { |file| File.read(file).match?(/run_(vm_)?cmdlist/) }
                                    .map { |file| File.basename(file, '.rb').to_sym }
  end

  on_run_cmdlist.each { |request| require "fog/hyperv/compute/requests/#{request}" }

  def test_every_request_on_run_cmdlist_is_run
    assert_empty self.class.on_run_cmdlist - CALLS.keys
  end

  CALLS.each do |request, (options, expected)|
    define_method("test_#{request}_reaches_the_cmdlets_with_its_arguments") do
      @client.public_send(request, **options)
      made = File.read(@call_log).lines.map(&:chomp)

      assert_equal 1, @transport.scripts.size, 'one call is one shell'
      assert_empty made.grep(/#{OTHER}/), 'the other device was touched'
      expected.each do |call|
        index = made.index { |line| line == call || line.start_with?("#{call} ") }

        assert index, "missing #{call.inspect} in #{made.inspect}"
        made = made.drop(index + 1)
      end
    end
  end

  # The filter the device requests carry, and the decode of what comes back.
  def test_a_device_read_answers_only_the_device_it_names
    assert_equal DEVICE, @client.get_vm_network_adapter(**NIC)[:id]
    assert_equal 2, @client.get_vm_network_adapter(vm_id: VM_ID).size
  end

  def test_a_machine_that_is_not_there_is_an_error
    assert_raises(Fog::Hyperv::Errors::PSError) { @client.get_vm_bios(vm_id: OTHER) }
  end
end
