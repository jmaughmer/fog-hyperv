# frozen_string_literal: true

require 'test_helper'
require 'fog/hyperv/compute/requests/finish_scvmm_vm'
require 'fog/hyperv/compute/models/server'
require_relative '../../support/recording_client'

# The finisher's contract on the recording client: every refusal names
# itself before any wire traffic, the ten steps compose in their fixed order
# with every reference resolved ahead of the first mutation, the runner rides
# the hashtable state, the step gates hold, and the mapped answer shape is
# the contract's {vm, network_adapters, steps, completed}.
class UnitScvmmFinishTest < Minitest::Test
  VM_ID = '416e49fd-28dd-413c-9743-aa3e69e4807d'
  SCVMM_ID = '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709'

  STEP_ORDER = %w[
    pair_adapters set_static_macs grant_pool_records pin_template_adapters
    set_vlans grant_ip_addresses assign_cloud post_create_settings
    verify_machine start_machine
  ].freeze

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

  def finish(**overrides)
    @client.finish_scvmm_vm(id: SCVMM_ID, **overrides)
  end

  def last_script
    @client.recorded_shells.last[1]
  end

  # --- the refusals, every one before any wire ---------------------------------

  def test_a_blank_reference_is_refused_before_any_wire
    error = assert_raises(ArgumentError) { finish(id: '  ') }
    assert_includes error.message, 'id'
    assert_empty @client.recorded_shells
  end

  def test_tpm_true_and_false_ride_the_settings_step
    answer('{}')
    finish(id: SCVMM_ID, tpm_enabled: true)

    assert_includes last_script, "$fogSplat['TPMEnabled'] = $true"
    assert_includes last_script, 'Get-Command Set-SCVirtualMachine',
                    'the finisher checks the cmdlet inside the step, keeping the JSON ledger'
    refute_includes last_script, "Fog-Step 'post_create_settings' 'dynamic memory, HA, preferred owners'",
                    'the step target names TPM now'

    answer('{}')
    finish(id: SCVMM_ID, tpm_enabled: false)

    assert_includes last_script, "$fogSplat['TPMEnabled'] = $false", 'the false form disables the TPM'
    assert_includes last_script, "Fog-Step 'post_create_settings' 'dynamic memory, HA, preferred owners, TPM'"
  end

  def test_the_finisher_composes_no_tpm_guard_before_the_steps
    answer('{}')
    finish(id: SCVMM_ID, tpm_enabled: true)
    script = last_script

    refute_includes script[0...script.index('function Fog-Step')], 'Get-Command Set-SCVirtualMachine',
                    'no top-level guard aborts the script before the ledger runner'
  end

  def test_the_finisher_guards_the_gen_1_and_older_server_cases_inside_the_step
    answer('{}')
    finish(id: SCVMM_ID, tpm_enabled: true)
    script = last_script

    assert_includes script, "$fogSplat.ContainsKey('TPMEnabled')"
    assert_includes script, "$fogSplat['TPMEnabled'] -eq $true -and $fogVM.Generation -ne 2"
    assert_includes script, 'TPM is not supported by Set-SCVirtualMachine on this SCVMM server'
  end

  def test_a_malformed_row_mac_is_refused_before_any_wire
    error = assert_raises(ArgumentError) do
      finish(id: SCVMM_ID, network_adapters: [{ mac_address: 'zz:zz:zz' }])
    end
    assert_includes error.message, 'mac_address'
    assert_empty @client.recorded_shells
  end

  def test_an_out_of_range_vlan_is_refused
    assert_raises(ArgumentError) { finish(id: SCVMM_ID, network_adapters: [{ vlan_id: 0 }]) }
    assert_raises(ArgumentError) { finish(id: SCVMM_ID, network_adapters: [{ vlan_id: 4095 }]) }
  end

  def test_a_non_boolean_start_and_a_non_whole_memory_are_refused
    assert_raises(ArgumentError) { finish(id: SCVMM_ID, start: 'yes') }
    assert_raises(ArgumentError) { finish(id: SCVMM_ID, memory_minimum: 1.5) }
  end

  # --- the composition ----------------------------------------------------------

  def test_the_ten_steps_compose_in_their_fixed_order
    answer('{}')
    finish(id: SCVMM_ID)
    script = last_script
    indices = STEP_ORDER.map { |name| script.index("'#{name}'") }
    indices.each_with_index do |index, position|
      refute_nil index, "step #{STEP_ORDER[position]} never composed"
      next if position + 1 >= indices.size

      assert_operator index, :<, indices[position + 1], "#{STEP_ORDER[position]} composes out of order"
    end
  end

  def test_every_reference_resolves_before_the_first_step_runs
    answer('{}')
    finish(id: SCVMM_ID, cloud: 'lab-cloud', default_mac_pool: 'lab-pool',
           preferred_owners: ['node1.example.com'],
           network_adapters: [{ mac_address_pool: 'lab-pool', ipv4_address_pool: 'v4-pool' }])
    script = last_script
    runner_at = script.index('function Fog-Step')

    refute_nil runner_at, 'the step runner never composed'
    %w[Get-SCVirtualMachine Get-SCVirtualNetworkAdapter Get-SCCloud Get-SCMACAddressPool
       Get-SCStaticIPAddressPool Get-SCVMHost].each do |cmdlet|
      at = script.index(cmdlet)

      refute_nil at, "#{cmdlet} never composed"
      assert_operator at, :<, runner_at, "#{cmdlet} resolves after the first step"
    end
  end

  # --- the empty-address guards: a MAC-less row on a MAC-less adapter --------

  def test_the_static_mac_step_guards_the_empty_address
    answer('{}')
    finish(id: SCVMM_ID, network_adapters: [{ index: 0 }])

    assert_match(/if \(-not \$fogWant\) \{ continue \}/, last_script,
                 'a row that names no MAC and an adapter that carries none must skip the ' \
                 'write — the empty-address write is never the answer')
  end

  def test_the_grant_step_guards_the_empty_address
    answer('{}')
    finish(id: SCVMM_ID, network_adapters: [{ mac_address_pool: 'lab-pool' }])

    assert_match(/if \(-not \$fogHex\) \{ continue \}/, last_script,
                 'a pool row with no address anywhere must skip the grant, never compose one')
  end

  def test_verify_accepts_the_mac_less_adapter
    answer('{}')
    finish(id: SCVMM_ID, network_adapters: [{ index: 0 }])
    script = last_script

    assert_match(/if \(-not \$fogNicHex -and -not \$fogPair\.row\.mac_address\) \{ continue \}/, script,
                 'a MAC-less adapter has nothing to verify Static — the honest fabric state must finish')

    dynamic_sweep = '\$fogDynamicLeft = @\(\$fogState\.Adapters \| Where-Object ' \
                    '\{ "\$\(\$_\.MACAddressType\)" -ne \'Static\' -and "\$\(\$_\.MACAddress\)" \}\)'

    assert_match(Regexp.new(dynamic_sweep),
                 script, 'the Dynamic-left sweep counts only adapters that CARRY an address')
  end

  def test_the_runner_rides_the_hashtable_state
    answer('{}')
    finish(id: SCVMM_ID)
    script = last_script

    assert_includes script, '$fogState = @{ Failed = $false; Steps = New-Object System.Collections.ArrayList }'
    assert_includes script, '$fogState.Steps.Add'
    assert_includes script, '$fogState.Failed = $true'
  end

  def test_the_answer_is_always_the_steps_json
    answer('{}')
    finish(id: SCVMM_ID)
    script = last_script

    assert_includes script, 'vm = $(if ($fogState.VM)'
    assert_includes script, 'network_adapters = @($fogState.Adapters'
    assert_includes script, 'steps = @($fogState.Steps)'
    assert_includes script, 'completed = (-not $fogState.Failed)'
    assert_includes script, 'Fog-ScvmmJson $fogOut'
  end

  def test_a_shared_pool_resolves_once_across_rows
    answer('{}')
    finish(id: SCVMM_ID, network_adapters: [{ mac_address_pool: 'shared-pool' },
                                            { mac_address_pool: 'shared-pool' }])
    script = last_script

    assert_equal 1, script.scan('Get-SCMACAddressPool -VMMServer').size, 'the memoized ref resolves once'
    assert_includes script, "$fogRowPools['0.mac']"
    assert_includes script, "$fogRowPools['1.mac']"
  end

  def test_the_owner_resolution_keeps_the_callers_order
    answer('{}')
    finish(id: SCVMM_ID, preferred_owners: ['node-b.example.com', 'node-a.example.com'])
    script = last_script
    b_at = script.index("'node-b.example.com'")
    a_at = script.index("'node-a.example.com'")

    refute_nil b_at
    assert_operator b_at, :<, a_at, 'the failover priority is the caller array verbatim'
  end

  # --- the step gates -----------------------------------------------------------

  def test_the_cloud_step_gates_on_named_and_differing
    answer('{}')
    finish(id: SCVMM_ID, cloud: 'lab-cloud')

    assert_includes last_script, '$null -ne $fogCloud -and [string]$fogVM.CloudId -ne [string]$fogCloud.Id'

    answer('{}')
    finish(id: SCVMM_ID)

    assert_includes last_script, "Fog-Step 'assign_cloud' 'cloud' { $false }"
  end

  def test_the_settings_step_applies_only_the_named_values
    answer('{}')
    finish(id: SCVMM_ID, highly_available: false)
    script = last_script

    assert_includes script, "$fogSplat['HighlyAvailable'] = $false"
    refute_match(/\$fogSplat\['DynamicMemoryEnabled'\]/, script)
    refute_match(/\$fogSplat\['ClusterPreferredOwner'\]/, script)
    assert_includes script, 'require the machine Off', 'the off-guard rides the named settings'
  end

  def test_the_settings_step_sends_no_memory_bounds_when_dynamic_memory_is_off
    answer('{}')
    finish(id: SCVMM_ID, dynamic_memory_enabled: false, memory_minimum: 1024, memory_maximum: 8192)
    script = last_script

    assert_includes script, "$fogSplat['DynamicMemoryEnabled'] = $false"
    refute_match(/\$fogSplat\['DynamicMemoryM(in|ax)imumMB'\]/, script)
  end

  def test_the_settings_step_sends_memory_bounds_when_dynamic_memory_is_on_or_unnamed
    [true, nil].each do |flag|
      answer('{}')
      finish(id: SCVMM_ID, dynamic_memory_enabled: flag, memory_minimum: 1024, memory_maximum: 8192)

      assert_includes last_script, "$fogSplat['DynamicMemoryMinimumMB'] = 1024", "flag #{flag.inspect}"
      assert_includes last_script, "$fogSplat['DynamicMemoryMaximumMB'] = 8192", "flag #{flag.inspect}"
    end
  end

  def test_the_start_step_gates_on_the_flag_and_the_status
    answer('{}')
    finish(id: SCVMM_ID, start: true)

    assert_includes last_script, '$true -and $null -ne $fogState.VM'

    answer('{}')
    finish(id: SCVMM_ID)

    assert_includes last_script, '$false -and $null -ne $fogState.VM'
  end

  def test_the_pin_step_walks_the_default_pool_and_throws_on_exhaustion
    answer('{}')
    finish(id: SCVMM_ID, default_mac_pool: 'lab-pool')
    script = last_script

    assert_includes script, '$fogMacPool.MACAddressRangeStart'
    assert_includes script, "throw 'the MAC address pool is exhausted"
    assert_includes script, 'Set-SCVirtualNetworkAdapter -MACAddress $fogPickedMac -MACAddressType Static'
    assert_includes script, 'Grant-SCMACAddress -MACAddressPool $fogMacPool -VirtualNetworkAdapter $fogExtra'
  end

  # --- the mapped answer ---------------------------------------------------------

  def test_the_mock_answers_the_mapped_shape
    was_mocking = Fog.mocking?
    Fog.mock!
    client = Fog::Compute.new(provider: :hyperv, hyperv_username: 'u', hyperv_password: 'p')
    reply = client.finish_scvmm_vm(id: VM_ID)

    assert reply[:completed]
    assert_equal '31e2f3a4-b5c6-4d7e-8f90-a1b2c3d4e5f6', reply[:vm][:id]
    assert_equal 4096 * 1_048_576, reply[:vm][:memory_startup]
    assert_equal 1, reply[:network_adapters].size
    assert_equal ['192.0.2.10'], reply[:network_adapters].first[:ipv4_addresses]
    assert_equal 'Static', reply[:network_adapters].first[:mac_address_type]
    assert_equal %w[pair_adapters set_static_macs verify_machine start_machine],
                 reply[:steps].map { |step| step[:name] }
  ensure
    Fog.unmock! unless was_mocking
  end

  # --- the post-create settings row mapping + the model surface ------------------

  def test_the_vm_row_maps_the_n32_fields
    row = Fog::Hyperv::Utils::Scvmm.vm_row(
      vm_id: VM_ID, id: SCVMM_ID, name: 'vm-1', status: 'Off', memory: 2048,
      dynamic_memory_enabled: true, dynamic_memory_minimum_mb: 512, dynamic_memory_maximum_mb: 8192,
      is_highly_available: true, cluster_preferred_owner: [{ 'Name' => 'node1.example.com' }],
      tpm_enabled: false
    )

    assert row[:dynamic_memory_enabled]
    assert_equal 512 * 1_048_576, row[:memory_minimum]
    assert_equal 8192 * 1_048_576, row[:memory_maximum]
    assert row[:highly_available]
    assert_equal [{ 'Name' => 'node1.example.com' }], row[:preferred_owners]
    refute row[:tpm_enabled]
  end

  def test_the_server_model_carries_the_n32_attributes_off_the_wire
    attributes = Fog::Hyperv::Compute::Server.attributes

    assert_includes attributes, :highly_available
    assert_includes attributes, :preferred_owners
    assert_includes Fog::Hyperv::NON_WIRE_ATTRIBUTES, :highly_available
    assert_includes Fog::Hyperv::NON_WIRE_ATTRIBUTES, :preferred_owners
    refute_includes Fog::Hyperv::NON_WIRE_ATTRIBUTES, :tpm_enabled,
                    'tpm_enabled rides the wire (the guarded projection), not the non-wire list'
    assert_includes Fog::Hyperv::Compute::Server::SCVMM_ONLY_ATTRIBUTES, :tpm_enabled
    assert_includes Fog::Hyperv::Compute::Server.non_wire_attributes, :tpm_enabled
    refute_includes Fog::Hyperv::Compute::Server.wire_attributes, :tpm_enabled
  end
end
