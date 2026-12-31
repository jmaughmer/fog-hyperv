# The direct-mode semantics harness's stub surface: every Hyper-V and
# Failover Cluster cmdlet the composed direct bodies call, answering fixture
# rows from $env:HV_SCVMM_FIXTURES (a JSON file: cmdlet name -> array of row
# objects) and recording every call with its bound parameters to
# $env:HV_SCVMM_CALLLOG (one line per call). The composed scripts run as
# shipped; the cmdlets do not — functions shadow cmdlets in PowerShell's
# resolution order, so no Hyper-V module is needed for the override to hold.
#
# Two marker semantics ride the fixtures:
# - a row carrying '__throw' makes its cmdlet THROW that message (the
#   failed-leg scenarios: a leg that answers nothing proves its catch);
# - a Get-VM call with -Id whose fixture holds no matching row THROWS, the
#   miss a real -ErrorAction Stop resolution gives on a machine that is
#   not there.

function script:Fog-StubRecord([string]$cmdlet, $bound) {
  $parts = @($bound.Keys | Sort-Object | ForEach-Object { "$_=$(Fog-StubFmt $bound[$_])" })
  $line = $cmdlet
  if ($parts.Count -gt 0) { $line = "$cmdlet $($parts -join ' ')" }
  Add-Content -Path $env:HV_SCVMM_CALLLOG -Value $line
}

# A bound value's readable identity: a resolved object rides its Id (or Name),
# an array its members' join, a scalar its string form.
function script:Fog-StubFmt($value) {
  if ($null -eq $value) { return '$null' }
  if ($value -is [System.Array]) {
    return (@($value | ForEach-Object { Fog-StubFmt $_ }) -join ',')
  }
  if ($value -is [System.Management.Automation.PSCustomObject]) {
    if ($value.PSObject.Properties['Id']) { return [string]$value.Id }
    if ($value.PSObject.Properties['Name']) { return [string]$value.Name }
    return ($value | ConvertTo-Json -Compress -Depth 3)
  }
  [string]$value
}

function script:Fog-StubRows([string]$cmdlet) {
  $fixtures = Get-Content -Raw -Path $env:HV_SCVMM_FIXTURES | ConvertFrom-Json
  $property = $fixtures.PSObject.Properties[$cmdlet]
  if ($null -eq $property -or $null -eq $property.Value) { return @() }
  return @($property.Value)
}

# The rows for a read leg whose failure the composed catch must absorb: a
# '__throw' marker row answers a throw instead of rows.
function script:Fog-StubLegRows([string]$cmdlet) {
  $rows = Fog-StubRows $cmdlet
  $first = @($rows) | Select-Object -First 1
  if ($null -ne $first -and $first.PSObject.Properties['__throw']) { throw [string]$first.__throw }
  $rows
}

# ---- the machine reads ----------------------------------------------------------

function Get-VM {
  [CmdletBinding()]
  param($Id, $Name)
  Fog-StubRecord 'Get-VM' $PSBoundParameters
  $rows = @(Fog-StubRows 'Get-VM')
  if ($PSBoundParameters.ContainsKey('Id')) {
    $match = @($rows | Where-Object { [string]$_.Id -eq [string]$Id }) | Select-Object -First 1
    if ($null -eq $match) { throw "no machine with id $Id exists on this host" }
    return $match
  }
  if ($PSBoundParameters.ContainsKey('Name')) {
    return @($rows | Where-Object { [string]$_.Name -eq [string]$Name })
  }
  $rows
}

function Get-VMFirmware {
  [CmdletBinding()]
  param([Parameter(ValueFromPipeline)]$VM)
  process {
    Fog-StubRecord 'Get-VMFirmware' $PSBoundParameters
    Fog-StubLegRows 'Get-VMFirmware'
  }
}
function Get-VMBios {
  [CmdletBinding()]
  param([Parameter(ValueFromPipeline)]$VM)
  process {
    Fog-StubRecord 'Get-VMBios' $PSBoundParameters
    Fog-StubLegRows 'Get-VMBios'
  }
}
function Get-VMNetworkAdapter {
  [CmdletBinding()]
  param([Parameter(ValueFromPipeline)]$VM)
  process {
    Fog-StubRecord 'Get-VMNetworkAdapter' $PSBoundParameters
    Fog-StubRows 'Get-VMNetworkAdapter'
  }
}
function Get-VMNetworkAdapterVlan {
  [CmdletBinding()]
  param([Parameter(ValueFromPipeline)]$VMNetworkAdapter)
  process {
    Fog-StubRecord 'Get-VMNetworkAdapterVlan' $PSBoundParameters
    Fog-StubLegRows 'Get-VMNetworkAdapterVlan'
  }
}
function Get-VMHardDiskDrive {
  [CmdletBinding()]
  param([Parameter(ValueFromPipeline)]$VM)
  process {
    Fog-StubRecord 'Get-VMHardDiskDrive' $PSBoundParameters
    Fog-StubRows 'Get-VMHardDiskDrive'
  }
}
function Get-VMSnapshot {
  [CmdletBinding()]
  param($VM, [Parameter(ValueFromPipeline)]$InputObject)
  Fog-StubRecord 'Get-VMSnapshot' $PSBoundParameters
  Fog-StubRows 'Get-VMSnapshot'
}
function Get-VMSecurity {
  [CmdletBinding()]
  param([Parameter(ValueFromPipeline)]$VM)
  process {
    Fog-StubRecord 'Get-VMSecurity' $PSBoundParameters
    Fog-StubLegRows 'Get-VMSecurity'
  }
}

# The disk read: the fixture row matches the bound path exactly; a row
# carrying '__throw' throws for its path (the unreadable-child scenario); no
# match answers $null — a disk with no reading is not a child.
function Get-VHD {
  [CmdletBinding()]
  param($Path)
  Fog-StubRecord 'Get-VHD' $PSBoundParameters
  $match = @(Fog-StubRows 'Get-VHD' |
    Where-Object { $_.PSObject.Properties['Path'] -and [string]$_.Path -ceq [string]$Path }) | Select-Object -First 1
  if ($null -eq $match) { return $null }
  if ($match.PSObject.Properties['__throw']) { throw [string]$match.__throw }
  $match
}

# ---- the machine writes -----------------------------------------------------------

function New-VM {
  [CmdletBinding()]
  param($Name, $Path, $Generation, [switch]$NoVHD, $BootDevice, $SwitchName,
        $MemoryStartupBytes, $NewVHDPath, $NewVHDSizeBytes)
  Fog-StubRecord 'New-VM' $PSBoundParameters
  $row = @(Fog-StubRows 'New-VM') | Select-Object -First 1
  if ($null -ne $row) { return $row }
  [PSCustomObject]@{
    Id = '6b7c8d9e-0f1a-4b2c-8d3e-4f5a6b7c8d9e'; Name = $Name
    State = 3; Generation = $Generation; Path = $Path
  }
}
function Set-VM {
  [CmdletBinding()]
  param([Parameter(ValueFromPipeline)]$InputObject, $ProcessorCount, $MemoryStartupBytes,
        [switch]$DynamicMemory, [switch]$StaticMemory, $MemoryMinimumBytes, $MemoryMaximumBytes,
        $Notes, $NewVMName, [switch]$Passthru)
  process {
    $bound = $PSBoundParameters
    $recorded = @{}
    $bound.Keys | Where-Object { $_ -ne 'InputObject' } | ForEach-Object { $recorded[$_] = $bound[$_] }
    $recorded['VM'] = $InputObject
    Fog-StubRecord 'Set-VM' $recorded
  }
}
function Set-VMFirmware {
  [CmdletBinding()]
  param([Parameter(ValueFromPipeline)]$InputObject, $EnableSecureBoot, $SecureBootTemplate, $FirstBootDevice,
        [switch]$Passthru)
  process {
    $bound = $PSBoundParameters
    $recorded = @{}
    $bound.Keys | Where-Object { $_ -ne 'InputObject' } | ForEach-Object { $recorded[$_] = $bound[$_] }
    $recorded['VM'] = $InputObject
    Fog-StubRecord 'Set-VMFirmware' $recorded
  }
}
function Set-VMKeyProtector {
  [CmdletBinding()]
  param([Parameter(ValueFromPipeline)]$InputObject, [switch]$NewLocalKeyProtector,
        [switch]$RestoreLastKnownGoodKeyProtector, $KeyProtector)
  process {
    $bound = $PSBoundParameters
    $recorded = @{}
    $bound.Keys | Where-Object { $_ -ne 'InputObject' } | ForEach-Object { $recorded[$_] = $bound[$_] }
    $recorded['VM'] = $InputObject
    Fog-StubRecord 'Set-VMKeyProtector' $recorded
  }
}
function Enable-VMTPM {
  [CmdletBinding()]
  param([Parameter(ValueFromPipeline)]$InputObject)
  process {
    $bound = $PSBoundParameters
    $recorded = @{}
    $bound.Keys | Where-Object { $_ -ne 'InputObject' } | ForEach-Object { $recorded[$_] = $bound[$_] }
    $recorded['VM'] = $InputObject
    Fog-StubRecord 'Enable-VMTPM' $recorded
  }
}
function Add-VMNetworkAdapter {
  [CmdletBinding()]
  param([Parameter(ValueFromPipeline)]$VM, $Name, $SwitchName, $IsLegacy, $StaticMacAddress,
        [switch]$Passthru, $ManagementOS)
  process {
    Fog-StubRecord 'Add-VMNetworkAdapter' $PSBoundParameters
    if (-not $Passthru) { return }
    $row = @(Fog-StubRows 'Add-VMNetworkAdapter') | Select-Object -First 1
    if ($null -ne $row) { return $row }
    [PSCustomObject]@{
      Id = '8e9f0a1b-2c3d-4e4f-8a5b-6c7d8e9f0a1b'; Name = $Name
      SwitchName = $SwitchName; MacAddress = '00155D0A0B0C'
    }
  }
}
function Remove-VMNetworkAdapter {
  [CmdletBinding()]
  param([Parameter(ValueFromPipeline)]$VMNetworkAdapter, $VMName, $Name)
  process { Fog-StubRecord 'Remove-VMNetworkAdapter' $PSBoundParameters }
}
function Set-VMNetworkAdapterVlan {
  [CmdletBinding()]
  param([Parameter(ValueFromPipeline)]$VMNetworkAdapter, [switch]$Access, [switch]$Trunk,
        [switch]$Untagged, [switch]$Private, $VlanId, $AllowedVlanIdList, $NativeVlanId,
        $PrimaryVlanId, $SecondaryVlanId, $SecondaryVlanIdList, [switch]$Passthru)
  process {
    $bound = $PSBoundParameters
    $recorded = @{}
    $bound.Keys | Where-Object { $_ -ne 'VMNetworkAdapter' } | ForEach-Object { $recorded[$_] = $bound[$_] }
    $recorded['Adapter'] = $VMNetworkAdapter
    Fog-StubRecord 'Set-VMNetworkAdapterVlan' $recorded
  }
}
function New-VHD {
  [CmdletBinding()]
  param($Path, $SizeBytes, [switch]$Dynamic, [switch]$Fixed, $ParentPath)
  Fog-StubRecord 'New-VHD' $PSBoundParameters
  $first = @(Fog-StubRows 'New-VHD') | Select-Object -First 1
  if ($null -ne $first -and $first.PSObject.Properties['__throw']) { throw [string]$first.__throw }
  [PSCustomObject]@{ Path = $Path; SizeBytes = $SizeBytes }
}
function Add-VMHardDiskDrive {
  [CmdletBinding()]
  param([Parameter(ValueFromPipeline)]$VM, $Path, $ControllerType, $ControllerNumber,
        $ControllerLocation, [switch]$Passthru)
  process {
    Fog-StubRecord 'Add-VMHardDiskDrive' $PSBoundParameters
    if ($Passthru) { Fog-StubRows 'Add-VMHardDiskDrive' }
  }
}

# ---- the power and removal verbs ---------------------------------------------------

function Remove-VMSnapshot {
  [CmdletBinding()]
  param([Parameter(ValueFromPipeline)]$VMCheckpoint, $VMSnapshot, $VM, $Name,
        [switch]$Confirm)
  process { Fog-StubRecord 'Remove-VMSnapshot' $PSBoundParameters }
}
function Remove-VM {
  [CmdletBinding()]
  param([Parameter(ValueFromPipeline)]$VM, $Name, [switch]$Force)
  process { Fog-StubRecord 'Remove-VM' $PSBoundParameters }
}
function Remove-VMSavedState {
  [CmdletBinding()]
  param($VM, $Name)
  Fog-StubRecord 'Remove-VMSavedState' $PSBoundParameters
}
function Start-VM {
  [CmdletBinding()]
  param([Parameter(ValueFromPipeline)]$VM, $Name, [switch]$Force)
  process { Fog-StubRecord 'Start-VM' $PSBoundParameters }
}
function Stop-VM {
  [CmdletBinding()]
  param([Parameter(ValueFromPipeline)]$VM, $Name, $SavedState, [switch]$TurnOff, [switch]$Force)
  process { Fog-StubRecord 'Stop-VM' $PSBoundParameters }
}

# ---- the cluster surface -------------------------------------------------------------

# The removal state: a removed group's id is remembered, and the proof
# re-read answers the miss the VM-id filter really leaves — the
# PSArgument InvalidArgument measured on the platform.
$script:FogRemovedGroupVmIds = @{}

function Get-Cluster {
  [CmdletBinding()]
  param($Name)
  Fog-StubRecord 'Get-Cluster' $PSBoundParameters
  Fog-StubRows 'Get-Cluster' | Select-Object -First 1
}
function Get-ClusterGroup {
  [CmdletBinding()]
  param($VMId, $Name)
  Fog-StubRecord 'Get-ClusterGroup' $PSBoundParameters
  $rows = @(Fog-StubRows 'Get-ClusterGroup')
  if ($PSBoundParameters.ContainsKey('VMId')) {
    $key = [string]$VMId
    if ($script:FogRemovedGroupVmIds.ContainsKey($key)) {
      # The miss the VM-id filter answers when no group carries the id: an
      # InvalidArgument carrying a PSArgument FQEI — not the ObjectNotFound
      # spelling an earlier reading of the platform assumed.
      $e = [System.Management.Automation.RuntimeException]::new(
        "Cannot find the virtual machine represented by ID $key."
      )
      throw [System.Management.Automation.ErrorRecord]::new(
        $e, 'PSArgument,Microsoft.FailoverClusters.PowerShell.GetClusterGroupCommand',
        [System.Management.Automation.ErrorCategory]::InvalidArgument, $null
      )
    }
    return @($rows | Where-Object { [string]$_.VMId -eq $key })
  }
  $rows
}
function Get-ClusterOwnerNode {
  [CmdletBinding()]
  param($Group)
  Fog-StubRecord 'Get-ClusterOwnerNode' $PSBoundParameters
  Fog-StubRows 'Get-ClusterOwnerNode'
}
function Get-ClusterResource {
  [CmdletBinding()]
  param([Parameter(ValueFromPipeline)]$InputObject, $Name)
  process {
    Fog-StubRecord 'Get-ClusterResource' $PSBoundParameters
    Fog-StubRows 'Get-ClusterResource'
  }
}
function Get-ClusterParameter {
  [CmdletBinding()]
  param($InputObject, $Name)
  Fog-StubRecord 'Get-ClusterParameter' $PSBoundParameters
  Fog-StubRows 'Get-ClusterParameter' | Select-Object -First 1
}
function Remove-ClusterGroup {
  [CmdletBinding()]
  param($InputObject, $Name, [switch]$Force, [switch]$RemoveResources)
  Fog-StubRecord 'Remove-ClusterGroup' $PSBoundParameters
  if ($null -ne $InputObject -and $InputObject.PSObject.Properties['VMId']) {
    $script:FogRemovedGroupVmIds[[string]$InputObject.VMId] = $true
  }
}
function Update-ClusterVirtualMachineConfiguration {
  [CmdletBinding()]
  param($VMId)
  Fog-StubRecord 'Update-ClusterVirtualMachineConfiguration' $PSBoundParameters
}
function Add-ClusterVirtualMachineRole {
  [CmdletBinding()]
  param($VMId, $Name, $ClusterName)
  Fog-StubRecord 'Add-ClusterVirtualMachineRole' $PSBoundParameters
}

# ---- the piped device verbs ----------------------------------------------------------

# One stand-in per cmdlet that takes its object from the pipeline: it records the call and
# answers its fixture rows, a write only when -Passthru asks for them. The parameter lists
# hold what the requests send; a name that is not listed fails to bind.
function script:Fog-StubPiped([string]$cmdlet, [string]$subject, [string]$parameters) {
  $names = @("[Parameter(ValueFromPipeline)]`$$subject") + @($parameters -split ' ' | Where-Object { $_ })
  $answers = if ($cmdlet -like 'Get-*') { '$true' } else { '$Passthru' }
  $body = "[CmdletBinding()] param($($names -join ', ')) process {" +
          " Fog-StubRecord '$cmdlet' `$PSBoundParameters; if ($answers) { Fog-StubRows '$cmdlet' } }"
  Set-Item -Path "function:script:$cmdlet" -Value ([scriptblock]::Create($body))
}

Fog-StubPiped 'Get-VMDvdDrive' 'VM' ''
Fog-StubPiped 'Add-VMDvdDrive' 'VM' '$Path $ControllerNumber $ControllerLocation [switch]$Passthru'
Fog-StubPiped 'Set-VMDvdDrive' 'VMDvdDrive' '$Path $ToControllerNumber $ToControllerLocation [switch]$AllowUnverifiedPaths [switch]$Passthru'
Fog-StubPiped 'Remove-VMDvdDrive' 'VMDvdDrive' '[switch]$Passthru'
Fog-StubPiped 'Set-VMHardDiskDrive' 'VMHardDiskDrive' '$Path $ToControllerType $ToControllerNumber $ToControllerLocation [switch]$Passthru'
Fog-StubPiped 'Remove-VMHardDiskDrive' 'VMHardDiskDrive' '[switch]$Passthru'
Fog-StubPiped 'Get-VMFloppyDiskDrive' 'VM' ''
Fog-StubPiped 'Set-VMFloppyDiskDrive' 'VMFloppyDiskDrive' '$Path [switch]$Passthru'
Fog-StubPiped 'Get-VMComPort' 'VM' ''
Fog-StubPiped 'Set-VMComPort' 'VMComPort' '$Path [switch]$Passthru'
Fog-StubPiped 'Set-VMBios' 'VM' '$StartupOrder [switch]$EnableNumLock [switch]$Passthru'
Fog-StubPiped 'Get-VMKeyProtector' 'VM' ''
Fog-StubPiped 'Disable-VMTPM' 'VM' '[switch]$Passthru'
Fog-StubPiped 'Set-VMSecurity' 'VM' '$EncryptStateAndVmMigrationTraffic $VirtualizationBasedSecurityOptOut [switch]$Passthru'
Fog-StubPiped 'Get-VMIntegrationService' 'VM' '$Name'
Fog-StubPiped 'Enable-VMIntegrationService' 'VM' '$Name [switch]$Passthru'
Fog-StubPiped 'Disable-VMIntegrationService' 'VM' '$Name [switch]$Passthru'
Fog-StubPiped 'Set-VMNetworkAdapter' 'VMNetworkAdapter' '$StaticMacAddress $MacAddressSpoofing $DhcpGuard $RouterGuard $AllowTeaming [switch]$Passthru'
Fog-StubPiped 'Connect-VMNetworkAdapter' 'VMNetworkAdapter' '$SwitchName $VMSwitch [switch]$Passthru'
Fog-StubPiped 'Disconnect-VMNetworkAdapter' 'VMNetworkAdapter' '[switch]$Passthru'
Fog-StubPiped 'Rename-VMNetworkAdapter' 'VMNetworkAdapter' '$NewName [switch]$Passthru'
Fog-StubPiped 'Set-VMSwitch' 'VMSwitch' '$Notes $SwitchType [switch]$Passthru'
Fog-StubPiped 'Rename-VMSwitch' 'VMSwitch' '$NewName [switch]$Passthru'
Fog-StubPiped 'Remove-VMSwitch' 'VMSwitch' '[switch]$Force'
Fog-StubPiped 'Restart-VM' 'VM' '$Name [switch]$Force [switch]$Passthru'
Fog-StubPiped 'Get-ClusterNode' 'InputObject' '$Name'

function Get-VMSwitch {
  [CmdletBinding()]
  param($Id, $Name)
  Fog-StubRecord 'Get-VMSwitch' $PSBoundParameters
  Fog-StubRows 'Get-VMSwitch'
}
