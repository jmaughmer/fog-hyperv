# Display-summary re-record for the SCVMM mock fixture.
#
# Replicates Fog::Hyperv::Compute::Real#scvmm_display_summary_body exactly --
# the D3 lookup (require_vm_snippet), the checkpoint count, and the four child
# sections with their SCVMM_VM_FIELDS / SCVMM_ADAPTER_FIELDS / SCVMM_DISK_FIELDS
# / SCVMM_DVD_FIELDS projections -- and emits it with fog's Fog-ScvmmJson
# (ConvertTo-Json -Compress -Depth 8). The fixture is the whole compound object
# (handle_mock_response reads it as-is; the Mock maps the vm section at the
# seam). Get-* only: it never writes to the server.
# Keep the projections in sync with
#   lib/fog/hyperv/utils/scvmm.rb (SCVMM_VM_FIELDS / SCVMM_ADAPTER_FIELDS /
#     SCVMM_DISK_FIELDS / SCVMM_DVD_FIELDS / require_vm_snippet)
#   lib/fog/hyperv/compute/requests/get_scvmm_vm_display_summary.rb.
#
# The driver substitutes __SCVMM_MODULE__ and __SCVMM_VM__ (the machine's VMId
# or SCVMM ID -- the D3 lookup answers either). This profile reads adapter and
# checkpoint children, so it rides the PRODUCT's WinRM channel -- the
# display-summary's own composition over Get-SCVMMServer -ComputerName
# localhost (the agent channel's adapter enumeration hangs).
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Import-Module '__SCVMM_MODULE__' -ErrorAction Stop | Out-Null
$script:FogVmmServer = Get-SCVMMServer -ComputerName localhost -TCPPort 8100 -ErrorAction Stop

$fogVM = @(Get-SCVirtualMachine -VMMServer $script:FogVmmServer |
  Where-Object { $_.VMId -eq '__SCVMM_VM__' -or $_.ID -eq '__SCVMM_VM__' }) |
  Select-Object -First 1
if ($null -eq $fogVM) {
  ConvertTo-Json -Compress -InputObject ([PSCustomObject]@{ fog_error = 'FOG_SCVMM_NOT_FOUND'; message = 'no virtual machine matches __SCVMM_VM__' })
  exit 0
}
$fogCheckpoints = @(Get-SCVMCheckpoint -VM $fogVM -VMMServer $script:FogVmmServer)
$fogOut = [PSCustomObject]@{
  vm = $fogVM | Select-Object VMId, ID, Name, HostName,
    @{Name='Status';Expression={[string]$_.Status}},
    Memory, CPUCount, Generation,
    IsHighlyAvailable, Location, CloudId, HostClusterName,
    @{Name='HasCheckpoints';Expression={@($_.VMCheckpoints | Where-Object { $_ }).Count -gt 0}}
  network_adapters = @(Get-SCVirtualNetworkAdapter -VM $fogVM -VMMServer $script:FogVmmServer |
    Select-Object Id, VMId, Name,
      @{Name='VMNetworkId';Expression={if ($_.VMNetwork) { [string]$_.VMNetwork.Id }}},
      @{Name='VMNetworkName';Expression={$_.VMNetwork.Name}},
      @{Name='VMSubnetId';Expression={if ($_.VMSubnet) { [string]$_.VMSubnet.Id }}},
      @{Name='VMSubnetName';Expression={$_.VMSubnet.Name}},
      @{Name='LogicalSwitchId';Expression={if ($_.LogicalSwitch) { [string]$_.LogicalSwitch.Id }}},
      @{Name='LogicalSwitchName';Expression={$_.LogicalSwitch.Name}},
      @{Name='PortClassificationId';Expression={if ($_.PortClassification) { [string]$_.PortClassification.Id }}},
      @{Name='PortClassificationName';Expression={$_.PortClassification.Name}},
      MACAddress, MACAddressType, MACAddressPoolId,
      IPV4AddressPoolId, IPV4Addresses, IPV6AddressPoolId, IPV6Addresses,
      VlanEnabled, VlanID, IsConnected)
  hard_drives = @(Get-SCVirtualDiskDrive -VM $fogVM -VMMServer $script:FogVmmServer |
    Select-Object Id, VMId, Name, Bus, Lun,
      @{Name='Path';Expression={ "$($_.VirtualHardDisk.Location)" }},
      @{Name='Size';Expression={ if ($_.VirtualHardDisk.MaximumSize) { $_.VirtualHardDisk.MaximumSize } else { $_.VirtualHardDisk.Size } }})
  dvd_drives = @(Get-SCVirtualDVDDrive -VM $fogVM -VMMServer $script:FogVmmServer |
    Select-Object Id, VMId, Name, Bus, Lun, ControllerType, Path, HostComputerPath)
  checkpoints_count = $fogCheckpoints.Count
}
ConvertTo-Json -Compress -Depth 8 -InputObject $fogOut
