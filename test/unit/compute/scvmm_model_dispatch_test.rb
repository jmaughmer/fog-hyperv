# frozen_string_literal: true

require 'test_helper'
require 'fog/hyperv/compute/models/server'
require 'fog/hyperv/compute/models/network_adapter'

# The model dispatch's contract: the SCVMM attributes ride on Server and
# NetworkAdapter, every lifecycle/display/CRUD branch answers through the
# SCVMM requests when the service is an SCVMM client — and the DIRECT twin is
# what a direct client still gets (its requests answer from the direct
# fixtures, the SCVMM ones never fire). The mock client stands in with no
# machine behind it, exactly like the production mock.
#
# The fixture constants are the LIVE-CAPTURED values: the
# listing fixture carries the one machine at its two measured identity states —
# the D3 async-window row (VMId null, pre-placement) first, the placed row
# second — so the SCVMM ID is the machine's identity at both states, and the
# stored-machine lookup answers the async-window row.
class UnitScvmmModelDispatchTest < Minitest::Test
  VM_ID = 'ba2418aa-be76-5232-b80c-9a7fa236b877'
  SCVMM_ID = 'af5434f4-57e6-5481-82c0-7429c5fb7690'
  NIC_ID = '8f58f27d-9331-5018-994e-7e64b0b30678'
  ADDED_NIC_ID = '4eb3fb71-ad27-54dd-8c5b-72521e8a77a4'
  VMNET_ID = '5ce02810-ee27-5ba8-823b-016de2e1469b'
  VM_NAME = 'vm-1.example.com'
  HOST_NAME = 'vm-2.example.com'
  VM_PATH = 'C:\\ClusterStorage\\Volume1\\VirtualMachines\\vm-1\\vm-1.example.com'

  SERVER_SCVMM_ATTRIBUTES = %i[
    scvmm_id cloud_id cloud_name host_group_id host_cluster_name scvmm_job_id scvmm_status
    scvmm_planned_macs
  ].freeze
  NIC_SCVMM_ATTRIBUTES = %i[
    scvmm_id vm_network_id vm_network_name vm_network_isolation_type vm_subnet_id vm_subnet_name
    logical_switch_id logical_switch_name port_classification_id port_classification_name
    mac_address_type mac_address_pool_id ipv4_address_type ipv4_address_pool_id ipv4_addresses
    ipv6_address_type ipv6_address_pool_id ipv6_addresses vlan_enabled vlan_id
  ].freeze

  # A service whose display read fails: the page must never die on it.
  # The model logs its fail-open display reads through the service's logger —
  # the fake answers a recorder so the debug leg stays observable.
  class RecordingDebugLogger
    attr_reader :messages

    def initialize
      @messages = []
    end

    def debug(message)
      @messages << message
    end
  end

  class FaultyScvmmService
    attr_reader :logger

    def initialize
      @logger = RecordingDebugLogger.new
    end

    def scvmm?
      true
    end

    def get_scvmm_vm_display_summary(**_args)
      raise Fog::Hyperv::Errors::ServiceError, 'the VMM server is down'
    end
  end

  # Records which request each dispatch branch calls, in BOTH modes: the
  # mock answers power verbs with a bare true on either side, so the routing
  # proof is the ledger, not the answer.
  class RecordingDispatchService
    attr_reader :calls

    VERBS = %i[
      start_vm stop_vm restart_vm get_vm remove_vm get_vm_display_summary
      start_scvmm_vm stop_scvmm_vm restart_scvmm_vm get_scvmm_vm
      remove_scvmm_vm get_scvmm_vm_display_summary
      add_scvmm_vm_network_adapter set_scvmm_vm_network_adapter remove_scvmm_vm_network_adapter
    ].freeze

    def initialize(mode:)
      @calls = []
      @mode = mode
      extend Fog::Hyperv::Compute::ScvmmDispatch if scvmm?
    end

    def scvmm?
      @mode == :scvmm
    end

    VERBS.each do |verb|
      define_method(verb) do |**args|
        @calls << [verb, args]
        { id: 'answered' }
      end
    end

    # The model's collection macro builds child collections through the
    # service; the double answers the same three so collection dispatch is
    # observed on the same ledger.
    def network_adapters(**args)
      Fog::Hyperv::Compute::NetworkAdapters.new(args.merge(service: self))
    end

    def hard_drives(**args)
      Fog::Hyperv::Compute::HardDrives.new(args.merge(service: self))
    end

    def dvd_drives(**args)
      Fog::Hyperv::Compute::DvdDrives.new(args.merge(service: self))
    end
  end

  # The kwarg ledger for the model's SCVMM NIC create/update: records exactly
  # the keywords the model forwards to the ADD/SET verbs. The production mock's
  # **_args swallows any keyword, so a keyword outside the verb's signature
  # is invisible there — and an ArgumentError on the Real path
  # capstone's orphan: the model forwarded logical_switch: after the verb's
  # signature lost it). The guards below pin the forwarded keys against each
  # verb's own signature, introspected — not restated.
  class RecordingScvmmNicService
    attr_reader :calls

    def initialize(row:)
      @row = row
      @calls = []
    end

    def scvmm?
      true
    end

    def add_scvmm_vm_network_adapter(**args)
      @calls << args
      @row
    end

    def set_scvmm_vm_network_adapter(**args)
      @calls << args
      @row
    end
  end

  def setup
    Fog.mock!
    @client = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test',
                               hyperv_management_mode: :scvmm)
    @direct = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test')
  end

  def teardown
    Fog.unmock!
  end

  def server(service = @client)
    Fog::Hyperv::Compute::Server.new(service: service, id: VM_ID)
  end

  def adapter(service = @client)
    Fog::Hyperv::Compute::NetworkAdapter.new(service: service, id: NIC_ID, vm_id: VM_ID,
                                             computer_name: HOST_NAME)
  end

  # --- the attribute schema ------------------------------------------------------

  def test_server_carries_the_scvmm_identity_and_placement_attributes
    assert_includes SERVER_SCVMM_ATTRIBUTES, :scvmm_id
    missing = SERVER_SCVMM_ATTRIBUTES - Fog::Hyperv::Compute::Server.attributes

    assert_empty missing, 'the contract names every SCVMM attribute on Server'
    vm = server
    vm.scvmm_id = SCVMM_ID
    vm.cloud_id = 'd4e5f6a7-b8c9-4d0e-1f2a-3b4c5d6e7f80'
    vm.scvmm_planned_macs = [{ index: 0, mac_address: '00:15:5d:01:42:10' }]

    assert_equal SCVMM_ID, vm.scvmm_id
    assert_equal 'd4e5f6a7-b8c9-4d0e-1f2a-3b4c5d6e7f80', vm.cloud_id
    assert_equal [{ index: 0, mac_address: '00:15:5d:01:42:10' }], vm.scvmm_planned_macs,
                 'the planned MACs of the create answer round-trip on the model'
  end

  def test_network_adapter_carries_the_scvmm_fabric_attributes
    missing = NIC_SCVMM_ATTRIBUTES - Fog::Hyperv::Compute::NetworkAdapter.attributes

    assert_empty missing, 'the contract names every SCVMM attribute on NetworkAdapter'
    nic = adapter
    nic.scvmm_id = SCVMM_ID
    nic.vm_network_id = 'f6a7b8c9-d0e1-4f2a-3b4c-5d6e7f8091a2'
    nic.mac_address_type = 'Static'
    nic.vlan_enabled = true
    nic.vlan_id = 100

    assert_equal SCVMM_ID, nic.scvmm_id
    assert_equal 'f6a7b8c9-d0e1-4f2a-3b4c-5d6e7f8091a2', nic.vm_network_id
    assert_equal 'Static', nic.mac_address_type
    refute_includes Fog::Hyperv::Compute::NetworkAdapter.wire_attributes, :scvmm_id
    assert nic.vlan_enabled
    assert_equal 100, nic.vlan_id
  end

  # --- the Server dispatch: SCVMM requests, not WMI ------------------------------

  def test_the_scvmm_client_routes_power_through_the_scvmm_requests
    vm = server

    assert vm.start
    assert vm.stop
    assert_equal :Off, vm.state
    assert vm.restart
  end

  def test_the_mode_predicate_routes_every_lifecycle_call_to_its_own_requests
    %i[direct scvmm].each do |mode|
      service = RecordingDispatchService.new(mode: mode)
      vm = Fog::Hyperv::Compute::Server.new(service: service, id: VM_ID)
      vm.start
      vm.stop
      vm.restart
      vm.reload
      vm.destroy
      vm.load_display_summary!

      suffix = mode == :scvmm ? '_scvmm' : ''

      assert_equal(
        %i[start stop restart].map { |verb| :"#{verb}#{suffix}_vm" } +
        [:"get#{suffix}_vm", :"remove#{suffix}_vm", :"get#{suffix}_vm_display_summary"],
        service.calls.map(&:first),
        "the #{mode} mode routes every lifecycle call to its own requests"
      )
    end
  end

  # Foreman's power actions besides on and off: soft, cycle and poweroff.
  def test_every_power_action_of_foreman_has_a_method_and_the_right_force
    direct, scvmm = %i[direct scvmm].map do |mode|
      service = RecordingDispatchService.new(mode: mode)
      vm = Fog::Hyperv::Compute::Server.new(service: service, id: VM_ID)

      %i[reboot reset poweroff].each { |action| assert vm.public_send(action) }
      service.calls.map { |verb, args| [verb, args.slice(:type, :graceful, :turn_off)] }
    end

    assert_equal [[:restart_vm, { type: :Reboot }], [:restart_vm, {}], [:stop_vm, { turn_off: true }]], direct
    assert_equal [[:restart_scvmm_vm, { graceful: true }], [:restart_scvmm_vm, {}],
                  [:stop_scvmm_vm, { turn_off: true }]], scvmm
  end

  def test_the_scvmm_reload_merges_the_d3_row
    vm = server
    vm.reload

    assert_equal VM_ID, vm.id
    assert_equal SCVMM_ID, vm.scvmm_id, 'the SCVMM ID rides as the attribute, the VMId IS the id'
    assert_equal HOST_NAME, vm.computer_name
    assert_equal :Off, vm.state, 'the capture caught the machine Off (PowerOff maps to :Off)'
    assert_equal 1024 * 1_048_576, vm.memory_startup
    assert_equal 1, vm.processor_count
    assert_equal :UEFI, vm.generation
    assert vm.is_clustered, 'the live capture: the template HA flag rides true'
    assert_equal VM_PATH, vm.path
    assert_nil vm.cloud_id, 'explicit-host placement: no cloud assignment'
    assert_nil vm.host_cluster_name
  end

  def test_the_scvmm_destroy_routes_through_the_removal_request
    assert server.destroy
  end

  def test_the_scvmm_display_summary_fills_the_collections_and_fails_open
    vm = server

    assert vm.load_display_summary!
    assert_equal 1, vm.network_adapters.all.size
    assert_equal 1, vm.hard_drives.all.size
    assert_equal 1, vm.dvd_drives.all.size
    assert_equal VM_NAME, vm.name, 'the vm row merges first'
    assert_equal 0, vm.checkpoint_count,
                 'the compound show\'s checkpoint count surfaces for the show page\'s card gate'

    faulty = Fog::Hyperv::Compute::Server.new(service: FaultyScvmmService.new, id: VM_ID)

    refute faulty.load_display_summary!, 'a failed display read never kills the page'
  end

  # --- the collection dispatch: the display summary answers, the direct request never dials ---

  def test_the_scvmm_collection_reads_answer_from_the_display_summary
    vm = server

    adapters = vm.network_adapters.all

    assert_equal 1, adapters.size
    assert_equal NIC_ID, adapters.first.id, 'the display summary section answers the collection'
    assert_equal Fog::Hyperv::Compute::NetworkAdapter::NIC_FALLBACK_MAC, adapters.first.mac_address,
                 'the live row carries no MAC (null on the wire; the model normalizes it to its fallback)'
    assert_equal 1, vm.hard_drives.all.size
    assert_equal 1, vm.dvd_drives.all.size
  end

  def test_the_scvmm_collection_read_fails_open_when_the_display_read_fails
    faulty = FaultyScvmmService.new
    vm = Fog::Hyperv::Compute::Server.new(service: faulty, id: VM_ID)
    adapters = Fog::Hyperv::Compute::NetworkAdapters.new(service: faulty, vm: vm)

    assert_empty adapters.all, 'an unanswered display read answers empty — it never dials the direct request'
    assert faulty.logger.messages.any? { |message| message.include?('display summary') },
           'the fail-open read logs at debug — the page stays alive, the operator sees why'
  end

  # Every lazy SCVMM collection rides ONE display-summary read per model
  # state — the page's N collections pay one summary, not N — until a reload
  # resets the memo.
  def test_the_lazy_collections_hydrate_once_per_model_state
    service = RecordingDispatchService.new(mode: :scvmm)
    vm = Fog::Hyperv::Compute::Server.new(service: service, id: VM_ID)

    vm.network_adapters.all
    vm.hard_drives.all
    vm.dvd_drives.all
    vm.network_adapters.all

    summaries = service.calls.count { |verb, _| verb == :get_scvmm_vm_display_summary }

    assert_equal 1, summaries, 'one hydration feeds every collection access'
  end

  def test_the_reload_resets_the_hydration_memo
    service = RecordingDispatchService.new(mode: :scvmm)
    vm = Fog::Hyperv::Compute::Server.new(service: service, id: VM_ID)

    vm.network_adapters.all
    vm.scvmm_reload
    vm.network_adapters.all

    summaries = service.calls.count { |verb, _| verb == :get_scvmm_vm_display_summary }

    assert_equal 2, summaries, 'a reload re-arms the hydration — the next read follows the mutation'
  end

  def test_the_scvmm_collection_get_recognizes_a_bare_adapter_guid
    vm = server

    nic = vm.network_adapters.get(NIC_ID)

    assert_equal NIC_ID, nic.id, 'the bare SCVMM adapter GUID resolves as the id filter, not a name'
    assert_equal VM_NAME, nic.name
  end

  def test_an_unsaved_scvmm_vm_answers_empty_collections_without_dialing
    service = RecordingDispatchService.new(mode: :scvmm)
    vm = Fog::Hyperv::Compute::Server.new(service: service)

    assert_empty vm.network_adapters.all
    assert_empty vm.hard_drives.all
    assert_empty vm.dvd_drives.all
    assert_empty service.calls, 'an unsaved machine has no identity to resolve — it dials nothing'
  end

  def test_an_unplaced_scvmm_vm_resolves_the_display_read_by_its_scvmm_id
    service = RecordingDispatchService.new(mode: :scvmm)
    vm = Fog::Hyperv::Compute::Server.new(service: service, id: nil, scvmm_id: SCVMM_ID)

    assert_empty vm.network_adapters.all
    assert_equal [[:get_scvmm_vm_display_summary, { id: SCVMM_ID, scvmm_id: SCVMM_ID }]], service.calls,
                 'the unplaced machine rides the D3 wire identity, never a blank id, ' \
                 'and its own SCVMM ID rides as the hint'
  end

  def test_every_vm_targeted_verb_forwards_the_models_own_scvmm_id_as_the_hint
    service = RecordingDispatchService.new(mode: :scvmm)
    vm = Fog::Hyperv::Compute::Server.new(service: service, id: VM_ID, scvmm_id: SCVMM_ID)

    vm.start
    vm.stop
    vm.restart
    vm.destroy

    assert_equal %i[start_scvmm_vm stop_scvmm_vm restart_scvmm_vm remove_scvmm_vm],
                 service.calls.map(&:first)
    service.calls.each do |_verb, args| # rubocop:disable Style/HashEachMethods -- the calls are pairs, not a hash
      assert_equal VM_ID, args[:id]
      assert_equal SCVMM_ID, args[:scvmm_id],
                   'the model forwards its own SCVMM ID on every VM-targeted verb — ' \
                   'the indexed fast path, never a blank hint'
    end
  end

  # --- the listing dispatch: get_vm rides the central SCVMM read ----------------------

  def test_the_scvmm_listing_answers_the_central_read_and_filters_by_either_guid
    listed = @client.servers.all

    assert_equal 2, listed.size, 'the one machine at its two measured identity states'
    assert_equal [VM_NAME, VM_NAME], listed.map(&:name)
    assert_nil listed.first.id, 'the async-window row rides the D3 shape (VMId null pre-placement)'
    assert_equal SCVMM_ID, listed.first.scvmm_id
    assert_equal VM_ID, listed.last.id

    by_vmid = @client.get_vm(id: VM_ID)

    assert_equal VM_ID, by_vmid[:id], 'the VMId filter answers the placed row'

    single = @client.get_vm(id: SCVMM_ID)

    assert_nil single[:id], 'the id filter matches the SCVMM ID (D3) — the stored-machine shape'
    assert_equal VM_NAME, single[:name]

    named = @client.get_vm(name: VM_NAME)

    assert_equal SCVMM_ID, named[:scvmm_id]
  end

  # --- the NetworkAdapter dispatch ------------------------------------------------

  def test_the_scvmm_client_routes_adapter_crud_through_the_scvmm_requests
    nic = adapter
    nic.vm_network_id = VMNET_ID

    nic.create

    assert_equal ADDED_NIC_ID, nic.id, 'the add answers the created adapter'
    assert_equal VMNET_ID, nic.vm_network_id

    nic.mac_address_type = 'Static'
    nic.update

    assert_equal NIC_ID, nic.id, 'the set answers the re-read row'
    assert_equal Fog::Hyperv::Compute::NetworkAdapter::NIC_FALLBACK_MAC, nic.mac_address,
                 'the live re-read row carries no MAC (null on the wire; the benign edit moved none)'

    assert nic.destroy
  end

  def test_the_model_create_forwards_only_what_the_add_verb_accepts
    service = RecordingScvmmNicService.new(row: { id: ADDED_NIC_ID })
    nic = adapter(service)
    nic.vm_network_id = VMNET_ID
    nic.logical_switch_id = 'c9d0e1f2-a3b4-4c5d-8e6f-7a8b9c0d1e2f'
    nic.mac_address_type = 'Static'

    nic.create

    forwarded = service.calls.fetch(0)
    verb_params = Fog::Hyperv::Compute::Real.instance_method(:add_scvmm_vm_network_adapter).parameters
    verb_keywords = verb_params.filter_map { |kind, name| name if %i[key keyreq].include?(kind) }

    assert_empty forwarded.keys - verb_keywords,
                 'every forwarded keyword must be one the Real verb accepts — the signature IS the wire contract'
    assert_equal %i[id vm_network vm_subnet port_classification vlans_enabled vlan_id mac_address mac_address_type
                    scvmm_id].sort,
                 forwarded.keys.sort,
                 'the model forwards the verb\'s parameters exactly — a new keyword rides only with this pin updated'
    assert_equal ADDED_NIC_ID, nic.id
    assert_equal VMNET_ID, forwarded[:vm_network]
    assert_equal 'Static', forwarded[:mac_address_type]
  end

  def test_the_model_update_forwards_only_what_changed_and_the_verb_accepts
    service = RecordingScvmmNicService.new(row: { id: NIC_ID, mac_address: '00155DAA0B0C' })
    nic = adapter(service)
    nic.vm_network_id = VMNET_ID
    nic.logical_switch_id = 'c9d0e1f2-a3b4-4c5d-8e6f-7a8b9c0d1e2f'
    nic.mac_address_type = 'Static'

    nic.update

    forwarded = service.calls.fetch(0)
    verb_params = Fog::Hyperv::Compute::Real.instance_method(:set_scvmm_vm_network_adapter).parameters
    verb_keywords = verb_params.filter_map { |kind, name| name if %i[key keyreq].include?(kind) }

    assert_empty forwarded.keys - verb_keywords,
                 'every forwarded keyword must be one the Real verb accepts — the signature IS the wire contract'
    assert_equal %i[id network_adapter_id scvmm_id vm_network mac_address_type].sort, forwarded.keys.sort,
                 'only the attributes changed since the last read ride the wire — ' \
                 'an untouched fabric ref is an absent write, never a rewritten one'
    refute forwarded.key?(:vm_subnet), 'the untouched subnet ref stays absent'
    refute forwarded.key?(:mac_address), 'the untouched MAC stays absent — the placeholder never rides'
    assert_equal '00155DAA0B0C', nic.mac_address, 'the set answers the re-read row — the merge rides it'
    assert_equal VMNET_ID, forwarded[:vm_network]
    assert_equal 'Static', forwarded[:mac_address_type]
  end

  def test_the_direct_client_still_routes_adapter_crud_through_the_direct_requests
    direct_nic = adapter(@direct)
    direct_nic.name = 'Legacy Network Adapter'

    # No add_vm_network_adapter fixture exists on the direct mock: the
    # MockNotImplemented IS the proof the SCVMM branch did not swallow it.
    assert_raises(Fog::Errors::MockNotImplemented) { direct_nic.create }
  end

  # The adapter knows the SCVMM id of its machine, so SCVMM does not read every machine.
  def test_every_adapter_call_carries_the_scvmm_id_of_the_machine
    service = RecordingDispatchService.new(mode: :scvmm)
    vm = Fog::Hyperv::Compute::Server.new(service: service, id: VM_ID, scvmm_id: SCVMM_ID)
    nic = Fog::Hyperv::Compute::NetworkAdapter.new(service: service, vm: vm, id: NIC_ID, vm_id: VM_ID)

    nic.scvmm_create
    nic.mac_address_type = 'Static'
    nic.scvmm_update
    nic.scvmm_reload
    nic.destroy

    assert_equal %i[add_scvmm_vm_network_adapter set_scvmm_vm_network_adapter get_scvmm_vm_display_summary
                    remove_scvmm_vm_network_adapter], service.calls.map(&:first)
    assert_equal [SCVMM_ID], service.calls.map { |_verb, args| args[:scvmm_id] }.uniq
  end

  def test_an_unplaced_adapter_crud_uses_its_scvmm_id
    service = RecordingDispatchService.new(mode: :scvmm)
    nic = Fog::Hyperv::Compute::NetworkAdapter.new(service: service, id: NIC_ID, scvmm_id: SCVMM_ID)
    nic.vm_network_id = VMNET_ID

    nic.create
    nic.mac_address_type = 'Static'
    nic.update
    nic.destroy

    assert_equal %i[add_scvmm_vm_network_adapter set_scvmm_vm_network_adapter
                    remove_scvmm_vm_network_adapter], service.calls.map(&:first)
    service.calls.map(&:last).each do |args|
      assert_equal SCVMM_ID, args[:id], 'the SCVMM-only model resolves the machine by its own id'
      assert_equal SCVMM_ID, args[:scvmm_id], 'the same id is also the indexed lookup hint'
    end
  end

  def test_an_unplaced_adapter_reload_uses_its_scvmm_id
    nic = Fog::Hyperv::Compute::NetworkAdapter.new(service: @client, id: NIC_ID, scvmm_id: SCVMM_ID)

    assert_nil nic.vm_id
    assert_same nic, nic.reload
    assert_equal VMNET_ID, nic.vm_network_id, 'the SCVMM-only model reloads its adapter row'
  end

  # SCVMM lists a machine before it is on a host. Until then it has only its SCVMM id.
  def test_a_machine_that_is_not_placed_yet_is_managed_by_its_scvmm_id
    service = RecordingDispatchService.new(mode: :scvmm)
    vm = Fog::Hyperv::Compute::Server.new(service: service, scvmm_id: SCVMM_ID)

    vm.start
    vm.stop
    vm.restart
    vm.reboot
    vm.destroy
    vm.reload

    assert_equal [SCVMM_ID], service.calls.map { |_verb, args| args[:id] }.uniq
    assert_raises(ArgumentError) { Fog::Hyperv::Compute::Server.new(service: service).start }
    assert_raises(ArgumentError) { Fog::Hyperv::Compute::Server.new(service: @direct, scvmm_id: SCVMM_ID).start }
  end

  # --- the D3 async window: the stored machine resolves by ID only ---------------

  def test_a_library_stored_machine_resolves_by_its_scvmm_id_only
    stored = @client.get_scvmm_vm(id: SCVMM_ID)

    assert_nil stored[:id], 'the async-window row has no VMId until placement'
    assert_equal SCVMM_ID, stored[:scvmm_id]
    assert_equal VM_NAME, stored[:name]
  end
end
