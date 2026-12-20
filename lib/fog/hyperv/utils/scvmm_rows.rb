# frozen_string_literal: true

# Turns the rows that a script answers into the attributes of the models.
module Fog::Hyperv::Utils::Scvmm
  class << self
    # The SCVMM Status strings the design record names, mapped to the model's
    # VM_STATE enum. A status this map cannot name degrades to nil — the same
    # fail-open shape as the fabric's empty sections — so an unexpected wire
    # value never crashes a model merge.
    VM_STATE_MAP = {
      'running' => :Running, 'off' => :Off, 'stopped' => :Off, 'poweroff' => :Off,
      'starting' => :Starting, 'stopping' => :Stopping,
      'paused' => :Paused, 'saved' => :Saved
    }.freeze

    # A clone's generation comes from its template/source on the wire (1/2);
    # the model carries the enum symbols its own reads answer.
    VM_GENERATION_MAP = { 1 => :BIOS, 2 => :UEFI, '1' => :BIOS, '2' => :UEFI }.freeze

    def vm_state(status)
      VM_STATE_MAP[status.to_s.strip.downcase]
    end

    def vm_generation(value)
      VM_GENERATION_MAP[value.is_a?(String) ? value.strip : value]
    end

    # The row mapping: a cmdlet row answers the model's attribute names —
    # VMId IS Server#id, the SCVMM ID rides as scvmm_id, Memory is MB while
    # the model carries bytes — and every unmappable value degrades to nil
    # instead of crashing the merge it feeds.
    def vm_row(row)
      row ||= {}
      {
        id: row[:vm_id],
        scvmm_id: row[:id],
        name: row[:name],
        computer_name: row[:host_name],
        state: vm_state(row[:status]),
        scvmm_status: row[:status],
        memory_startup: row[:memory] && (row[:memory].to_i * 1_048_576),
        memory_minimum: row[:dynamic_memory_minimum_mb] && (row[:dynamic_memory_minimum_mb].to_i * 1_048_576),
        memory_maximum: row[:dynamic_memory_maximum_mb] && (row[:dynamic_memory_maximum_mb].to_i * 1_048_576),
        dynamic_memory_enabled: row[:dynamic_memory_enabled],
        processor_count: row[:cpu_count],
        generation: vm_generation(row[:generation]),
        is_clustered: row[:is_highly_available],
        highly_available: row[:is_highly_available],
        preferred_owners: Fog::Hyperv.wrap_rows(row[:cluster_preferred_owner]),
        tpm_enabled: row[:tpm_enabled],
        path: row[:location],
        cloud_id: row[:cloud_id],
        host_cluster_name: row[:host_cluster_name],
        notes: row[:description]
      }
    end

    # The adapter-row normalizer: PS 5.1 answers {} where the contract promises
    # null, and a single address can ride a bare scalar where the contract
    # promises an array — every row crosses through here before the model sees
    # it (wrap_rows is the one wrap).
    def adapter_row(row)
      return nil if row.nil?

      normalized = row.each_with_object({}) do |(key, value), out|
        out[key] = value == {} ? nil : value
      end
      normalized[:ipv4_addresses] = Fog::Hyperv.wrap_rows(normalized[:ipv4_addresses])
      normalized[:ipv6_addresses] = Fog::Hyperv.wrap_rows(normalized[:ipv6_addresses])
      normalized
    end

    # The create answer's row: `:id` carries the VM ID (or
    # the SCVMM `ID` while unplaced) so the consumer's uuid is never blank.
    def create_vm_row(row)
      mapped = vm_row(row)
      mapped[:id] = mapped[:id].to_s.strip.empty? ? mapped[:scvmm_id] : mapped[:id]
      mapped
    end
  end
end
