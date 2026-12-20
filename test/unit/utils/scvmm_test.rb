# frozen_string_literal: true

require 'test_helper'
require 'fog/hyperv/compute/requests/get_scvmm_fabric'
require_relative '../../support/recording_client'

# The SCVMM seam's units: the option parsing both client classes share
# (refuse-don't-repair, naming the option), the script envelope (the preamble
# every SCVMM script rides + the sentinel answer protocol), the sections
# filter contract, and the D3 lookup. The transport leg runs on the promoted
# RecordingClient: one SCVMM script is ONE shell, and a transport failure
# crosses as a structured error, never a bare RuntimeError.
class UnitScvmmTest < Minitest::Test
  Scvmm = Fog::Hyperv::Utils::Scvmm
  ScvmmMac = Fog::Hyperv::Utils::ScvmmMac
  GUID = '1c51c4ee-df90-4cee-a9f7-218888711248'
  SCVMM_HINT = '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709'

  # The recording client with a settable shell fault: the transport leg needs
  # a wire that fails the way a WAN link does (or answers with raw output the
  # seam decodes itself).
  class FaultClient < TestSupport::RecordingClient
    attr_accessor :fault

    def run_cmd(cmd, **options)
      raise @fault if @fault

      super
    end
  end

  def scvmm_client
    FaultClient.new(
      hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
      hyperv_username: 'test', hyperv_password: 'test',
      hyperv_management_mode: :scvmm,
      hyperv_scvmm_server: 'scvmm.example.com'
    )
  end

  def output(json)
    Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(json, '', 0)
  end

  # --- option parsing: the shared refuse-don't-repair rule ------------------

  def test_a_blank_mode_names_the_direct_mode
    assert_equal :direct, Scvmm.management_mode({})
    assert_equal :direct, Scvmm.management_mode(hyperv_management_mode: nil)
    assert_equal :direct, Scvmm.management_mode(hyperv_management_mode: '')
    assert_equal :direct, Scvmm.management_mode(hyperv_management_mode: '   ')
  end

  def test_the_mode_accepts_both_forms_and_downcases_strings
    assert_equal :direct, Scvmm.management_mode(hyperv_management_mode: :direct)
    assert_equal :scvmm, Scvmm.management_mode(hyperv_management_mode: :scvmm)
    assert_equal :scvmm, Scvmm.management_mode(hyperv_management_mode: 'SCVMM')
    assert_equal :scvmm, Scvmm.management_mode(hyperv_management_mode: ' scvmm ')
  end

  def test_a_mode_outside_the_contract_is_refused_naming_the_option
    error = assert_raises(ArgumentError) do
      Scvmm.management_mode(hyperv_management_mode: :hybrid)
    end
    assert_includes error.message, 'hyperv_management_mode'
    assert_includes error.message, ':hybrid'
  end

  def test_a_blank_server_falls_to_the_localhost_default
    assert_equal 'localhost', Scvmm.scvmm_server({})
    assert_equal 'localhost', Scvmm.scvmm_server(hyperv_scvmm_server: nil)
    assert_equal 'localhost', Scvmm.scvmm_server(hyperv_scvmm_server: '')
    assert_equal 'scvmm.example.com', Scvmm.scvmm_server(hyperv_scvmm_server: 'scvmm.example.com')
  end

  def test_the_server_boundary_is_refused_verbatim_never_repaired
    # Spaces, quotes, Unicode, and a bare traversal dot all fail the host
    # shape — and the refusal carries the value as given.
    ['scvmm server', "scvmm's", 'scvmm.exämple', '..'].each do |bad|
      error = assert_raises(Fog::Hyperv::Errors::InvalidHostInput) do
        Scvmm.scvmm_server(hyperv_scvmm_server: bad)
      end
      assert_includes error.message, 'hyperv_scvmm_server'
      assert_includes error.message, bad.inspect
    end
  end

  def test_the_port_defaults_and_reads_the_string_form_base_ten
    assert_equal 8100, Scvmm.scvmm_port({})
    assert_equal 8100, Scvmm.scvmm_port(hyperv_scvmm_port: nil)
    assert_equal 8100, Scvmm.scvmm_port(hyperv_scvmm_port: '')
    assert_equal 8100, Scvmm.scvmm_port(hyperv_scvmm_port: '8100')
    assert_equal 8, Scvmm.scvmm_port(hyperv_scvmm_port: '08'), 'base 10: "08" is eight, not an octal failure'
    assert_equal 1, Scvmm.scvmm_port(hyperv_scvmm_port: 1)
    assert_equal 65_535, Scvmm.scvmm_port(hyperv_scvmm_port: 65_535)
  end

  def test_a_port_outside_the_range_is_refused_naming_the_option
    [0, 65_536, 'abc', 1.5, true].each do |bad|
      error = assert_raises(ArgumentError) { Scvmm.scvmm_port(hyperv_scvmm_port: bad) }
      assert_includes error.message, 'hyperv_scvmm_port'
    end
  end

  # --- the preamble: import once, connect cached, quote everything ----------

  def test_the_preamble_imports_the_module_once_and_caches_the_connection
    script = Scvmm.preamble(server: 'scvmm.example.com', port: 8100)

    assert_includes script, 'Get-Module -Name VirtualMachineManager'
    assert_includes script, 'Import-Module -Name VirtualMachineManager -ErrorAction Stop'
    assert_includes script, "$fogServer = 'scvmm.example.com'"
    assert_includes script, 'Get-SCVMMServer -ComputerName $fogServer -TCPPort 8100'
    assert_includes script, '$script:FogVmmServer'
    assert_includes script, '$script:FogVmmServerName'
    # The cached connection re-checks its port and its live state every run: a
    # warm session never serves a connection built for another port or dropped
    # by the server.
    assert_includes script, '$script:FogVmmServerPort -ne 8100'
    assert_includes script, '-not $script:FogVmmServer.IsConnected'
    assert_includes script, '$script:FogVmmServerPort = 8100'
  end

  def test_the_preamble_refuses_a_port_outside_the_contract
    error = assert_raises(ArgumentError) { Scvmm.preamble(server: 'scvmm.example.com', port: 0) }
    assert_includes error.message, 'hyperv_scvmm_port'
  end

  # --- the envelope: scoped preferences, sentinel emitters, infrastructure catch

  def test_the_envelope_scopes_the_preferences_inside_the_scriptblock
    script = Scvmm.wrap_script('$fogOut = 1', server: 'scvmm.example.com', port: 8100)

    assert script.start_with?("& {\n"), 'the isolation IS a scriptblock invocation'
    assert_operator script.index('$ProgressPreference'), :>, script.index('& {')
    assert_operator script.index('$WarningPreference'), :>, script.index('& {')
    assert_includes script, "$ProgressPreference = 'SilentlyContinue'"
    assert_includes script, "$WarningPreference = 'SilentlyContinue'"
  end

  def test_the_envelope_defines_both_sentinel_emitters_and_the_catch
    script = Scvmm.wrap_script('$fogOut = 1', server: 'scvmm.example.com', port: 8100)

    assert_includes script, 'function Fog-ScvmmJson'
    assert_includes script, 'function Fog-ScvmmSentinel'
    assert_includes script, '} catch {'
    assert_includes script, "Fog-ScvmmSentinel 'FOG_SCVMM_ERROR'"
  end

  # --- zero Add-Type across every composed form (WDAC / Constrained Language Mode)

  def test_zero_add_type_across_every_composed_script
    client = Class.new(Fog::Hyperv::Compute::Real) do
      def connect(_endpoint = nil)
        nil
      end
    end.new(
      hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
      hyperv_username: 'test', hyperv_password: 'test',
      hyperv_management_mode: :scvmm
    )
    server = 'scvmm.example.com'
    scripts = [
      Scvmm.preamble(server: server, port: 8100),
      Scvmm.wrap_script(Scvmm.server_info_body(server: server), server: server, port: 8100),
      Scvmm.wrap_script(client.send(:scvmm_fabric_body, Scvmm::SECTIONS), server: server, port: 8100),
      Scvmm.wrap_script(client.send(:scvmm_fabric_body, %i[clusters csvs]), server: server, port: 8100),
      Scvmm.wrap_script(Scvmm.vm_lookup_snippet(id: GUID), server: server, port: 8100)
    ]

    scripts.each do |script|
      refute_includes script, 'Add-Type', 'the composition stays CLM/WDAC-safe with zero Add-Type'
    end
  end

  # --- the sections filter contract -----------------------------------------

  def test_a_blank_filter_names_all_fifteen_sections
    assert_equal 15, Scvmm::SECTIONS.size
    assert_equal Scvmm::SECTIONS, Scvmm.section_names(nil)
    assert_equal Scvmm::SECTIONS, Scvmm.section_names([])
  end

  def test_the_filter_downcases_dedupes_and_keeps_the_contract_order
    assert_equal %i[clusters vm_networks], Scvmm.section_names(%w[CLUSTERS vm_networks clusters])
  end

  def test_an_unknown_section_is_refused_naming_it
    error = assert_raises(ArgumentError) { Scvmm.section_names(%i[clusters bogus]) }
    assert_includes error.message, ':bogus'
    assert_includes error.message, 'the sections are'
  end

  def test_the_slice_answers_only_the_named_sections_and_fills_omissions
    sliced = Scvmm.slice_fabric({ clusters: [{ name: 'c1' }] }, %i[clusters hosts csvs])

    assert_equal %i[clusters hosts csvs], sliced.keys
    assert_equal [{ name: 'c1' }], sliced[:clusters]
    assert_equal [], sliced[:hosts], 'an omitted list section decodes empty, never crashes'
    assert_equal [], sliced[:csvs]
    assert_equal({}, Scvmm.slice_fabric({}, %i[server])[:server])
  end

  def test_the_slice_normalizes_the_contract_array_fields_on_the_rows
    sliced = Scvmm.slice_fabric(
      { clouds: [{ name: 'c1', host_group_ids: 'hg-1' }],
        mac_pools: [{ name: 'p1', host_group_ids: %w[hg-1 hg-2] }],
        vm_subnets: [{ name: 's1', subnet_vlans: nil }],
        logical_switches: [{ name: 'ls1' }] },
      %i[clouds mac_pools vm_subnets logical_switches]
    )

    assert_equal ['hg-1'], sliced[:clouds].first[:host_group_ids], 'a scalar rides the one wrap'
    assert_equal %w[hg-1 hg-2], sliced[:mac_pools].first[:host_group_ids]
    assert_equal [], sliced[:vm_subnets].first[:subnet_vlans], 'no answer is the empty array'
    refute sliced[:logical_switches].first.key?(:host_ids),
           'the phantom association fields are dropped, not normalized into being'
  end

  # --- the adapter row normalizer ----------------------------------------------

  def test_the_adapter_row_normalizer_answers_the_contract_shapes
    row = Scvmm.adapter_row(id: 'a1', vm_network_id: {}, mac_address_type: 'Static',
                            ipv4_addresses: '192.0.2.10', ipv6_addresses: nil)

    assert_nil row[:vm_network_id], "PS 5.1's {} where the contract says null"
    assert_equal 'Static', row[:mac_address_type]
    assert_equal ['192.0.2.10'], row[:ipv4_addresses], 'a scalar address rides the one wrap'
    assert_equal [], row[:ipv6_addresses]
    assert_nil Scvmm.adapter_row(nil), 'an absent adapter stays absent'
  end

  def test_the_adapter_row_keeps_the_arrays_it_was_given
    row = Scvmm.adapter_row(ipv4_addresses: %w[192.0.2.10 192.0.2.11],
                            ipv6_addresses: ['2001:db8::1'])

    assert_equal %w[192.0.2.10 192.0.2.11], row[:ipv4_addresses]
    assert_equal ['2001:db8::1'], row[:ipv6_addresses]
  end

  def test_the_vm_row_normalizes_ps51_empty_hashes
    row = Scvmm.vm_row(vm_id: 'vm-1', id: 'sc-1', name: 'vm1', status: 'Off',
                       cluster_preferred_owner: {}, cloud_id: {}, host_cluster_name: {}, description: {})

    assert_equal [], row[:preferred_owners], "PS 5.1's {} for empty ClusterPreferredOwner becomes []"
    assert_nil row[:cloud_id]
    assert_nil row[:host_cluster_name]
    assert_nil row[:notes]

    nested = Scvmm.vm_row(cluster_preferred_owner: [{}, '', 'node1.example.com'])

    assert_equal ['node1.example.com'], nested[:preferred_owners]
  end

  # --- the answer protocol: sentinels, decode, structured failures -----------

  def test_the_sentinels_map_to_the_fog_error_surface
    error = assert_raises(Fog::Errors::NotFound) do
      Scvmm.decode(output('{"fog_error": "FOG_SCVMM_NOT_FOUND", "message": "no virtual machine matches"}'))
    end
    assert_includes error.message, 'no virtual machine matches'

    error = assert_raises(Fog::Hyperv::Errors::OperationRefused) do
      Scvmm.decode(output('{"fog_error": "FOG_SCVMM_REFUSED", "message": "the VMM server refused"}'))
    end
    assert_includes error.message, 'the VMM server refused'

    error = assert_raises(Fog::Hyperv::Errors::ServiceError) do
      Scvmm.decode(output('{"fog_error": "FOG_SCVMM_ERROR", "message": "the module would not load"}'))
    end
    assert_includes error.message, 'the module would not load'
  end

  def test_an_empty_undecodable_or_non_object_answer_is_a_service_error
    error = assert_raises(Fog::Hyperv::Errors::ServiceError) { Scvmm.decode(output('')) }
    assert_includes error.message, 'answered nothing'

    error = assert_raises(Fog::Hyperv::Errors::ServiceError) { Scvmm.decode(output('not json')) }
    assert_includes error.message, 'no decodable JSON'

    error = assert_raises(Fog::Hyperv::Errors::ServiceError) { Scvmm.decode(output('[1, 2]')) }
    assert_includes error.message, 'no decodable JSON object'
  end

  def test_the_success_answer_is_decoded_and_uncamelized
    answer = Scvmm.decode(output('{"HostClusterId": "abc", "VirtualMachinePath": "C:\\\\VMs"}'))

    assert_equal({ host_cluster_id: 'abc', virtual_machine_path: 'C:\\VMs' }, answer)
  end

  # --- the D3 lookup: either GUID resolves -----------------------------------

  def test_the_lookup_matches_either_the_vm_id_or_the_scvmm_id
    snippet = Scvmm.vm_lookup_snippet(id: GUID)

    assert_includes snippet, "$_.VMId -eq '#{GUID}'"
    assert_includes snippet, "$_.ID -eq '#{GUID}'"
    assert_includes snippet, 'Get-SCVirtualMachine -VMMServer $script:FogVmmServer'
  end

  def test_the_lookup_quotes_a_hostile_id
    snippet = Scvmm.vm_lookup_snippet(id: "a'b")

    assert_includes snippet, "'a''b'", 'the quote doubles through PsQuote, never breaks the literal'
  end

  # --- the transport leg: one shell, structured failures ----------------------

  def test_an_scvmm_read_costs_one_shell_and_rides_the_preamble
    client = scvmm_client
    client.exec_answer = output('{"Name": "scvmm.example.com", "ProductVersion": "10.25.0.0"}')

    answer = client.run_scvmm_script(Scvmm.server_info_body(server: 'scvmm.example.com'))

    assert_equal 1, client.recorded_shells.size, 'one SCVMM script is one shell'
    script = client.recorded_shells.first[1]

    assert_includes script, 'Import-Module -Name VirtualMachineManager'
    assert_includes script, "$ProgressPreference = 'SilentlyContinue'"
    assert_includes script, "$fogServer = 'scvmm.example.com'"
    assert_includes script, 'Get-SCVMMServer -ComputerName $fogServer -TCPPort 8100'
    assert_equal({ name: 'scvmm.example.com', product_version: '10.25.0.0' }, answer)
  end

  def test_a_bare_runtime_error_from_the_shell_is_wrapped_structured
    client = scvmm_client
    client.fault = RuntimeError.new('the link dropped')

    error = assert_raises(Fog::Hyperv::Errors::ServiceError) do
      client.run_scvmm_script(Scvmm.server_info_body(server: 'scvmm.example.com'))
    end
    assert_includes error.message, 'the link dropped'
    assert_includes error.message, 'RuntimeError'
  end

  def test_a_fog_error_from_the_shell_crosses_unchanged
    client = scvmm_client
    client.fault = Fog::Hyperv::Errors::PSError.new(
      Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('', 'VMM refused (0xdead)', 1), 'probe'
    )

    error = assert_raises(Fog::Hyperv::Errors::PSError) do
      client.run_scvmm_script(Scvmm.server_info_body(server: 'scvmm.example.com'))
    end
    assert_includes error.message, 'VMM refused'
  end

  # --- the SCVMM seam: the D3 row mapper, the miss sentinels, the fragments ----

  def test_the_row_mapper_answers_the_models_attribute_names
    row = Scvmm.vm_row(
      vm_id: '416e49fd-28dd-413c-9743-aa3e69e4807d', id: '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709',
      name: 'mockvm1', host_name: 'node1.example.com', status: 'Running', memory: 4096,
      cpu_count: 2, generation: 2, is_highly_available: false,
      location: 'C:\\VMs\\mockvm1', cloud_id: 'd4e5f6a7', host_cluster_name: 'hv-cluster.example.com',
      description: 'the machine\'s purpose'
    )

    assert_equal '416e49fd-28dd-413c-9743-aa3e69e4807d', row[:id], 'the Hyper-V VMId IS the model identity'
    assert_equal '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709', row[:scvmm_id]
    assert_equal 'node1.example.com', row[:computer_name]
    assert_equal :Running, row[:state]
    assert_equal 'Running', row[:scvmm_status], 'the raw wire status rides for the fail-fast reads'
    assert_equal 4096 * 1_048_576, row[:memory_startup], 'Memory is MB; the model carries bytes'
    assert_equal 2, row[:processor_count]
    assert_equal :UEFI, row[:generation]
    refute row[:is_clustered]
    assert_equal 'C:\\VMs\\mockvm1', row[:path]
    assert_equal 'd4e5f6a7', row[:cloud_id]
    assert_equal 'the machine\'s purpose', row[:notes], "Foreman's notes ride the wire Description"
  end

  def test_the_row_mapper_degrades_unmappable_values_instead_of_crashing
    row = Scvmm.vm_row(vm_id: nil, id: 'stored', name: 'mock-stored-vm', status: 'OK',
                       generation: 9, memory: nil)

    assert_nil row[:id], 'a library-stored machine has no VMId until placement'
    assert_nil row[:state], 'a status the map cannot name degrades to nil'
    assert_equal 'OK', row[:scvmm_status], 'the raw status survives the degrade the fail-fast reads ride'
    assert_nil row[:generation]
    assert_nil row[:memory_startup]
    assert_equal :BIOS, Scvmm.vm_generation('1'), 'the string form maps too'
    assert_equal :UEFI, Scvmm.vm_generation(2)
    assert_nil Scvmm.vm_state('NoContact')
  end

  def test_the_create_row_applies_the_wire_identity_while_unplaced
    unplaced = Scvmm.create_vm_row(vm_id: nil, id: '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709',
                                   name: 'mock-undercreation')

    assert_equal '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709', unplaced[:id],
                 'the create answer always carries a usable uuid'
    assert_equal '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709', unplaced[:scvmm_id]

    # Every blank shape the wire can answer (nil, '', whitespace) falls to the
    # SCVMM ID — the blank test is plain Ruby, the gem's deps carry no
    # ActiveSupport, and .presence is one of its extensions.
    [nil, '', '   '].each do |blank|
      row = Scvmm.create_vm_row(vm_id: blank, id: '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709',
                                name: 'mock-undercreation')

      assert_equal '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709', row[:id]
    end

    placed = Scvmm.create_vm_row(vm_id: '416e49fd-28dd-413c-9743-aa3e69e4807d',
                                 id: '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709', name: 'mockvm1')

    assert_equal '416e49fd-28dd-413c-9743-aa3e69e4807d', placed[:id], 'a materialized VMId wins'
  end

  def test_the_whole_number_coercion_refuses_verbatim
    assert_nil Scvmm.whole_number(nil, 'size')
    assert_equal 45, Scvmm.whole_number('45', 'job_timeout')
    assert_equal 8100, Scvmm.whole_number(8100, 'port')

    error = assert_raises(ArgumentError) { Scvmm.whole_number(4.5, 'job_timeout') }
    assert_includes error.message, 'job_timeout'
    error = assert_raises(ArgumentError) { Scvmm.whole_number('abc', 'memory') }
    assert_includes error.message, 'memory'
  end

  def test_the_require_fragments_carry_the_miss_sentinel
    snippet = Scvmm.require_vm_snippet(id: GUID)

    assert_includes snippet, "$_.VMId -eq '#{GUID}'"
    assert_includes snippet, "$_.ID -eq '#{GUID}'"
    assert_includes snippet, 'FOG_SCVMM_NOT_FOUND'
    assert_includes snippet, 'return'

    adapter = Scvmm.require_adapter_snippet(id: 'nic-1')

    assert_includes adapter, 'Get-SCVirtualNetworkAdapter -VM $fogVM'
    assert_includes adapter, '$fogNic'
  end

  def test_the_nic_parameters_carry_only_the_named_fabric_fields
    parts = Scvmm.nic_param_parts(vm_network: 'lab-vlan-network', vlans_enabled: false, vlan_id: 100)

    # The typed-parameter family: the fabric refs ride the resolution variables.
    assert_includes parts, '-VMNetwork $fogNicNetwork'
    assert_includes parts, '-VLanEnabled $false'
    assert_includes parts, '-VLanID 100'
    assert_equal 3, parts.size, 'an unnamed parameter is an absent one, never a nil write'

    assert_empty Scvmm.nic_param_parts
    assert_includes Scvmm.nic_param_parts(mac_address: '00-16-D3-CC-00-1A', mac_address_type: 'Static'),
                    "-MACAddress '00-16-D3-CC-00-1A'"
    assert_includes Scvmm.nic_param_parts(mac_address: '00-16-D3-CC-00-1A', mac_address_type: 'Static'),
                    "-MACAddressType 'Static'"
  end

  def test_blank_fabric_refs_emit_no_wire_parameters
    # The resolver skips blank refs; the emitter must skip them the same way —
    # a blank ref would emit the parameter bound to an unresolved variable.
    assert_empty Scvmm.nic_param_parts(vm_network: '', vm_subnet: '   ')
    assert_empty Scvmm.nic_param_parts(logical_network: "\t", port_classification: ' ')
    assert_empty Scvmm.nic_param_parts(logical_switch: ' ')
  end

  # A boolean flag rides as the literal $true/$false or nothing — a truthy
  # string, an integer, or an injection payload is refused naming the option,
  # never composed into the wire.
  def test_a_non_boolean_vlan_flag_is_refused_naming_the_option
    ['true; calc', 1, 0, 'yes', 'FALSE'].each do |bad|
      error = assert_raises(ArgumentError) { Scvmm.nic_param_parts(vlans_enabled: bad) }
      assert_includes error.message, 'vlans_enabled'
    end

    assert_includes Scvmm.nic_param_parts(vlans_enabled: true), '-VLanEnabled $true'
    assert_includes Scvmm.nic_param_parts(vlans_enabled: false), '-VLanEnabled $false'
  end

  def test_the_logical_switch_rides_its_own_parameter_apart_from_the_logical_network
    parts = Scvmm.nic_param_parts(logical_switch: 'lab-switch')

    assert_includes parts, '-LogicalSwitch $fogNicSwitch'
    refute_includes parts, '-LogicalNetwork $fogNicLnd',
                    'the logical switch and the logical network are different fabric objects'
  end

  def test_the_adapter_refs_resolve_to_objects_and_a_miss_answers_the_sentinel
    assert_empty Scvmm.nic_object_resolutions({ vm_network: nil, port_classification: '' })

    resolutions = Scvmm.nic_object_resolutions({ vm_network: 'lab-vlan-network',
                                                 ipv4_address_pool: 'lab-v4-pool' })

    assert_includes resolutions, '$fogNicNetwork = Get-SCVMNetwork -VMMServer $script:FogVmmServer'
    assert_includes resolutions, "$_.Id -eq 'lab-vlan-network' -or $_.Name -eq 'lab-vlan-network'"
    assert_includes resolutions, "Fog-ScvmmSentinel '#{Scvmm::NOT_FOUND}' 'no VM network matches lab-vlan-network'"
    refute_includes resolutions, 'fogNicV4Pool', 'the pool refs left the family: they ride the grant verbs'
    refute_includes resolutions, 'fogNicSubnet', 'an absent ref resolves nothing'
  end

  def test_the_owner_resolution_lists_the_hosts_once
    script = Scvmm.scvmm_owner_resolution(['node-b.example.com', 'node-a.example.com'])

    assert_equal 1, script.scan('Get-SCVMHost').size
    assert_operator script.index('node-b'), :<, script.index('node-a'), 'the order is the failover priority'
  end

  def test_seen_refs_resolve_once_across_the_creates_nics
    refs = { vm_network: 'lab-vlan-network' }
    seen = {}

    first = Scvmm.nic_object_resolutions(refs, seen: seen)
    second = Scvmm.nic_object_resolutions(refs, seen: seen)

    assert_includes first, 'Get-SCVMNetwork', 'the first NIC resolves its ref'
    assert_empty second, 'the identical ref resolves once — the second NIC rides the resolved variable'
  end

  def test_distinct_refs_keep_their_own_variables
    seen = {}
    Scvmm.nic_object_resolutions({ vm_network: 'net-a' }, seen: seen)
    second = Scvmm.nic_object_resolutions({ vm_network: 'net-b' }, seen: seen)

    assert_includes second, '$fogNicNetwork2'
    assert_equal '$fogNicNetwork', Scvmm.nic_object_var(:vm_network, 'net-a', seen)
    assert_equal '$fogNicNetwork2', Scvmm.nic_object_var(:vm_network, 'net-b', seen)
  end

  # The direct wire projection never carries the SCVMM-only fields —
  # the direct WMI surface answers no such property, and a projection that
  # asks for one degrades the whole row. The per-class exclusions hold: the
  # drive geometry leaves the HARD DRIVE's projection only.
  def test_the_direct_wire_projection_never_carries_the_scvmm_only_fields
    adapter_wire = Fog::Hyperv::Compute::NetworkAdapter.wire_attributes

    refute_includes adapter_wire, :vm_network_id
    refute_includes adapter_wire, :mac_address_type
    refute_includes adapter_wire, :vlan_id
    refute_includes adapter_wire, :ipv4_addresses
    assert_includes adapter_wire, :mac_address, 'the direct adapter keeps its own wire fields'

    refute_includes Fog::Hyperv::Compute::Server.wire_attributes, :scvmm_id
    refute_includes Fog::Hyperv::Compute::Server.wire_attributes, :cloud_id
    refute_includes Fog::Hyperv::Compute::HardDrive.wire_attributes, :bus
    refute_includes Fog::Hyperv::Compute::HardDrive.wire_attributes, :lun
    refute_includes Fog::Hyperv::Compute::HardDrive.wire_attributes, :size
    # `size` is another model's wire name — the shared-volume capacity: the
    # per-class exclusion keeps it OFF the drive's projection and ON every
    # other model's.
    assert_includes Fog::Hyperv::Compute::ClusterSharedVolume.wire_attributes, :size
  end

  def test_the_power_verb_fragment_resolves_then_answers_the_verdict
    body = Scvmm.power_verb_body(id: GUID, verb: 'Stop-SCVirtualMachine -Force', verdict: 'stopped')

    assert_includes body, "$_.VMId -eq '#{GUID}'"
    assert_includes body, 'Stop-SCVirtualMachine -Force -VM $fogVM'
    assert_includes body, 'stopped = $true'
  end

  # --- the static-MAC normalization every MAC surface rides ----------------------

  def test_the_mac_normalization_accepts_every_separator_and_canonicalizes
    assert_equal '00:15:5d:01:02:03', ScvmmMac.normalize_mac('00155D010203', 'mac')
    assert_equal '00:15:5d:01:02:03', ScvmmMac.normalize_mac('00:15:5D:01:02:03', 'mac')
    assert_equal '00:15:5d:01:02:03', ScvmmMac.normalize_mac('00-15-5D-01-02-03', 'mac')
    assert_equal '00:15:5d:01:02:03', ScvmmMac.normalize_mac('  00155d010203  ', 'mac'), 'surrounding space rides'
  end

  def test_the_mac_normalization_refuses_everything_but_twelve_hex_digits
    ['00:15:5D:01:02', '00:15:5D:01:02:03:04', '00:15:5D:01:02:0X', '', nil,
     '00:00:00:00:00:00', '0-0-0-0-0-0'].each do |bad|
      assert_raises(ArgumentError, "expected #{bad.inspect} to refuse") { ScvmmMac.normalize_mac(bad, 'mac') }
    end
  end

  def test_the_vlan_id_validates_the_802_1q_range_pre_wire
    assert_nil ScvmmMac.scvmm_vlan_id(nil), 'an unnamed VLAN composes no parameter'
    assert_equal 5, ScvmmMac.scvmm_vlan_id(5)
    assert_equal 4094, ScvmmMac.scvmm_vlan_id('4094'), 'the string form coerces'
    assert_equal 1, ScvmmMac.scvmm_vlan_id(1), 'the range lower boundary rides'
    [0, 4095, -1, 'abc', 4.2].each do |bad|
      assert_raises(ArgumentError, "expected vlan_id #{bad.inspect} to refuse") { ScvmmMac.scvmm_vlan_id(bad) }
    end
  end

  # The cached-SCVMM-ID hint rides the indexed -ID lookup — verified
  # against the caller's ref under both GUIDs, so a stale hint falls back to
  # the full scan instead of binding the wrong machine. A non-GUID hint never
  # reaches the wire at all (the binder would fail on it).
  def test_a_guid_hint_rides_the_indexed_lookup_with_a_verified_fallback
    body = Scvmm.require_vm_snippet(id: GUID, scvmm_id: SCVMM_HINT)

    assert_includes body, "-ID '#{SCVMM_HINT}'", 'the indexed lookup rides the hint'
    assert_includes body, "[string]$fogVM.VMId -ne '#{GUID}'", 'the answer verifies under both GUIDs'
    assert_includes body, "[string]$fogVM.ID -ne '#{GUID}'"
    assert_includes body, "Where-Object { $_.VMId -eq '#{GUID}' -or $_.ID -eq '#{GUID}' }",
                    'the full scan is the fallback, not the normal path'
  end

  def test_a_blank_id_resolves_the_hint_itself
    body = Scvmm.require_vm_snippet(id: '', scvmm_id: SCVMM_HINT)

    assert_includes body, "-ID '#{SCVMM_HINT}'"
    refute_includes body, 'Where-Object', 'the hint alone needs no scan'
    assert_includes body, "no virtual machine matches #{SCVMM_HINT}", 'a miss names the hint'
  end

  # A stale hint makes the indexed -ID lookup throw a TERMINATING miss (SCVMM
  # answers "VMM cannot find VM object", not null) — without a guard that error
  # crosses the sentinel protocol as a ServiceError, and a host destroy for an
  # already-gone machine rolls back instead of answering the miss contract. The
  # guard catches it to null so the miss sentinel (Fog::Errors::NotFound) does.
  def test_the_indexed_lookup_guards_a_terminating_miss
    body = Scvmm.require_vm_snippet(id: GUID, scvmm_id: SCVMM_HINT)

    assert_includes body, 'try { Get-SCVirtualMachine', 'the indexed lookup rides a guard'
    assert_includes body, 'catch { $null }', 'a terminating miss answers null, never a ServiceError'
    assert_includes body, '-ErrorAction Stop', 'the guard forces the terminating form'
  end

  def test_a_non_guid_hint_never_rides_the_wire
    body = Scvmm.require_vm_snippet(id: GUID, scvmm_id: 'not-a-guid')

    refute_includes body, '-ID'
    assert_includes body, "Where-Object { $_.VMId -eq '#{GUID}' -or $_.ID -eq '#{GUID}' }",
                    'the full scan answers alone — the refused hint rides nowhere'
  end
end
