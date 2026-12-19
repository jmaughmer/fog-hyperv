# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The IP pool grant, Foreman's address first: when Foreman names the NIC's
    # address, that address is the grant's -IPAddress; when it does not, the
    # pool auto-allocates. The grant targets the ALREADY-CREATED adapter, and
    # the wire is the measured generic grant surface (object type + object id).
    # @param id [String] the VMId or SCVMM ID of the machine
    # @param network_adapter_id [String] the adapter's SCVMM GUID
    # @param ip_address_pool [String] the pool's name or GUID
    # @param ip_address [String,nil] Foreman's address for the NIC, if any
    # @return [String, nil] the granted address — a String, never a row
    def grant_scvmm_ip_address(id:, network_adapter_id:, ip_address_pool:, ip_address: nil, scvmm_id: nil)
      scvmm = Fog::Hyperv::Utils::Scvmm
      quoted = ip_address && Fog::Hyperv::Utils::PsQuote.quote(ip_address.to_s)
      echo = quoted || '$null'
      body = <<~PS
        #{scvmm.require_vm_snippet(id: id, scvmm_id: scvmm_id)}
        #{scvmm.require_adapter_snippet(id: network_adapter_id)}
        #{scvmm.require_pool_snippet(cmdlet: 'Get-SCStaticIPAddressPool', name: ip_address_pool, label: 'IP address pool')}
        $fogGrant = Grant-SCIPAddress -VMMServer $script:FogVmmServer -StaticIPAddressPool $fogPool -GrantToObjectType VirtualNetworkAdapter -GrantToObjectID $fogNic.Id#{" -IPAddress #{quoted}" if quoted}
        $fogOut = [PSCustomObject]@{
          ip_address = $(if ($fogGrant -and $fogGrant.IPAddress) { $fogGrant.IPAddress } else { #{echo} })
        }
        Fog-ScvmmJson $fogOut
      PS
      run_scvmm_script(body)[:ip_address]
    end
  end

  class Mock
    def grant_scvmm_ip_address(**args)
      requires args, :id, :network_adapter_id, :ip_address_pool

      handle_mock_response(_method: 'grant_scvmm_ip_address')[:ip_address]
    end
  end
end
