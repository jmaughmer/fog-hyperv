# frozen_string_literal: true

require 'test_helper'

# The Mock/Real parity leg of the fog minors wave. The mocked reads filtered
# on keys the models never send (vm_name), truncated multi-item VMs to their
# first item, answered [] where Real answers nil, and crashed when a caller
# named both filters at once — every one a behaviour the Real path never
# produces. The hard-drive fixture also carried a NESTED array (a machine's
# drives wrapped in one more array), which crashed every mocked hard-drive
# read inside the field projection; it is now three flat drive objects, and
# mockvm2's two drives are the suite's proof that an unfiltered read answers
# every item of a multi-item machine.
class UnitMockParityTest < Minitest::Test
  VM1 = '416e49fd-28dd-413c-9743-aa3e69e4807d'
  VM2 = '20ff7fe3-fd54-425c-aa97-fbf3c2e7a868'
  MANAGEMENT_VM_ID = '00000000-0000-0000-0000-000000000000'

  def setup
    Fog.mock!
    @client = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test')
  end

  def teardown
    Fog.unmock!
  end

  # --- firmware: the filter key is the one Real requires ---------------------

  def test_the_firmware_mock_filters_on_the_vm_id_real_requires
    # The old filter compared against args[:vm_name] — a key no model sends —
    # and crashed on the nil it found there.
    firmware = @client.get_vm_firmware(vm_id: VM2)

    refute_nil firmware, 'the fixture carries this VM'
    assert_equal VM2, firmware[:vm_id]
  end

  def test_the_firmware_mock_still_demands_the_vm_id
    assert_raises(ArgumentError) { @client.get_vm_firmware }
  end

  # --- network adapters: the vm_id filter, the management row, and no truncation

  def test_the_adapter_mock_answers_the_vms_adapters
    adapter = @client.get_vm_network_adapter(vm_id: VM1)

    refute_nil adapter, 'the old vm_name filter crashed on the nil it found'
    assert_equal VM1, adapter[:vm_id]
  end

  def test_the_adapter_mock_answers_the_management_row
    adapter = @client.get_vm_network_adapter(management_os: true)

    assert_equal MANAGEMENT_VM_ID, adapter[:vm_id]
    assert adapter[:is_management_os]
  end

  def test_the_adapter_mock_narrows_by_the_adapter_identity_when_named
    all = @client.get_vm_network_adapter(all: true)
    wanted = all.find { |i| i[:vm_id] == VM1 }

    narrowed = @client.get_vm_network_adapter(vm_id: VM1, id: wanted[:id])

    assert_equal wanted[:id], narrowed[:id]
  end

  def test_an_unknown_vm_answers_no_adapter
    assert_nil @client.get_vm_network_adapter(vm_id: '99999999-9999-9999-9999-999999999999')
  end

  # --- hard drives: the flattened fixture and the multi-drive read ------------

  def test_an_unfiltered_hard_drive_read_answers_every_drive_of_the_vm
    # mockvm2 carries two drives in the fixture; the old .find answered one,
    # and the nested-array fixture crashed the read before it got there.
    drives = @client.get_vm_hard_disk_drive(vm_id: VM2)

    assert_equal 2, drives.size, 'a multi-disk machine is not truncated to its first disk'
    assert(drives.all? { |d| d[:vm_id] == VM2 })
  end

  def test_a_single_drive_vm_answers_one_bare_row
    drive = @client.get_vm_hard_disk_drive(vm_id: VM1)

    assert_equal 'C:\\Hyper-V\\VirtualHardDisks\\mockvm1.vhdx', drive[:path]
  end

  def test_the_hard_drive_mock_narrows_by_the_drive_identity_when_named
    first = @client.get_vm_hard_disk_drive(vm_id: VM1)
    narrowed = @client.get_vm_hard_disk_drive(vm_id: VM1, id: first[:id])

    assert_equal first[:id], narrowed[:id]
  end

  # The collection path the plugin walks: every drive of the VM, as models.
  def test_the_hard_drive_collection_answers_both_drives_under_mock
    server = @client.servers.get(VM2)

    assert_equal 2, server.hard_drives.all.size
  end

  # --- DVD drives: the same shapes, and the add Mock still finds its drive ----

  def test_the_dvd_mock_answers_the_vm_drive_and_still_narrows
    drive = @client.get_vm_dvd_drive(vm_id: VM1)

    refute_nil drive, 'the fixture carries this VM'
    assert_equal 0, drive[:controller_number]

    narrowed = @client.get_vm_dvd_drive(vm_id: VM1, _by_id: drive[:id])

    assert_equal drive[:id], narrowed[:id]
  end

  # --- get_vm: both filters at once -------------------------------------------

  def test_get_vm_filters_on_both_name_and_id_without_crashing
    # The old sequential .find chain turned the first match into a Hash and
    # then called .find on it — a caller naming both filters crashed.
    vm = @client.get_vm(name: 'mockvm2', id: VM2)

    assert_equal 'mockvm2', vm[:name]
    assert_equal VM2, vm[:id]
    assert_nil @client.get_vm(name: 'mockvm2', id: VM1), 'the filters answer together'
  end

  def test_get_vm_without_filters_answers_every_vm
    assert_equal 2, @client.get_vm.size
  end

  # --- get_vhd: path beats vm_id, like the Real precedence --------------------

  def test_the_vhd_mock_gives_the_path_precedence_like_real
    by_path = @client.get_vhd(vm_id: VM1, path: 'C:\\Hyper-V\\VirtualHardDisks\\mockvm21.vhdx')

    assert_equal 'mockvm21.vhdx', by_path[:path].split('\\').last,
                 'a named location wins over the vm, as the Real splat drops the vm when a path rides'
  end

  # --- the role read: one shape on either side --------------------------------

  def test_a_filtered_role_read_answers_nil_or_a_bare_hash_like_real
    hit = @client.get_cluster_virtual_machine_role(vm_id: VM1)

    refute_nil hit
    assert_equal 'Virtual Machine mockvm1', hit[:name], 'a bare Hash, never an array'

    assert_nil @client.get_cluster_virtual_machine_role(vm_id: '99999999-9999-9999-9999-999999999999'),
               'a miss answers nil'
  end

  # --- the service-lifecycle surface a mocked client answers ------------------

  def test_the_mocked_client_answers_close_and_local_host_names
    assert_nil @client.close, 'listing pipelines close the client they built'
    assert_empty @client.local_host_names, 'a mocked endpoint discovered no names, so it has none'
  end

  def test_the_mocked_client_answers_the_logger_its_models_reach_for
    assert_respond_to @client.logger, :debug
  end

  # --- the SCVMM management mode: the fixture answers, no machine -------------

  def test_the_mocked_scvmm_client_answers_the_predicate_and_the_fabric
    client = scvmm_mock_client

    assert_predicate client, :scvmm?
    fabric = client.get_scvmm_fabric

    assert_equal Fog::Hyperv::Utils::Scvmm::SECTIONS, fabric.keys
    assert_equal 'cluster-1.example.com', fabric[:clusters].first[:name]
    assert_equal 'scvmm.example.com', client.get_scvmm_server_info[:name]
    assert_predicate client, :valid?, 'the SCVMM validity probe reads the server-info fixture'
    assert_predicate client, :supports_clusters?, 'the SCVMM cluster probe reads the fabric fixture'
  end

  # The SCVMM request surface answers from fixtures with no machine behind
  # the client: the D3 lookup by either GUID (the async-window row's null VMId
  # resolves through ID only — the live-captured stored-machine shape), the
  # compound show, the create handoff shape, every
  # power/edit/refresh verb, the job read, and the NIC/pool/disk rows.
  def test_the_mocked_scvmm_client_answers_the_scvmm_request_surface
    client = scvmm_mock_client
    vm_id = 'ba2418aa-be76-5232-b80c-9a7fa236b877'
    stored_id = 'af5434f4-57e6-5481-82c0-7429c5fb7690'

    listing = client.get_scvmm_vm

    assert_equal 2, listing.size, 'the one machine at its two measured identity states'
    assert_equal 'vm-1.example.com', listing.first[:name]

    stored = client.get_scvmm_vm(id: stored_id)

    assert_nil stored[:id], 'the async-window row has no VMId until placement'
    assert_equal 'vm-1.example.com', stored[:name]

    summary = client.get_scvmm_vm_display_summary(id: vm_id)

    assert_equal vm_id, summary[:vm][:id], 'the vm section is mapped at the seam'
    assert_equal 1, summary[:network_adapters].size
    assert_equal 0, summary[:checkpoints_count]

    created = client.new_scvmm_vm(name: 'mockvm2', vm_host: 'node1.example.com', path: 'C:\\VMs')

    refute created[:completed], 'the answer is immediate — the handoff owns the wait (the job rides its Id alone)'
    assert_equal 'mockvm2', created[:vm][:name]

    assert_equal({ started: true }, client.start_scvmm_vm(id: vm_id))
    assert_equal({ stopped: true }, client.stop_scvmm_vm(id: vm_id))
    assert_equal({ restarted: true }, client.restart_scvmm_vm(id: vm_id))
    assert_equal 'Completed', client.get_scvmm_job(id: 'c3f8091a-2b3c-44d5-e6f7-08192a3b4c54')[:status]
    assert client.remove_scvmm_vm(id: vm_id)[:removed]
    assert_equal 'mockvm1', client.refresh_scvmm_vm(id: vm_id)[:name]

    assert_equal '4eb3fb71-ad27-54dd-8c5b-72521e8a77a4',
                 client.add_scvmm_vm_network_adapter(id: vm_id)[:id]
    assert_equal '00-15-5D-01-02-03',
                 client.grant_scvmm_mac_address(id: vm_id, network_adapter_id: 'nic', mac_address_pool: 'pool')[:mac_address]
    assert_equal '192.0.2.55',
                 client.grant_scvmm_ip_address(id: vm_id, network_adapter_id: 'nic', ip_address_pool: 'pool'),
                 'the grant answers the address String on Real AND Mock (B4.10(c))'
    assert_equal({ revoked: true }, client.revoke_scvmm_ip_address(id: vm_id, network_adapter_id: 'nic',
                                                                   ip_address: '192.0.2.55'))
    assert_equal 'e51a2b3c-4d5e-46f7-a809-2a3b4c5d6e76',
                 client.add_scvmm_vm_hard_disk_drive(id: vm_id, bus: 0, lun: 1, path: 'C:\\VMs',
                                                     file_name: 'd.vhdx', size: 134_217_728)[:id]
    assert_equal 257_698_037_760,
                 client.expand_scvmm_vm_hard_disk_drive(id: vm_id, hard_disk_drive_id: 'disk', size: 1)[:size]

    devices = client.edit_scvmm_vm_devices(id: vm_id, hard_drives: [{ action: 'remove', hard_disk_drive_id: 'disk' }])

    assert devices[:completed]
    assert_equal %w[done done], devices[:steps].map { |step| step[:result] }
  end

  def test_the_direct_mock_client_still_answers_direct
    refute_predicate @client, :scvmm?, 'a mocked client without the mode is a direct client'
    # The mock answers fixtures mode-agnostically (the mode lives in the
    # predicate and the model dispatch); the direct listing is untouched.
    assert_equal 2, @client.get_vm.size, 'the direct listing answers from its own fixture'
  end

  def scvmm_mock_client
    Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test',
                     hyperv_management_mode: 'scvmm')
  end
end
