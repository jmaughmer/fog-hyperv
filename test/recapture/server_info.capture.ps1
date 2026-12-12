# READ-ONLY server-info re-record for the SCVMM mock fixture (ADR 0003 §11.4).
#
# Replicates Fog::Hyperv::Utils::Scvmm.server_info_body — the cached VMM
# connection's identity, which IS the SCVMM-mode connection probe (the SCVMM
# server runs no Hyper-V WMI). Emitted with fog's Fog-ScvmmJson
# (ConvertTo-Json -Compress -Depth 8). Get-* only: it never writes.
#
# __SCVMM_MODULE__ is substituted by the drift-check driver; the server
# identity is discovered on the VMM host the guest agent rides.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Import-Module '__SCVMM_MODULE__'
$fogFqdn = if ($env:USERDNSDOMAIN) { "$env:COMPUTERNAME.$env:USERDNSDOMAIN" } else { $env:COMPUTERNAME }
$fogVmm = Get-SCVMMServer -ComputerName $fogFqdn

$fogOut = [PSCustomObject]@{
  name = $fogVmm.Name
  product_version = $fogVmm.ProductVersion
  fqdn = $fogFqdn
}
ConvertTo-Json -Compress -Depth 8 -InputObject $fogOut
