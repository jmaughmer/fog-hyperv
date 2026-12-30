# The SCVMM semantics harness's stub surface: every cmdlet the composed
# SCVMM bodies call, answering fixture rows from $env:HV_SCVMM_FIXTURES
# (a JSON file: cmdlet name -> array of row objects) and recording every
# call with its bound parameters to $env:HV_SCVMM_CALLLOG (one line per
# call). The envelope's own Import-Module/Get-SCVMMServer are stubbed too,
# so the REAL wrap_script output executes with zero VirtualMachineManager
# dependency — the composed script runs as shipped, the cmdlets do not.
# Functions shadow cmdlets in PowerShell's resolution order, so no module
# is needed for the override to hold.

function script:Fog-StubRecord([string]$cmdlet, $bound) {
  $parts = @($bound.Keys | Sort-Object | ForEach-Object { "$_=$(Fog-StubFmt $bound[$_])" })
  $line = $cmdlet
  if ($parts.Count -gt 0) { $line = "$cmdlet $($parts -join ' ')" }
  Add-Content -Path $env:HV_SCVMM_CALLLOG -Value $line
  # A test names the cmdlets that must fail in the fixture row 'FailIn'.
  if (@(Fog-StubRows 'FailIn') -contains $cmdlet) { throw "injected failure in $cmdlet" }
}

# A bound value's readable identity: a resolved fabric object rides its Id
# (or Name), an array its members' join, a scalar its string form.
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

# The envelope's preamble: the module import guarded by Get-Module, and the
# cached VMM connection. Both answer stubs; the connection's identity is the
# one every -VMMServer binding carries.
function Import-Module { [CmdletBinding()] param($Name) }
function Get-Module { [CmdletBinding()] param($Name) $null }
function Get-SCVMMServer {
  [CmdletBinding()] param($ComputerName, $TCPPort)
  Fog-StubRecord 'Get-SCVMMServer' $PSBoundParameters
  [PSCustomObject]@{ Name = 'stub-vmm'; ProductVersion = 'semantics-harness' }
}

# The lookup and child reads: fixture rows out, the composed Where-Object
# pipelines do the matching (the semantics under test, not the stub's).
function Get-SCVirtualMachine {
  [CmdletBinding()] param($VMMServer, $Name, $ID)
  Fog-StubRecord 'Get-SCVirtualMachine' $PSBoundParameters
  Fog-StubRows 'Get-SCVirtualMachine'
}
function Read-SCVirtualMachine {
  [CmdletBinding()] param($VM)
  Fog-StubRecord 'Read-SCVirtualMachine' $PSBoundParameters
  # The capture semantics: a fixture row answers it (the capture path); none
  # answers null — the full scan is the fallback path.
  Fog-StubRows 'Read-SCVirtualMachine' | Select-Object -First 1
}
function Get-SCVirtualNetworkAdapter {
  [CmdletBinding()] param($VM, $VMTemplate, $HardwareProfile, $VMMServer, [switch]$All)
  Fog-StubRecord 'Get-SCVirtualNetworkAdapter' $PSBoundParameters
  Fog-StubRows 'Get-SCVirtualNetworkAdapter'
}
function Get-SCVirtualDiskDrive {
  [CmdletBinding()] param($VM, $VMMServer)
  Fog-StubRecord 'Get-SCVirtualDiskDrive' $PSBoundParameters
  Fog-StubRows 'Get-SCVirtualDiskDrive'
}
function Get-SCJob {
  [CmdletBinding()] param($Id, $VMMServer)
  Fog-StubRecord 'Get-SCJob' $PSBoundParameters
  Fog-StubRows 'Get-SCJob'
}
function Get-SCIPAddress {
  [CmdletBinding()] param($VMMServer, $GrantToObjectID, [switch]$Assigned)
  Fog-StubRecord 'Get-SCIPAddress' $PSBoundParameters
  Fog-StubRows 'Get-SCIPAddress'
}
function Revoke-SCIPAddress {
  [CmdletBinding()] param($VMMServer, $AllocatedIPAddress, [bool]$ReturnToPool, [switch]$Force)
  Fog-StubRecord 'Revoke-SCIPAddress' $PSBoundParameters
}
function Get-SCStaticIPAddressPool {
  [CmdletBinding()] param($VMMServer)
  Fog-StubRecord 'Get-SCStaticIPAddressPool' $PSBoundParameters
  Fog-StubRows 'Get-SCStaticIPAddressPool'
}
function Grant-SCIPAddress {
  [CmdletBinding()]
  param($VMMServer, $StaticIPAddressPool, $GrantToObjectType, $GrantToObjectID, $IPAddress)
  Fog-StubRecord 'Grant-SCIPAddress' $PSBoundParameters
  $fogRows = Fog-StubRows 'Grant-SCIPAddress'
  if ($fogRows.Count -gt 0) { return $fogRows[0] }
  if ($IPAddress) { return [PSCustomObject]@{ IPAddress = $IPAddress } }
  $null
}

# The fabric-reference resolutions: each records its call — a blank ref that
# never resolves must never call its cmdlet at all.
function Get-SCVMNetwork {
  [CmdletBinding()] param($VMMServer)
  Fog-StubRecord 'Get-SCVMNetwork' $PSBoundParameters
  Fog-StubRows 'Get-SCVMNetwork'
}
function Get-SCVMSubnet {
  [CmdletBinding()] param($VMMServer)
  Fog-StubRecord 'Get-SCVMSubnet' $PSBoundParameters
  Fog-StubRows 'Get-SCVMSubnet'
}
function Get-SCLogicalSwitch {
  [CmdletBinding()] param($VMMServer)
  Fog-StubRecord 'Get-SCLogicalSwitch' $PSBoundParameters
  Fog-StubRows 'Get-SCLogicalSwitch'
}
function Get-SCLogicalNetwork {
  [CmdletBinding()] param($VMMServer)
  Fog-StubRecord 'Get-SCLogicalNetwork' $PSBoundParameters
  Fog-StubRows 'Get-SCLogicalNetwork'
}
function Get-SCPortClassification {
  [CmdletBinding()] param($VMMServer)
  Fog-StubRecord 'Get-SCPortClassification' $PSBoundParameters
  Fog-StubRows 'Get-SCPortClassification'
}

# The placement scope and the rating pre-step.
function Get-SCCloud {
  [CmdletBinding()] param($VMMServer)
  Fog-StubRecord 'Get-SCCloud' $PSBoundParameters
  Fog-StubRows 'Get-SCCloud'
}
function Get-SCVMHostGroup {
  [CmdletBinding()] param($VMMServer)
  Fog-StubRecord 'Get-SCVMHostGroup' $PSBoundParameters
  Fog-StubRows 'Get-SCVMHostGroup'
}
function Get-SCVMHost {
  [CmdletBinding()] param($VMMServer)
  Fog-StubRecord 'Get-SCVMHost' $PSBoundParameters
  Fog-StubRows 'Get-SCVMHost'
}
function Get-SCVMTemplate {
  [CmdletBinding()] param($VMMServer)
  Fog-StubRecord 'Get-SCVMTemplate' $PSBoundParameters
  Fog-StubRows 'Get-SCVMTemplate'
}
function Get-SCGuestOSProfile {
  [CmdletBinding()] param($VMMServer)
  Fog-StubRecord 'Get-SCGuestOSProfile' $PSBoundParameters
  Fog-StubRows 'Get-SCGuestOSProfile'
}
function Get-SCVMHostRating {
  [CmdletBinding()] param($VMMServer, $VMHost, $VMTemplate, $DiskSpaceGB, $VMName)
  Fog-StubRecord 'Get-SCVMHostRating' $PSBoundParameters
  Fog-StubRows 'Get-SCVMHostRating'
}

# The static-MAC machinery: the pool resolves, its grant rows seed the taken
# set, and the grant verb binds the pool, the adapter, and (when named) the
# exact address.
function Get-SCMACAddressPool {
  [CmdletBinding()] param($VMMServer)
  Fog-StubRecord 'Get-SCMACAddressPool' $PSBoundParameters
  Fog-StubRows 'Get-SCMACAddressPool'
}
function Get-SCMACAddress {
  [CmdletBinding()] param($VMMServer, $MACAddressPool)
  Fog-StubRecord 'Get-SCMACAddress' $PSBoundParameters
  Fog-StubRows 'Get-SCMACAddress'
}
function Grant-SCMACAddress {
  [CmdletBinding()] param($MACAddressPool, $VirtualNetworkAdapter, $MACAddress)
  Fog-StubRecord 'Grant-SCMACAddress' $PSBoundParameters
}

# The mutating verbs: every binding recorded, so the test reads which
# parameters the composed call actually carried. The create answers a job
# object — the envelope's fallback capture turns it into $fogJob. The
# JobGroup children ride BARE (the answer stream must stay one JSON object,
# and the real queued child emits nothing there), so they record silently;
# the add verb captures its row and gets one back.
function New-SCVirtualMachine {
  [CmdletBinding()]
  param($Name, $VMTemplate, $VMHost, $Path, $VMMServer, $JobGroup,
        $HardwareProfile, $SecureBootTemplate, $SecureBootEnabled, $Description,
        $MemoryMB, $CPUCount, $Generation, [switch]$RunAsynchronously, $JobVariable,
        $GuestOSProfile, $ComputerName, $DynamicMemoryEnabled, $TPMEnabled,
        $DynamicMemoryMinimumMB, $DynamicMemoryMaximumMB)
  Fog-StubRecord 'New-SCVirtualMachine' $PSBoundParameters
  [PSCustomObject]@{ Id = '1f0e9d8c-7b6a-4958-3c2b-1a0f9e8d7c6b'; Name = $Name }
}
function New-SCVirtualNetworkAdapter {
  [CmdletBinding()]
  param($VM, $VMMServer, $JobGroup, $VMNetwork, $VMSubnet, $LogicalSwitch,
        $LogicalNetwork, $PortClassification, $VLanEnabled, $VLanID,
        $MACAddress, $MACAddressType, [switch]$Synthetic)
  Fog-StubRecord 'New-SCVirtualNetworkAdapter' $PSBoundParameters
  if ($JobGroup) { return }
  [PSCustomObject]@{ Id = '3a4b5c6d-7e8f-4091-a2b3-c4d5e6f70819'; VMId = $VM.VMId;
                     Name = 'nic-1'; MACAddress = '00155D0A0B0C'; MACAddressType = 'Dynamic' }
}
function Set-SCVirtualNetworkAdapter {
  [CmdletBinding()]
  param($VMNetwork, $VMSubnet, $LogicalNetwork, $PortClassification,
        $VLanEnabled, $VLanID, $MACAddress, $MACAddressType, $JobGroup,
        [Parameter(ValueFromPipeline)]$InputObject)
  process {
    $bound = $PSBoundParameters
    $recorded = @{}
    $bound.Keys | Where-Object { $_ -ne 'InputObject' } | ForEach-Object { $recorded[$_] = $bound[$_] }
    $recorded['Adapter'] = $InputObject
    Fog-StubRecord 'Set-SCVirtualNetworkAdapter' $recorded
    # The capture semantics: a fixture row answers it (the capture path); none
    # answers null — the re-resolve is the fallback path.
    Fog-StubRows 'Set-SCVirtualNetworkAdapter' | Select-Object -First 1
  }
}
# The removals take their object from the pipeline, as the composed calls do.
function Remove-SCVirtualNetworkAdapter {
  [CmdletBinding()] param([Parameter(ValueFromPipeline)]$InputObject, $JobGroup)
  process {
    $recorded = @{ Adapter = $InputObject }
    if ($PSBoundParameters.ContainsKey('JobGroup')) { $recorded['JobGroup'] = $JobGroup }
    Fog-StubRecord 'Remove-SCVirtualNetworkAdapter' $recorded
  }
}
function Remove-SCVirtualDiskDrive {
  [CmdletBinding()] param([Parameter(ValueFromPipeline)]$InputObject, $JobGroup)
  process {
    $recorded = @{ Drive = $InputObject }
    if ($PSBoundParameters.ContainsKey('JobGroup')) { $recorded['JobGroup'] = $JobGroup }
    Fog-StubRecord 'Remove-SCVirtualDiskDrive' $recorded
  }
}
# The disk verbs: the add rides the VM set and answers the created row; the
# expand carries the drive object and the GB target, and NO server parameter
# (the measured shape). The stubs bind exactly the parameters the composed
# calls carry — a parameter the composition invented fails the harness.
function New-SCVirtualDiskDrive {
  [CmdletBinding()]
  param($VM, $VMMServer, $JobGroup, $Bus, $LUN, [switch]$SCSI, [switch]$IDE, [switch]$Fixed,
        [switch]$Dynamic, $VirtualHardDiskSizeMB, $FileName, $Path, $StorageClassification)
  Fog-StubRecord 'New-SCVirtualDiskDrive' $PSBoundParameters
  if ($JobGroup) { return }
  [PSCustomObject]@{ Id = '5c6d7e8f-9a0b-41c2-d3e4-f5a6b7c8d9e0'; VMId = $VM.VMId; Name = $FileName;
                     Bus = $Bus; Lun = $LUN }
}
function New-SCVirtualScsiAdapter {
  [CmdletBinding()] param($VMMServer, $JobGroup, $AdapterID)
  Fog-StubRecord 'New-SCVirtualScsiAdapter' $PSBoundParameters
}
function Expand-SCVirtualDiskDrive {
  [CmdletBinding()] param($VirtualDiskDrive, $VirtualHardDiskSizeGB, $JobGroup)
  Fog-StubRecord 'Expand-SCVirtualDiskDrive' $PSBoundParameters
}
function Set-SCVirtualMachine {
  [CmdletBinding()]
  param($VM, $Name, $Description, $MemoryMB, $CPUCount, $Cloud, $SecureBootTemplate,
        $SecureBootEnabled, $DynamicMemoryEnabled, $DynamicMemoryMinimumMB, $DynamicMemoryMaximumMB,
        $HighlyAvailable, $ClusterPreferredOwner, $TPMEnabled, $JobGroup)
  Fog-StubRecord 'Set-SCVirtualMachine' $PSBoundParameters
  # The capture semantics: a fixture row answers it (the capture path); none
  # answers null — the full scan is the fallback path.
  Fog-StubRows 'Set-SCVirtualMachine' | Select-Object -First 1
}
function Repair-SCVirtualMachine {
  [CmdletBinding()] param($VM, [switch]$Dismiss, [switch]$Force)
  Fog-StubRecord 'Repair-SCVirtualMachine' $PSBoundParameters
}
# The typed-object resolutions the disk and edit bodies compose ahead of
# their verb: the fixture row rides the ref's name-or-id.
function Get-SCStorageClassification {
  [CmdletBinding()] param($VMMServer)
  Fog-StubRecord 'Get-SCStorageClassification' $PSBoundParameters
  Fog-StubRows 'Get-SCStorageClassification'
}
function Get-SCHardwareProfile {
  [CmdletBinding()] param($VMMServer)
  Fog-StubRecord 'Get-SCHardwareProfile' $PSBoundParameters
  Fog-StubRows 'Get-SCHardwareProfile'
}
function Stop-SCVirtualMachine {
  [CmdletBinding()] param($VM)
  Fog-StubRecord 'Stop-SCVirtualMachine' $PSBoundParameters
}
function Start-SCVirtualMachine {
  [CmdletBinding()] param($VM)
  Fog-StubRecord 'Start-SCVirtualMachine' $PSBoundParameters
}
function Remove-SCVirtualMachine {
  [CmdletBinding()] param($VM, [switch]$SkipFileRemoval)
  Fog-StubRecord 'Remove-SCVirtualMachine' $PSBoundParameters
}