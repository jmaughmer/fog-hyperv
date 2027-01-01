# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The MAC addresses of every machine in one shell. Each row has both ids of its machine; the
    # Hyper-V id is null until the machine is placed.
    # @return [Array<Hash>] the adapter rows
    def get_scvmm_vm_network_adapters # rubocop:disable Naming/AccessorMethodName -- the contract names the read
      body = <<~PS
        $fogRows = @(Get-SCVirtualMachine -VMMServer $script:FogVmmServer | ForEach-Object {
          $fogVm = $_
          @($fogVm.VirtualNetworkAdapters) | Where-Object { -not [string]::IsNullOrWhiteSpace($_.MACAddress) } | ForEach-Object {
            [PSCustomObject]@{
              vm_id = if ($null -ne $fogVm.VMId) { [string]$fogVm.VMId } else { $null }
              scvmm_id = if ($null -ne $fogVm.ID) { [string]$fogVm.ID } else { $null }
              MACAddress = $_.MACAddress
            }
          }
        })
        $fogOut = [PSCustomObject]@{
          network_adapters = $fogRows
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
