# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The SCVMM NIC removal: the adapter comes off the machine; the pool
    # grants it carries are released by the plugin's destroy flow (the
    # contract's interface gates), not hidden inside this verb.
    # @param id [String] the VMId or SCVMM ID of the machine
    # @param network_adapter_id [String] the adapter's SCVMM GUID
    # @return [Hash] the removal verdict
    def remove_scvmm_vm_network_adapter(id:, network_adapter_id:, scvmm_id: nil)
      Fog::Hyperv::Utils::ScvmmDevices.scvmm_nic_execute(
        action: 'remove', id: id, scvmm_id: scvmm_id, network_adapter_id: network_adapter_id
      ) { |body| run_scvmm_script(body) }
    end
  end

  class Mock
    def remove_scvmm_vm_network_adapter(**args)
      requires args, :id, :network_adapter_id

      handle_mock_response(_method: 'remove_scvmm_vm_network_adapter')
    end
  end
end
