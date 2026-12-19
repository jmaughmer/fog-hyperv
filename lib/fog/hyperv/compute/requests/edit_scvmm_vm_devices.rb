# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # Every adapter and disk change of one machine edit, in ONE shell that is
    # never retried. Removals run first, then changes, then additions. The
    # answer is always the steps, with completed false after a failed one.
    # @param id [String] the VMId or SCVMM ID of the machine
    # @param scvmm_id [String, nil] the cached-SCVMM-ID hint
    # @param network_adapters [Array<Hash>] rows with action: add, set, or remove; a
    #   set or remove names network_adapter_id and may name revoke_ip_addresses; an
    #   add or set names the settings to write (see ScvmmDevices::ADAPTER_SETTINGS)
    # @param hard_drives [Array<Hash>] rows with action: add (bus, lun, file_name, size,
    #   controller_type, path), remove (hard_disk_drive_id), or expand (that id and size)
    # @param storage_classification [String, nil] the class of every added disk
    # @return [Hash] steps (name, target, result, message), network_adapters (the action, id,
    #   mac_address, and from_pool of each row that wrote a MAC address), and completed
    def edit_scvmm_vm_devices(id:, scvmm_id: nil, network_adapters: [], hard_drives: [], storage_classification: nil)
      devices = Fog::Hyperv::Utils::ScvmmDevices
      intent = devices.scvmm_devices_intent(id: id, scvmm_id: scvmm_id, network_adapters: network_adapters,
                                            hard_drives: hard_drives, storage_classification: storage_classification)
      reply = run_scvmm_script(devices.scvmm_devices_body(intent))
      { steps: Fog::Hyperv.wrap_rows(reply[:steps]), network_adapters: Fog::Hyperv.wrap_rows(reply[:network_adapters]),
        completed: reply[:completed] }
    end
  end

  class Mock
    def edit_scvmm_vm_devices(**args)
      requires args, :id

      reply = handle_mock_response(_method: 'edit_scvmm_vm_devices')
      { steps: Fog::Hyperv.wrap_rows(reply[:steps]), network_adapters: Fog::Hyperv.wrap_rows(reply[:network_adapters]),
        completed: reply[:completed] }
    end
  end
end
