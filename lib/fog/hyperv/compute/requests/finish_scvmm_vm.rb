# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The one-script post-create finisher: ONE shell pairs the requested
    # adapters to the live ones, settles static MACs + pool grants, pins any
    # template adapter, applies VLANs, IP grants, the cloud, and the
    # post-create settings, verifies, and starts — each a fixed idempotent step that halts
    # the rest on failure. The answer is ALWAYS the steps JSON (completed
    # false on a failed step), so the caller persists whatever succeeded.
    # @param id [String] the VMId or SCVMM ID of the machine
    # @param scvmm_id [String, nil] the cached-SCVMM-ID hint
    # @param network_adapters [Array<Hash>] the requested rows: index, mac_address,
    #   mac_address_pool, vlan_id, ipv4_address_pool, ip_address, ipv6_address_pool, ip6_address
    # @param avoid_macs [Array<String>] MACs the picker must not take
    # @param default_mac_pool [String, nil] the pool the extra-adapter pinning walks
    # @param host_group [String, nil] the pool scope when no default pool is named
    # @param existing_adapter_ids [Array<String>] the pre-create (template) adapter ids
    # @param cloud [String, nil] the cloud to assign after the create
    # @param preferred_owners [Array<String>] the ordered failover hosts
    # @param tpm_enabled [Boolean, nil] the true form refuses (no wire parameter exists)
    # @param dynamic_memory_enabled [Boolean, nil] the dynamic-memory setting
    # @param memory_minimum [Integer, nil] the dynamic-memory minimum (MB)
    # @param memory_maximum [Integer, nil] the dynamic-memory maximum (MB)
    # @param highly_available [Boolean, nil] the HA setting
    # @param start [Boolean] power the machine on once nothing failed
    # @return [Hash] vm (mapped row), network_adapters (mapped rows), steps (ledger), completed
    # rubocop:disable-next Metrics/ParameterLists -- the wire contract names every parameter
    def finish_scvmm_vm(id:, scvmm_id: nil, network_adapters: [], avoid_macs: [],
                        default_mac_pool: nil, host_group: nil, existing_adapter_ids: [],
                        cloud: nil, preferred_owners: nil, tpm_enabled: nil,
                        dynamic_memory_enabled: nil, memory_minimum: nil, memory_maximum: nil,
                        highly_available: nil, start: false)
      scvmm = Fog::Hyperv::Utils::Scvmm
      scvmm.scvmm_refuse_tpm!(tpm_enabled)
      intent = finish_scvmm_intent(
        id: id, scvmm_id: scvmm_id, network_adapters: network_adapters, avoid_macs: avoid_macs,
        default_mac_pool: default_mac_pool, host_group: host_group,
        existing_adapter_ids: existing_adapter_ids, cloud: cloud, preferred_owners: preferred_owners,
        dynamic_memory_enabled: dynamic_memory_enabled, memory_minimum: memory_minimum,
        memory_maximum: memory_maximum, highly_available: highly_available, start: start
      )
      reply = run_scvmm_script(finish_scvmm_body(intent))
      {
        vm: reply[:vm] && scvmm.vm_row(reply[:vm]),
        network_adapters: Fog::Hyperv.wrap_rows(reply[:network_adapters]).map { |row| scvmm.adapter_row(row) },
        steps: Fog::Hyperv.wrap_rows(reply[:steps]),
        completed: reply[:completed]
      }
    end

    private

    # Fail-closed validation, every MAC/VLAN/setting refused pre-wire (the
    # refuse-don't-repair shape the create rides): both references blank is a
    # caller bug, so it is named before any wire traffic.
    def finish_scvmm_intent(**intent)
      scvmm = Fog::Hyperv::Utils::Scvmm
      macmac = Fog::Hyperv::Utils::ScvmmMac
      missing_ref = intent[:id].to_s.strip.empty? && intent[:scvmm_id].to_s.strip.empty?
      raise ArgumentError, 'finish_scvmm_vm requires an id or an scvmm_id hint' if missing_ref

      intent[:network_adapters] = Array(intent[:network_adapters]).map do |nic|
        mac = nic[:mac_address].to_s.strip
        nic.merge(
          mac_address: mac.empty? ? nil : macmac.normalize_mac(mac, 'network adapter mac_address'),
          vlan_id: macmac.scvmm_vlan_id(nic[:vlan_id])
        )
      end
      intent[:avoid_macs] = Array(intent[:avoid_macs]).map { |mac| macmac.normalize_mac(mac, 'avoid_macs entry') }
      intent[:existing_adapter_ids] = Array(intent[:existing_adapter_ids]).map(&:to_s).reject(&:empty?)
      intent[:preferred_owners] = Array(intent[:preferred_owners]).map { |o| o.to_s.strip }.reject(&:empty?)
      unless intent[:dynamic_memory_enabled].nil?
        intent[:dynamic_memory_enabled] = scvmm.strict_bool(intent[:dynamic_memory_enabled], 'dynamic_memory_enabled')
      end
      intent[:highly_available] = scvmm.strict_bool(intent[:highly_available], 'highly_available') unless intent[:highly_available].nil?
      intent[:start] = intent[:start].nil? ? false : scvmm.strict_bool(intent[:start], 'start')
      intent[:memory_minimum] = scvmm.whole_number(intent[:memory_minimum], 'memory_minimum') if intent[:memory_minimum]
      intent[:memory_maximum] = scvmm.whole_number(intent[:memory_maximum], 'memory_maximum') if intent[:memory_maximum]
      intent
    end

    # One shell: the resolutions, the runner, the rows, the ten steps in their
    # fixed order, the answer.
    def finish_scvmm_body(intent)
      finish = Fog::Hyperv::Utils::ScvmmFinish
      [
        finish.scvmm_finish_resolutions(intent),
        finish.scvmm_finish_runner,
        finish.scvmm_finish_rows(intent),
        finish.scvmm_finish_step_pair(intent),
        finish.scvmm_finish_step_macs(intent),
        finish.scvmm_finish_step_grants(intent),
        finish.scvmm_finish_step_pin,
        finish.scvmm_finish_step_vlans(intent),
        finish.scvmm_finish_step_ips(intent),
        finish.scvmm_finish_step_cloud(intent),
        finish.scvmm_finish_step_settings(intent),
        finish.scvmm_finish_step_verify,
        finish.scvmm_finish_step_start(intent),
        finish.scvmm_finish_answer
      ].reject { |part| part.to_s.strip.empty? }.join("\n")
    end
  end

  class Mock
    # The fixture answers the same {vm, network_adapters, steps, completed}
    # shape with mapped rows — the finish path reads it with no machine behind
    # the client.
    def finish_scvmm_vm(**args)
      requires args, :id

      reply = handle_mock_response(_method: 'finish_scvmm_vm')
      {
        vm: reply[:vm] && Fog::Hyperv::Utils::Scvmm.vm_row(reply[:vm]),
        network_adapters: Fog::Hyperv.wrap_rows(reply[:network_adapters]).map do |row|
          Fog::Hyperv::Utils::Scvmm.adapter_row(row)
        end,
        steps: Fog::Hyperv.wrap_rows(reply[:steps]),
        completed: reply[:completed]
      }
    end
  end
end
