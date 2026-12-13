# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The batch adapter MAC read: every SCVMM machine's NIC addresses in ONE
    # shell — 50 machines never pay 50 per-node reads. Each row names the
    # machine by BOTH identity shapes (the unplaced machine's VMId is null
    # until placement; the SCVMM ID always answers) and carries the MAC as
    # the wire projects it — the plugin normalizes through the one path.
    # @return [Array<Hash>] the adapter rows
    def get_scvmm_vm_network_adapters # rubocop:disable Naming/AccessorMethodName -- the contract names the read
      body = <<~PS
        $fogFields = @(
          @{Name='vm_id';Expression={ if ($null -ne $_.VMId) { [string]$_.VMId } else { $null } }},
          @{Name='scvmm_id';Expression={ if ($null -ne $_.VM -and $null -ne $_.VM.ID) { [string]$_.VM.ID } else { $null } }},
          @{Name='MACAddress';Expression={ $_.MACAddress }}
        )
        $fogOut = [PSCustomObject]@{
          network_adapters = @(Get-SCVirtualNetworkAdapter -VMMServer $script:FogVmmServer -All | Select-Object $fogFields)
        }
        Fog-ScvmmJson $fogOut
      PS
      Fog::Hyperv.wrap_rows(run_scvmm_script(body, retryable: true)[:network_adapters])
    end
  end

  class Mock
    def get_scvmm_vm_network_adapters # rubocop:disable Naming/AccessorMethodName -- the contract names the read
      Fog::Hyperv.wrap_rows(handle_mock_response(_method: 'get_scvmm_vm_network_adapters'))
    end
  end
end
