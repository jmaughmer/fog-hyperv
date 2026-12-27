# frozen_string_literal: true

require 'test_helper'
require 'fog/json'
require 'fog/hyperv'
require 'fog/hyperv/compute/models/bios'
require 'fog/hyperv/compute/models/firmware'
require 'fog/hyperv/compute/models/network_adapter'
require 'fog/hyperv/compute/models/network_adapters'
require 'fog/hyperv/compute/models/network_adapter_vlan'
require 'fog/hyperv/compute/models/security'
require 'fog/hyperv/compute/models/hard_drive'
require 'fog/hyperv/compute/models/hard_drives'
require 'fog/hyperv/compute/models/dvd_drive'
require 'fog/hyperv/compute/models/dvd_drives'
require 'fog/hyperv/compute/models/vhd'
require 'fog/hyperv/utils/display_summary'
require 'fog/hyperv/compute/requests/get_vm_display_summary'
require 'fog/hyperv/compute/models/server'
class UnitVmDisplaySummaryTest < Minitest::Test
  # rubocop:disable Layout/EmptyLineBetweenDefs
  VM_ID = '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b'
  DISK = 'C:\VMs\web1\disk.vhdx'
  class RecordingClient < Fog::Hyperv::Compute::Real
    attr_reader :list_calls
    attr_accessor :verdict

    def initialize(options)
      @list_calls = []
      @verdict = '{}'
      super
    end

    private

    def connect(_endpoint = nil)
      @connection = Struct.new(:logger).new(Struct.new(:level).new(nil))
    end

    def run_cmdlist(commands, **options)
      @list_calls << [commands, options]
      Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(@verdict, '', 0)
    end
  end

  def client
    @client ||= RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
  end

  def answer
    Fog::JSON.encode(
      'firmware' => [{ 'SecureBoot' => 'On' }], 'network_adapters' => [{ 'Name' => 'eth0', 'MacAddress' => '00155D000101' }],
      'hard_drives' => [{ 'Id' => 'SCSI:0:0', 'Path' => DISK }],
      'vhds' => [{ 'Path' => DISK, 'Size' => 42 }]
    )
  end
  def test_the_whole_page_is_one_script_on_the_named_node
    client.verdict = answer
    reply = client.get_vm_display_summary(vm_id: VM_ID, computer_name: 'NODE2')

    assert_equal 1, client.list_calls.size, 'one shell, whatever the page shows'
    commands, options = client.list_calls.first

    assert_equal 1, commands.size, 'the legs joined into a single script'
    assert options[:skip_json], 'the script renders its own JSON'
    assert_equal 'NODE2', options[:target_computer]
    script = commands.first.first

    assert_includes script, "Get-VM -Id '#{VM_ID}'",
                    'Get-VM answers to -Id, not -VMId; a typo buys the doomed batch shell plus the lazy reads it exists to avoid'
    assert_includes script, 'Get-VMFirmware'
    assert_includes script, 'Get-VMNetworkAdapter'
    assert_includes script, 'Get-VMHardDiskDrive'
    assert_includes script, 'Get-VHD -Path $fogD.Path', 'the disk reads ride the drive paths'
    assert_equal [{ secure_boot: 'On' }], reply[:firmware]
    assert_equal DISK, reply[:hard_drives].first[:path]
  end
  def test_the_checkpoint_count_leg_rides_the_same_batch
    client.verdict = Fog::JSON.encode('hard_drives' => [{ 'Id' => 'SCSI:0:0', 'Path' => DISK }], 'checkpoint_count' => 3)
    reply = client.get_vm_display_summary(vm_id: VM_ID)
    script = client.list_calls.first[0].first.first

    assert_includes script, 'Get-VMSnapshot',
                    'the count leg is the snapshot read — the same shell the page already pays'
    assert_includes script, 'checkpoint_count = $fogCkptCount'
    assert_equal 3, reply[:checkpoint_count]
  end
  def test_a_bios_machine_is_asked_the_bios_question
    client.verdict = answer
    client.get_vm_display_summary(vm_id: VM_ID, bios: true)
    script = client.list_calls.first.first.first.first

    assert_includes script, 'Get-VMBios'
    refute_includes script, 'Get-VMFirmware'
  end
  def test_the_projections_are_the_models_own_fields
    client.verdict = answer
    client.get_vm_display_summary(vm_id: VM_ID)
    script = client.list_calls.first.first.first.first

    assert_includes script, "'SecureBoot'", 'the firmware leg projects what the model holds'
    assert_includes script, "'MacAddress'"
    refute_includes script, "'VlanSetting'", 'the nested VLAN row is not serializable in a batch'
  end

  def test_drive_projection_excludes_form_and_scvmm_only_fields
    client.verdict = answer
    client.get_vm_display_summary(vm_id: VM_ID)

    script = client.list_calls.first.first.first.first
    drive_projection = script[/Get-VMHardDiskDrive.*?Select-Object -Property ([^)]+)/m, 1]

    refute_nil drive_projection
    %w[DiskType Bus Lun Size].each do |field|
      refute_includes drive_projection, "'#{field}'"
    end
    assert_includes drive_projection, "'ControllerType'"
  end

  # The VLAN and security legs ride the SAME batch: each adapter object is
  # asked for its own VLAN row (the batch pairs them at construction — the
  # row's identity shape is unmeasurable otherwise), and the security row is
  # asked only of a generation 2 machine.
  def test_the_vlan_and_security_legs_ride_the_same_batch
    client.verdict = answer
    client.get_vm_display_summary(vm_id: VM_ID)
    script = client.list_calls.first.first.first.first

    assert_includes script, 'Get-VMNetworkAdapterVlan', 'the per-adapter VLAN read rides the batch'
    assert_includes script, "Add-Member -NotePropertyName 'adapter_id'",
                    'every VLAN row carries the adapter it was read from'
    assert_includes script, 'Get-VMSecurity', 'the security read rides the batch'
    assert_includes script, '$fogVM.Generation -eq 2',
                    'a generation 1 machine is never asked for a security row it does not have'
  end
  def test_the_vlan_and_security_projections_are_the_models_own_fields
    client.verdict = answer
    client.get_vm_display_summary(vm_id: VM_ID)
    script = client.list_calls.first.first.first.first

    assert_includes script, "'OperationMode'", 'the VLAN leg projects what the VLAN model holds'
    assert_includes script, "'TpmEnabled'", 'the security leg projects what the Security model holds'
  end
  def test_an_identifier_that_is_not_a_guid_never_reaches_the_host
    assert_raises(ArgumentError) { client.get_vm_display_summary(vm_id: 'web1') }
    assert_empty client.list_calls
  end
  def test_a_failed_batch_raises_instead_of_answering_less
    client.verdict = Fog::JSON.encode('error' => 'VirtualMachineNotSupportedException')
    error = assert_raises(Fog::Hyperv::Errors::ServiceError) { client.get_vm_display_summary(vm_id: VM_ID) }
    assert_includes error.message, 'VirtualMachineNotSupportedException'
  end
  def test_an_unanswerable_batch_is_refused_for_every_shape
    out = ->(body) { Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(body, '', 0) }

    assert_raises(Fog::Hyperv::Errors::ServiceError) { Fog::Hyperv::Utils::DisplaySummary.decode(out.call('')) }
    assert_raises(Fog::Hyperv::Errors::ServiceError) { Fog::Hyperv::Utils::DisplaySummary.decode(out.call('not json')) }
    assert_raises(Fog::Hyperv::Errors::ServiceError) { Fog::Hyperv::Utils::DisplaySummary.decode(out.call('{}')) }
    assert_raises(Fog::Hyperv::Errors::ServiceError) { Fog::Hyperv::Utils::DisplaySummary.decode(out.call('[1, 2]')) }
    assert_raises(Fog::Hyperv::Errors::ServiceError) { Fog::Hyperv::Utils::DisplaySummary.decode(out.call('42')) }
  end

  class FakeService
    attr_reader :calls
    attr_accessor :reply, :batch_error, :collection_error, :reload_reply

    def scvmm?
      @scvmm
    end

    def initialize(scvmm: false)
      @scvmm = scvmm
      @calls = []
    end

    def get_vm_display_summary(**options)
      @calls << [:batch, options]
      raise @batch_error if @batch_error

      @reply
    end

    def method_missing(name, **options)
      return super unless %i[get_scvmm_vm_display_summary get_scvmm_vm get_vm].include?(name)

      @calls << [name, options]
      name == :get_scvmm_vm_display_summary ? @reply : (@reload_reply || { id: VM_ID })
    end

    def respond_to_missing?(name, _include_private = false)
      %i[get_scvmm_vm_display_summary get_scvmm_vm get_vm].include?(name) || super
    end

    def network_adapters(filters)
      error = @collection_error
      @collection_error = nil
      raise error if error

      Fog::Hyperv::Compute::NetworkAdapters.new(filters.merge(service: self))
    end

    def hard_drives(filters)
      Fog::Hyperv::Compute::HardDrives.new(filters.merge(service: self))
    end

    def dvd_drives(filters)
      Fog::Hyperv::Compute::DvdDrives.new(filters.merge(service: self))
    end
  end

  def build_server(generation: :UEFI, scvmm: false)
    @service = FakeService.new(scvmm: scvmm)
    @service.reply = { vm: { id: VM_ID }, firmware: [{ secure_boot: 'On' }],
                       network_adapters: [{ name: 'eth0', mac_address: '00155D000101' }],
                       hard_drives: [{ id: 'SCSI:0:0', path: DISK }], vhds: [{ path: DISK.downcase, size: 42 }] }
    Fog::Hyperv::Compute::Server.new(
      service: @service, id: VM_ID, name: 'web1', computer_name: 'NODE1',
      generation: generation, path: 'C:\VMs\web1'
    )
  end
  def test_one_read_hydrates_every_section_the_page_walks
    server = build_server

    assert server.load_display_summary!
    assert_equal :On, server.firmware.secure_boot, 'the answer rode the model, enums and all'
    assert_equal ['eth0'], server.network_adapters.map(&:name)
    assert_equal 42, server.hard_drives.first.vhd.size, 'the VHD rode the path match, case-insensitively'
    assert_equal [[:batch, { vm_id: VM_ID, computer_name: 'NODE1', bios: false }]], @service.calls,
                 'and the page never dialed again'
  end
  def test_public_calls_share_one_shell_and_unplaced_scvmm_hydrates
    %i[direct scvmm].each do |mode|
      server = build_server(scvmm: mode == :scvmm)
      verb = mode == :scvmm ? :get_scvmm_vm_display_summary : :batch

      2.times { assert server.load_display_summary! }
      assert_equal 1, @service.calls.count { |call,| call == verb }, "#{mode} calls share one shell"
      server.reload

      assert server.load_display_summary!
      assert_equal 2, @service.calls.count { |call,| call == verb }, "#{mode} reload re-hydrates"
    end

    @service.reply = { vm: { id: nil, scvmm_id: VM_ID }, network_adapters: [{ name: 'unplaced' }] }
    unplaced = Fog::Hyperv::Compute::Server.new(service: @service, scvmm_id: VM_ID)

    assert unplaced.load_display_summary!

    assert_equal VM_ID, @service.calls.last.last[:id]
    assert_equal ['unplaced'], unplaced.network_adapters.map(&:name)

    refute Fog::Hyperv::Compute::Server.new(service: @service).load_display_summary!
  end
  def test_direct_failed_association_hydration_is_retried
    assert_failed_association_hydration_retry(scvmm: false)
  end
  def test_scvmm_failed_association_hydration_is_retried
    assert_failed_association_hydration_retry(scvmm: true)
  end

  def assert_failed_association_hydration_retry(scvmm:)
    server = build_server(scvmm: scvmm)
    @service.collection_error = RuntimeError.new('collection hydration failed')
    verb = scvmm ? :get_scvmm_vm_display_summary : :batch

    refute server.load_display_summary!
    assert_empty server.associations
    assert server.load_display_summary!
    assert_equal ['eth0'], server.network_adapters.map(&:name)
    assert_equal 2, @service.calls.count { |call,| call == verb }
  end
  def test_direct_reload_replaces_display_content
    server = build_server
    @service.reply[:security] = { tpm_enabled: true }

    assert server.load_display_summary!
    @service.reply = { vm: { id: VM_ID }, firmware: [{ secure_boot: 'Off' }], network_adapters: [], hard_drives: [], vhds: [] }
    server.reload

    assert server.load_display_summary!
    assert_equal :Off, server.firmware.secure_boot
    assert_empty server.network_adapters
    assert_empty server.hard_drives
    assert_nil server.associations[:security]
  end
  def test_null_vmid_scvmm_reload_replaces_display_content_and_missing_sections
    server = build_server(scvmm: true)
    @service.reply.merge!(dvd_drives: [{ id: 'dvd-old', name: 'old-dvd' }], checkpoints_count: 1)

    assert server.load_display_summary!
    assert_equal ['old-dvd'], server.dvd_drives.map(&:name)
    @service.reload_reply = { id: nil, scvmm_id: VM_ID }
    @service.reply = { vm: { id: nil, scvmm_id: VM_ID }, network_adapters: nil }
    server.reload

    assert_nil server.id
    assert server.load_display_summary!
    assert_equal 2, @service.calls.count { |call,| call == :get_scvmm_vm_display_summary }
    assert_empty server.network_adapters
    assert_empty server.hard_drives
    assert_empty server.dvd_drives
    assert_nil server.checkpoint_count
  end

  def test_the_checkpoint_count_hydrates_and_an_absent_count_stays_nil
    server = build_server
    @service.reply[:checkpoint_count] = 2

    assert server.load_display_summary!
    assert_equal 2, server.checkpoint_count,
                 'the count rides the batch, so the show page gates its checkpoint card on it'
    plain = build_server

    assert plain.load_display_summary!
    assert_nil plain.checkpoint_count, 'a batch without the count answers nil — never a guessed zero'
  end

  def test_the_vlan_rows_hydrate_their_own_adapters
    server = build_server
    @service.reply[:network_adapters] = [
      { id: '11111111-1111-1111-1111-111111111111', name: 'eth0' }, { id: '22222222-2222-2222-2222-222222222222', name: 'eth1' }
    ]
    @service.reply[:vlans] = [{ adapter_id: '22222222-2222-2222-2222-222222222222', operation_mode: 'Access', access_vlan_id: 20 }]

    assert server.load_display_summary!
    first = server.network_adapters.first
    second = server.network_adapters.last

    assert_equal 20, second.vlan_setting.access_vlan_id, 'the row rode the adapter it was read from'
    assert_equal :Access, second.vlan_setting.operation_mode
    assert_nil first.associations[:vlan_setting], 'the adapter without a row stays lazy'
    refute_includes second.vlan_setting.attributes, :adapter_id,
                    'the pairing key is a batch stamp, never a model attribute'
  end

  def test_a_vlan_row_without_its_adapter_id_stays_out
    server = build_server
    @service.reply[:network_adapters] = [{ id: '11111111-1111-1111-1111-111111111111', name: 'eth0' }]
    @service.reply[:vlans] = [{ operation_mode: 'Access', access_vlan_id: 20 }]

    assert server.load_display_summary!
    assert_nil server.network_adapters.first.associations[:vlan_setting],
               'a row that cannot name its adapter hydrates nobody'
  end

  def test_the_security_row_hydrates_the_memo
    server = build_server
    @service.reply[:security] = { tpm_enabled: true, ksd_enabled: false }

    assert server.load_display_summary!
    assert server.security.tpm_enabled
    refute server.security.ksd_enabled
  end

  def test_a_gen_one_machine_never_hydrates_a_security_row
    server = build_server(generation: :BIOS)
    @service.reply[:security] = nil

    assert server.load_display_summary!
    assert_nil server.associations[:security], 'the batch answered no security row for a generation 1 machine'
  end

  def test_an_empty_security_row_stays_lazy
    server = build_server
    @service.reply[:security] = {}

    assert server.load_display_summary!
    assert_nil server.associations[:security]
  end

  def test_a_bios_machine_hydrates_the_bios_model
    server = build_server(generation: :BIOS)
    @service.reply[:firmware] = [{ boot_order: %w[CD IDE] }]

    assert server.load_display_summary!
    assert_kind_of Fog::Hyperv::Compute::Bios, server.firmware
    assert_equal [true], @service.calls.map { |c| c.last[:bios] }
  end

  def test_a_section_that_answered_nothing_stays_lazy
    server = build_server
    @service.reply[:firmware] = nil

    assert server.load_display_summary!
    assert_nil server.associations[:bios], 'the lazy firmware read is still the answer'
    assert_equal ['eth0'], server.network_adapters.map(&:name)
  end
  def test_a_batch_that_could_not_be_read_leaves_every_lazy_read_live
    server = build_server
    @service.batch_error = Fog::Hyperv::Errors::ServiceError.new('the display summary read answered nothing')

    refute server.load_display_summary!
    assert_nil server.associations[:bios]
    assert_raises(NoMethodError) { server.network_adapters.each { _1 } }
  end

  def test_a_machine_that_is_not_there_is_not_asked_about
    server = Fog::Hyperv::Compute::Server.new(service: FakeService.new)

    refute server.load_display_summary!
    assert_empty server.service.calls
  end

  # The SCVMM-only TPM field must never leak into a direct Hyper-V projection.
  def test_the_direct_wire_projections_exclude_the_scvmm_only_tpm_field
    server = build_server

    assert server.load_display_summary!
    server.reload

    reload_call = @service.calls.find { |call,| call == :get_vm }

    refute_nil reload_call
    refute_includes reload_call.last[:_return_fields], :tpm_enabled,
                    'Server#reload projects only the direct wire fields'
    assert_includes Fog::Hyperv::Compute::Server.wire_attributes, :name
    refute_includes Fog::Hyperv::Compute::Server.wire_attributes, :tpm_enabled
  end

  def test_the_vhd_wire_projections_use_the_model_wire_attributes
    refute_includes Fog::Hyperv::Compute::Vhd.wire_attributes,
                    Fog::Hyperv::Compute::Server::SCVMM_ONLY_ATTRIBUTES.first
  end

  def test_the_scvmm_server_tpm_enabled_reads_the_projected_attribute
    server = build_server(scvmm: true)
    server.attributes[:tpm_enabled] = true

    assert server.tpm_enabled, 'SCVMM mode reads the projected attribute, not the UEFI association'
    assert_empty server.associations, 'no security association is requested'
  end
  # rubocop:enable Layout/EmptyLineBetweenDefs
end
