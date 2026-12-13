# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The IP pool release: the granted address goes back to the pool when the
    # adapter or the machine goes — the plugin's destroy flow names it, the
    # verb stays a single resolve-and-revoke.
    # @param id [String] the VMId or SCVMM ID of the machine
    # @param network_adapter_id [String] the adapter's SCVMM GUID
    # @param ip_address [String] the address to release
    # @return [Hash] the revocation verdict
    def revoke_scvmm_ip_address(id:, network_adapter_id:, ip_address:, scvmm_id: nil)
      scvmm = Fog::Hyperv::Utils::Scvmm
      quoted = Fog::Hyperv::Utils::PsQuote.quote(ip_address.to_s)
      body = <<~PS
        #{scvmm.require_vm_snippet(id: id, scvmm_id: scvmm_id)}
        #{scvmm.require_adapter_snippet(id: network_adapter_id)}
        $fogAlloc = @(Get-SCIPAddress -VMMServer $script:FogVmmServer -IPAddress #{quoted} -GrantToObjectID $fogNic.Id -Assigned) |
          Select-Object -First 1
        if ($null -eq $fogAlloc) {
          #{scvmm.not_found_sentinel('allocated address', ip_address)}
          return
        }
        $null = Revoke-SCIPAddress -VMMServer $script:FogVmmServer -AllocatedIPAddress $fogAlloc -ReturnToPool -Force
        $fogOut = [PSCustomObject]@{ revoked = $true }
        Fog-ScvmmJson $fogOut
      PS
      run_scvmm_script(body)
    end
  end

  class Mock
    def revoke_scvmm_ip_address(**args)
      requires args, :id, :network_adapter_id, :ip_address

      handle_mock_response(_method: 'revoke_scvmm_ip_address')
    end
  end
end
