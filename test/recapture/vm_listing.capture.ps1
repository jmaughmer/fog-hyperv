# VM listing re-record for the SCVMM mock fixture (ADR 0003 11.4(b)).
#
# Replicates Fog::Hyperv::Compute::Real#scvmm_vm_listing_body exactly -- the
# same Get-SCVirtualMachine, the same SCVMM_VM_FIELDS projection (including the
# calculated Status and HasCheckpoints properties) -- and emits it with fog's
# Fog-ScvmmJson (ConvertTo-Json -Compress -Depth 8). The wire answer wraps the
# rows in a `vms` key; the fixture is the trimmed row array (what
# handle_mock_response reads). Get-* only: it never writes to the server.
# Keep the projection in sync with
#   lib/fog/hyperv/utils/scvmm.rb (SCVMM_VM_FIELDS)
#   lib/fog/hyperv/compute/requests/get_scvmm_vm.rb (scvmm_vm_listing_body).
#
# Runs against a scratch VM's lifecycle (test/recapture/vm_lifecycle.sh): the
# listing is captured at the D3 async window (the VM present, VMId still null
# pre-placement) and again once placed. The driver substitutes __SCVMM_MODULE__.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Import-Module '__SCVMM_MODULE__' -ErrorAction Stop | Out-Null
$script:FogVmmServer = Get-SCVMMServer -ComputerName localhost -TCPPort 8100 -ErrorAction Stop

$fogOut = [PSCustomObject]@{
  vms = @(Get-SCVirtualMachine -VMMServer $script:FogVmmServer |
    Select-Object VMId, ID, Name, HostName,
      @{Name='Status';Expression={[string]$_.Status}},
      Memory, CPUCount, Generation,
      IsHighlyAvailable, Location, CloudId, HostClusterName,
      @{Name='HasCheckpoints';Expression={@($_.VMCheckpoints | Where-Object { $_ }).Count -gt 0}})
}
ConvertTo-Json -Compress -Depth 8 -InputObject $fogOut
