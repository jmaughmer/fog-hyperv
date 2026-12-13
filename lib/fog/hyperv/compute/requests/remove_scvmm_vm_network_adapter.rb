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
      scvmm = Fog::Hyperv::Utils::Scvmm
      body = <<~PS
        #{scvmm.require_vm_snippet(id: id, scvmm_id: scvmm_id)}
        #{scvmm.require_adapter_snippet(id: network_adapter_id)}
        $null = $fogNic | Remove-SCVirtualNetworkAdapter
        $fogOut = [PSCustomObject]@{ removed = $true }
        Fog-ScvmmJson $fogOut
      PS
      run_scvmm_script(body)
    end
  end

  class Mock
    def remove_scvmm_vm_network_adapter(**args)
      requires args, :id, :network_adapter_id

      handle_mock_response(_method: 'remove_scvmm_vm_network_adapter')
    end
  end
end
