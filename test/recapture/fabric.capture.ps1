# READ-ONLY fabric re-record for the SCVMM mock fixture.
#
# Replicates Fog::Hyperv::Compute::Real#scvmm_fabric_body exactly — the same
# cmdlets, the same SCVMM_SECTION_FIELDS projections, the same calculated
# properties, the same SECTIONS order — and emits it with fog's Fog-ScvmmJson
# (ConvertTo-Json -Compress -Depth 8), so the capture is the wire shape the
# real request would have written. Get-* only: it never writes to the server.
# Keep the projection in sync with
#   lib/fog/hyperv/compute/requests/get_scvmm_fabric.rb
# (SCVMM_SECTION_CMDLETS / SCVMM_SECTION_FIELDS / SCVMM_SECTION_COMPUTED /
# scvmm_fabric_section_line) — the drift check fails when they diverge.
#
# The drift-check driver substitutes __SCVMM_MODULE__ (lab.env SCVMM_PS_MODULE,
# else the default install path) and runs this through the guest agent ON the
# VMM server, so the server identity is discovered at runtime rather than baked
# in; the sanitizer rewrites every identifier to an RFC 2606 placeholder.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Import-Module '__SCVMM_MODULE__'
$fogFqdn = if ($env:USERDNSDOMAIN) { "$env:COMPUTERNAME.$env:USERDNSDOMAIN" } else { $env:COMPUTERNAME }
$fogVmm = Get-SCVMMServer -ComputerName $fogFqdn

$fogSections = [ordered]@{}
$fogSections['server'] = [PSCustomObject]@{ name = $fogVmm.Name; product_version = $fogVmm.ProductVersion; fqdn = $fogFqdn }
$fogClusters = @(Get-SCVMHostCluster -VMMServer $fogVmm)
$fogSections['clusters'] = @($fogClusters | Select-Object Id, Name, Description, Status,
  @{n='VirtualizationPlatform';e={[string]$_.VirtualizationPlatform}})
$fogSections['hosts'] = @(Get-SCVMHost -VMMServer $fogVmm |
  Select-Object Id, Name, ComputerName, Fqdn, Status,
    @{n='HostClusterId';e={[string]$_.Data.HostClusterID}},
    @{n='HostGroupId';e={[string]$_.Data.HostGroupID}})
$fogSections['host_groups'] = @(Get-SCVMHostGroup -VMMServer $fogVmm | Select-Object Id, Name, Description, Path)
$fogSections['clouds'] = @(Get-SCCloud -VMMServer $fogVmm |
  Select-Object Id, Name, Description,
    @{n='HostGroupIds';e={@($_.HostGroup | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id })}})
$fogSections['storage_classifications'] = @(Get-SCStorageClassification -VMMServer $fogVmm | Select-Object Id, Name, Description)
$fogSections['csvs'] = @(
  $fogClusters | ForEach-Object {
    $fogCluster = $_
    @($fogCluster.SharedVolumes) | Where-Object { $null -ne $_ } | ForEach-Object {
      [PSCustomObject]@{ cluster_name = $fogCluster.Name; name = $_.Name; capacity = $_.Capacity; free_space = $_.FreeSpace }
    }
  }
)
$fogSections['vm_networks'] = @(Get-SCVMNetwork -VMMServer $fogVmm | Select-Object Id, Name, Description, LogicalNetworkId, LogicalNetworkName,
  @{n='IsolationType';e={[string]$_.IsolationType}})
$fogSections['vm_subnets'] = @(Get-SCVMSubnet -VMMServer $fogVmm | Select-Object Id, Name, VmNetworkId, Subnet, SubnetVlans, SupportsDhcp, LogicalNetworkDefinitionId)
$fogSections['logical_switches'] = @(Get-SCLogicalSwitch -VMMServer $fogVmm | Select-Object Id, Name, Description, EnableSriov)
$fogSections['port_classifications'] = @(Get-SCPortClassification -VMMServer $fogVmm | Select-Object Id, Name, Description)
$fogSections['mac_pools'] = @(Get-SCMACAddressPool -VMMServer $fogVmm | Select-Object Id, Name, MacAddressRangeStart, MacAddressRangeEnd, AvailableAddresses,
  @{n='HostGroupIds';e={@($_.HostGroups | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id })}})
$fogSections['ip_pools'] = @(Get-SCStaticIPAddressPool -VMMServer $fogVmm | Select-Object Id, Name, Subnet, IpAddressRangeStart, IpAddressRangeEnd, AvailableAddresses, VlanId, VmSubnetId,
  @{n='is_ipv6';e={$_.IsIPv6}})
$fogSections['vm_templates'] = @(Get-SCVMTemplate -VMMServer $fogVmm | Select-Object Id, Name, Description, Generation, CPUCount, DynamicMemoryEnabled, IsHighlyAvailable,
  @{n='OperatingSystem';e={$_.OperatingSystem.Name}})
$fogSections['hardware_profiles'] = @(Get-SCHardwareProfile -VMMServer $fogVmm | Select-Object Id, Name, Description, Generation, CPUCount, DynamicMemoryEnabled,
  DynamicMemoryMinimumMB, DynamicMemoryMaximumMB, IsHighlyAvailable, SecureBootEnabled, TpmEnabled)
$fogSections['guest_os_profiles'] = @(Get-SCGuestOSProfile -VMMServer $fogVmm | Select-Object Id, Name,
  @{n='OperatingSystem';e={$_.OperatingSystem.Name}})

ConvertTo-Json -Compress -Depth 8 -InputObject $fogSections