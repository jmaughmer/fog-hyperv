# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The MAC pool grant — the probe's post-create coupling: Grant-SCMACAddress
    # "allocates the next available physical address (MAC) from a MAC address
    # pool, AND ASSIGNS IT to a virtual network adapter", so it targets an
    # ALREADY-CREATED adapter and rides as its own step. The answer is the
    # re-read adapter row carrying the allocated address.
    # @param id [String] the VMId or SCVMM ID of the machine
    # @param network_adapter_id [String] the adapter's SCVMM GUID
    # @param mac_address_pool [String] the pool's name or GUID
    # @return [Hash] the adapter row after the grant
    def grant_scvmm_mac_address(id:, network_adapter_id:, mac_address_pool:)
      scvmm = Fog::Hyperv::Utils::Scvmm
      body = <<~PS
        #{scvmm.require_vm_snippet(id: id)}
        #{scvmm.require_adapter_snippet(id: network_adapter_id)}
        #{scvmm.require_pool_snippet(cmdlet: 'Get-SCMACAddressPool', name: mac_address_pool, label: 'MAC address pool')}
        $null = Grant-SCMACAddress -MACAddressPool $fogPool -VirtualNetworkAdapter $fogNic
        #{scvmm.require_adapter_snippet(id: network_adapter_id)}
        $fogOut = [PSCustomObject]@{ network_adapter = $fogNic | Select-Object #{scvmm::SCVMM_ADAPTER_FIELDS} }
        Fog-ScvmmJson $fogOut
      PS
      Fog::Hyperv::Utils::Scvmm.adapter_row(run_scvmm_script(body)[:network_adapter])
    end
  end

  class Mock
    def grant_scvmm_mac_address(**args)
      requires args, :id, :network_adapter_id, :mac_address_pool

      handle_mock_response(_method: 'grant_scvmm_mac_address')
    end
  end
end
