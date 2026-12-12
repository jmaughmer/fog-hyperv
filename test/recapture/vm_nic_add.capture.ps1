# NIC-add re-record for the SCVMM mock fixture (ADR 0003 11.4(b)).
#
# Replicates Fog::Hyperv::Compute::Real#add_scvmm_vm_network_adapter for the
# measured-landable shape -- the D3 lookup, the VM-network object resolution
# (nic_object_resolutions: name OR id), and New-SCVirtualNetworkAdapter with
# the named fabric parameters plus -Synthetic (a Generation-2 machine refuses
# the default NIC type) -- then projects the created adapter through
# SCVMM_ADAPTER_FIELDS and emits it with fog's Fog-ScvmmJson
# (ConvertTo-Json -Compress -Depth 8). The binding rides the adapter's TYPED
# references (bc8477e: the flat VMNetworkId properties are measured absent).
#
# This is a WRITE verb against the scratch VM's own adapter set -- the same
# wire the product's no-LS add rides (battery leg 2c: lands clean, adapter +1;
# the with-LS add is refused before any wire, so no LS parameter rides here,
# and the lab carries no VM subnet to bind). It rides the PRODUCT's WinRM
# channel -- the agent channel's adapter surface hangs (evidence 25/33).
# Keep the composition in sync with
#   lib/fog/hyperv/utils/scvmm.rb (SCVMM_ADAPTER_FIELDS, NIC_OBJECT_REFS,
#     require_vm_snippet, nic_object_resolutions, nic_param_parts)
#   lib/fog/hyperv/compute/requests/add_scvmm_vm_network_adapter.rb.
#
# The driver substitutes __SCVMM_MODULE__, __SCVMM_VM__ (the machine's VMId or
# SCVMM ID), and __SCVMM_VMNET__ (the VM network's id or name).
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
$fogNicNetwork = @(Get-SCVMNetwork -VMMServer $script:FogVmmServer |
  Where-Object { $_.Id -eq '__SCVMM_VMNET__' -or $_.Name -eq '__SCVMM_VMNET__' }) |
  Select-Object -First 1
if ($null -eq $fogNicNetwork) {
  ConvertTo-Json -Compress -InputObject ([PSCustomObject]@{ fog_error = 'FOG_SCVMM_NOT_FOUND'; message = 'no VM network matches the name or id given' })
  exit 0
}
$fogNic = New-SCVirtualNetworkAdapter -VM $fogVM -VMNetwork $fogNicNetwork -Synthetic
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
