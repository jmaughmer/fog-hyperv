# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The MAC addresses of every machine in one shell. Each row has both ids of its machine; the
    # Hyper-V id is null until the machine is placed.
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
