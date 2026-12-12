# NIC-set re-record for the SCVMM mock fixture (ADR 0003 11.4(b)).
#
# Replicates Fog::Hyperv::Compute::Real#set_scvmm_vm_network_adapter for the
# measured-benign shape -- the D3 lookup, the adapter resolution inside it
# (require_adapter_snippet), the VM-network object resolution, and
# Set-SCVirtualNetworkAdapter carrying the named fabric parameters (the
# battery leg 2a benign edit: same network, no LS ask -- Set- carries NO
# logical-switch parameter, measured), then re-resolves the adapter and
# projects the re-read row through SCVMM_ADAPTER_FIELDS, emitted with fog's
# Fog-ScvmmJson (ConvertTo-Json -Compress -Depth 8). The answer is the re-read
# row, so the caller merges what SCVMM now vouches for.
#
# This is a WRITE verb against the scratch VM's own adapter set. It rides the
# PRODUCT's WinRM channel -- the agent channel's adapter surface hangs
# (evidence 25/33). Keep the composition in sync with
#   lib/fog/hyperv/utils/scvmm.rb (SCVMM_ADAPTER_FIELDS, NIC_OBJECT_REFS,
#     require_vm_snippet, require_adapter_snippet, nic_object_resolutions,
#     nic_param_parts)
#   lib/fog/hyperv/compute/requests/set_scvmm_vm_network_adapter.rb.
#
# The driver substitutes __SCVMM_MODULE__, __SCVMM_VM__ (the machine's VMId or
# SCVMM ID), __SCVMM_ADAPTER__ (the adapter's SCVMM GUID), and __SCVMM_VMNET__
# (the VM network's id or name).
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
$fogNic = @(Get-SCVirtualNetworkAdapter -VM $fogVM -VMMServer $script:FogVmmServer |
  Where-Object { $_.Id -eq '__SCVMM_ADAPTER__' }) |
  Select-Object -First 1
if ($null -eq $fogNic) {
  ConvertTo-Json -Compress -InputObject ([PSCustomObject]@{ fog_error = 'FOG_SCVMM_NOT_FOUND'; message = 'no virtual network adapter matches __SCVMM_ADAPTER__' })
  exit 0
}
$fogNicNetwork = @(Get-SCVMNetwork -VMMServer $script:FogVmmServer |
  Where-Object { $_.Id -eq '__SCVMM_VMNET__' -or $_.Name -eq '__SCVMM_VMNET__' }) |
  Select-Object -First 1
if ($null -eq $fogNicNetwork) {
  ConvertTo-Json -Compress -InputObject ([PSCustomObject]@{ fog_error = 'FOG_SCVMM_NOT_FOUND'; message = 'no VM network matches the name or id given' })
  exit 0
}
$null = $fogNic | Set-SCVirtualNetworkAdapter -VMNetwork $fogNicNetwork
$fogNic = @(Get-SCVirtualNetworkAdapter -VM $fogVM -VMMServer $script:FogVmmServer |
  Where-Object { $_.Id -eq '__SCVMM_ADAPTER__' }) |
  Select-Object -First 1
if ($null -eq $fogNic) {
  ConvertTo-Json -Compress -InputObject ([PSCustomObject]@{ fog_error = 'FOG_SCVMM_NOT_FOUND'; message = 'no virtual network adapter matches __SCVMM_ADAPTER__' })
  exit 0
}
$fogOut = [PSCustomObject]@{ network_adapter = $fogNic | Select-Object Id, VMId, Name,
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
  VlanEnabled, VlanID, IsConnected }
ConvertTo-Json -Compress -Depth 8 -InputObject $fogOut
