# frozen_string_literal: true

require 'fog/hyperv/utils/ps_quote'

module Fog
  module Hyperv
    module Utils
      # Replaces one legacy network adapter with a synthetic one in a single shell,
      # carrying MAC, switch, VLAN, and non-default guard settings with read-back
      # verification and best-effort legacy restore on disagreement.
      module NicConvert
        module_function

        # The answer rides $FogResult: the already-synthetic branch answers the
        # adapter it found, the convert answers the read-back row. A materialized
        # static MAC is re-pressed so BOOTIF and administered ranges survive; an
        # unmaterialized one stays dynamic for the host flow to pin later.
        def build_script(id:, switch_name: nil)
          adapter_id = Fog::Hyperv::Utils::PsQuote.escape(id.to_s)
          wanted_switch = switch_name.to_s.strip
          switch_expr =
            if wanted_switch.empty?
              'if ($FogNic.SwitchName) { $FogNic.SwitchName } else { $null }'
            else
              Fog::Hyperv::Utils::PsQuote.quote(wanted_switch)
            end

          <<~SCRIPT
            $FogNic = @($VM | Get-VMNetworkAdapter | Where-Object { $_.Id -eq '#{adapter_id}' }) | Select-Object -First 1
            if ($null -eq $FogNic) {
              throw 'convert_vm_network_adapter refuses: this machine has no network adapter with id #{adapter_id}'
            }
            $FogResult = $FogNic
            if ($FogNic.IsLegacy) {
              if ($VM.State.ToString() -ne 'Off') {
                throw "convert_vm_network_adapter refuses: the machine is $($VM.State); converting needs it Off"
              }
              #{capture_half}
              #{vlan_apply_half}
              #{guard_apply_half}
              $fogSwitch = #{switch_expr}
              #{swap_half}
              #{vlan_verdict_half}
              #{verdict_half}
              if ($fogWrong) {
                #{restore_half}
              }
              $FogResult = $fogBack
            }
          SCRIPT
        end

        def capture_half
          <<~SCRIPT
            $FogOldName = [string]$FogNic.Name
            $fogMac = $FogNic.MacAddress
            $fogKeep = if ($fogMac -and $fogMac -ne '000000000000' -and -not $FogNic.DynamicMacAddressEnabled) {
              $fogMac
            } else { $null }
            $fogOrigSwitch = if ($FogNic.SwitchName) { $FogNic.SwitchName } else { $null }
            $fogVlan = $FogNic | Get-VMNetworkAdapterVlan
            $fogGuards = @{}
            foreach ($fogG in @('MacAddressSpoofing', 'DhcpGuard', 'RouterGuard', 'AllowTeaming')) {
              if ($null -ne $FogNic.$fogG -and [string]$FogNic.$fogG -ne 'Off') { $fogGuards[$fogG] = $FogNic.$fogG }
            }
            $fogBefore = @(@($VM | Get-VMNetworkAdapter) | ForEach-Object { $_.Id })
          SCRIPT
        end

        def vlan_apply_half
          <<~SCRIPT
            $fogApplyVlan = {
              param($fogTarget)
              switch ([string]$fogVlan.OperationMode) {
                'Access' { $fogTarget | Set-VMNetworkAdapterVlan -Access -VlanId $fogVlan.AccessVlanId }
                'Trunk' {
                  $fogAllowed = [string]$fogVlan.AllowedVlanIdListString
                  if (-not $fogAllowed) {
                    $fogAllowed = ((@($fogVlan.AllowedVlanIdList) | ForEach-Object { [string]$_ }) -join ',')
                  }
                  $fogT = @{ Trunk = $true; NativeVlanId = $fogVlan.NativeVlanId }
                  if ($fogAllowed) { $fogT['AllowedVlanIdList'] = $fogAllowed }
                  $fogTarget | Set-VMNetworkAdapterVlan @fogT
                }
                'Private' {
                  switch ([string]$fogVlan.PrivateVlanMode) {
                    'Promiscuous' {
                      $fogSec = [string]$fogVlan.SecondaryVlanIdListString
                      if (-not $fogSec) {
                        $fogSec = ((@($fogVlan.SecondaryVlanIdList) | ForEach-Object { [string]$_ }) -join ',')
                      }
                      $fogP = @{ Promiscuous = $true; PrimaryVlanId = $fogVlan.PrimaryVlanId }
                      if ($fogSec) { $fogP['SecondaryVlanIdList'] = $fogSec }
                      $fogTarget | Set-VMNetworkAdapterVlan @fogP
                    }
                    'Community' {
                      $fogC = @{ Community = $true; PrimaryVlanId = $fogVlan.PrimaryVlanId }
                      $fogC['SecondaryVlanId'] = $fogVlan.SecondaryVlanId
                      $fogTarget | Set-VMNetworkAdapterVlan @fogC
                    }
                    'Isolated' {
                      $fogI = @{ Isolated = $true; PrimaryVlanId = $fogVlan.PrimaryVlanId }
                      $fogI['SecondaryVlanId'] = $fogVlan.SecondaryVlanId
                      $fogTarget | Set-VMNetworkAdapterVlan @fogI
                    }
                  }
                }
              }
            }
          SCRIPT
        end

        def guard_apply_half
          <<~SCRIPT
            $fogApplyGuards = {
              param($fogTarget, [bool]$fogLegacy)
              $fogSet = @{}
              foreach ($fogKey in $fogGuards.Keys) {
                if ($fogLegacy -and $fogKey -eq 'AllowTeaming') { continue }
                $fogSet[$fogKey] = $fogGuards[$fogKey]
              }
              if ($fogSet.Count -gt 0) { $fogTarget | Set-VMNetworkAdapter @fogSet }
            }
          SCRIPT
        end

        def swap_half
          <<~SCRIPT
            $FogNic | Remove-VMNetworkAdapter
            $fogArgs = @{}
            if ($fogSwitch) { $fogArgs['SwitchName'] = $fogSwitch }
            if ($fogKeep) { $fogArgs['StaticMacAddress'] = $fogKeep } else { $fogArgs['DynamicMacAddress'] = $true }
            # The legacy adapter's name rides onto the synthetic one.
            if ($FogOldName) { $fogArgs['Name'] = $FogOldName }
            $fogAddFail = $null
            $FogNew = $null
            try {
              $FogNew = $VM | Add-VMNetworkAdapter @fogArgs -Passthru | Select-Object -First 1
              if ($null -ne $FogNew) {
                # The -Passthru object can be stale the moment it is made, so the
                # carried writes ride the fresh re-read, a few times.
                $fogTry = 0
                while ($true) {
                  $fogTry++
                  try {
                    Start-Sleep -Milliseconds 400
                    $fogFresh = @(@($VM | Get-VMNetworkAdapter) | Where-Object { $_.Id -eq $FogNew.Id }) | Select-Object -First 1
                    if ($null -eq $fogFresh) { throw 'the added adapter could not be re-read by Id' }
                    & $fogApplyVlan $fogFresh
                    & $fogApplyGuards $fogFresh $false
                    break
                  } catch {
                    $fogApplyErr = $_.Exception.Message
                    if ($fogTry -ge 3) { throw $fogApplyErr }
                  }
                }
              }
            } catch { $fogAddFail = $_.Exception.Message }
            $fogReadFail = $null
            $fogBack = $null
            $fogBackVlan = $null
            if (-not $fogAddFail -and $null -ne $FogNew) {
              try {
                $fogBack = @($VM | Get-VMNetworkAdapter | Where-Object { $_.Id -eq $FogNew.Id }) | Select-Object -First 1
                if ($null -ne $fogBack) { $fogBackVlan = $fogBack | Get-VMNetworkAdapterVlan }
              } catch { $fogReadFail = $_.Exception.Message }
            }
          SCRIPT
        end

        def vlan_verdict_half
          <<~SCRIPT
            $fogVlanBad = $false
            if ($null -ne $fogBack -and $null -ne $fogBackVlan) {
              $fogMode = [string]$fogVlan.OperationMode
              if ([string]$fogBackVlan.OperationMode -ne $fogMode) { $fogVlanBad = $true }
              elseif ($fogMode -eq 'Access' -and
                [string]$fogBackVlan.AccessVlanId -ne [string]$fogVlan.AccessVlanId) { $fogVlanBad = $true }
              elseif ($fogMode -eq 'Trunk' -and (
                [string]$fogBackVlan.NativeVlanId -ne [string]$fogVlan.NativeVlanId -or
                [string]$fogBackVlan.AllowedVlanIdListString -ne [string]$fogVlan.AllowedVlanIdListString)) {
                $fogVlanBad = $true
              }
              elseif ($fogMode -eq 'Private' -and (
                [string]$fogBackVlan.PrivateVlanMode -ne [string]$fogVlan.PrivateVlanMode -or
                [string]$fogBackVlan.PrimaryVlanId -ne [string]$fogVlan.PrimaryVlanId -or
                [string]$fogBackVlan.SecondaryVlanId -ne [string]$fogVlan.SecondaryVlanId -or
                [string]$fogBackVlan.SecondaryVlanIdListString -ne [string]$fogVlan.SecondaryVlanIdListString)) {
                $fogVlanBad = $true
              }
            }
          SCRIPT
        end

        def verdict_half
          <<~SCRIPT
            $fogWrong = $null
            if ($fogAddFail) { $fogWrong = 'adding or configuring the synthetic adapter failed: ' + $fogAddFail }
            elseif ($null -eq $FogNew) {
              $fogWrong = 'Add-VMNetworkAdapter answered nothing after the legacy adapter came off'
            }
            elseif ($fogReadFail) { $fogWrong = $fogReadFail }
            elseif ($null -eq $fogBack -or $fogBack.IsLegacy) {
              $fogWrong = 'the read-back answers no synthetic adapter behind the one added'
            }
            elseif ($fogKeep -and $fogBack.MacAddress -ne $fogKeep) {
              $fogWrong = "the read-back MAC $($fogBack.MacAddress) is not the carried $fogKeep"
            }
            elseif ($fogSwitch -and $fogBack.SwitchName -ne $fogSwitch) {
              $fogWrong = "the read-back switch $($fogBack.SwitchName) is not the carried $fogSwitch"
            }
            elseif ($fogVlanBad) {
              $fogGotV = [string]$fogBackVlan.OperationMode
              $fogWantV = [string]$fogVlan.OperationMode
              $fogWrong = "the read-back VLAN ($fogGotV) is not the carried ($fogWantV)"
            }
            elseif (@($fogGuards.Keys | Where-Object { [string]$fogBack.$_ -ne [string]$fogGuards[$_] }).Count -gt 0) {
              $fogWrong = 'the read-back security settings are not the carried ones'
            }
          SCRIPT
        end

        def restore_half
          <<~SCRIPT
            $fogRestoreErr = $null
            $fogCarryErr = $null
            $fogRestored = $null
            try {
              foreach ($fogOrphan in @(@($VM | Get-VMNetworkAdapter) | Where-Object { $fogBefore -notcontains $_.Id })) {
                $fogOrphan | Remove-VMNetworkAdapter
              }
              $fogRA = @{ IsLegacy = $true }
              if ($fogOrigSwitch) { $fogRA['SwitchName'] = $fogOrigSwitch }
              if ($fogKeep) { $fogRA['StaticMacAddress'] = $fogKeep }
              # The machine comes back as it was: the name rides the re-add.
              if ($FogOldName) { $fogRA['Name'] = $FogOldName }
              $fogRestored = $VM | Add-VMNetworkAdapter @fogRA -Passthru | Select-Object -First 1
            } catch { $fogRestoreErr = $_.Exception.Message }
            if (-not $fogRestoreErr -and $null -eq $fogRestored) {
              $fogRestoreErr = 'Add-VMNetworkAdapter answered nothing for the legacy adapter'
            }
            if (-not $fogRestoreErr) {
              # The -Passthru object can be stale for Set- calls the moment it is
              # made (the host answers "object was not found"), so re-read the
              # adapter by Id and apply to the fresh object, a few times.
              $fogTry = 0
              while ($true) {
                $fogTry++
                try {
                  Start-Sleep -Milliseconds 400
                  $fogFresh = @(@($VM | Get-VMNetworkAdapter) | Where-Object { $_.Id -eq $fogRestored.Id }) | Select-Object -First 1
                  if ($null -eq $fogFresh) { throw 'the restored legacy adapter could not be re-read by Id' }
                  & $fogApplyVlan $fogFresh
                  & $fogApplyGuards $fogFresh $true
                  # A retry that succeeds clears the error: the loop's whole
                  # point is that an earlier attempt's failure is stale the
                  # moment a later one lands.
                  $fogCarryErr = $null
                  break
                } catch {
                  $fogCarryErr = $_.Exception.Message
                  if ($fogTry -ge 3) { break }
                }
              }
            }
            $fogRestore = if ($fogRestoreErr) {
              'RESTORING THE LEGACY ADAPTER ALSO FAILED: ' + $fogRestoreErr
            } elseif ($fogCarryErr) {
              'the legacy adapter is back, but its VLAN or security settings could not be re-applied: ' + $fogCarryErr
            } else {
              'the legacy adapter has been restored with its switch, MAC, VLAN and security settings'
            }
            throw ('convert_vm_network_adapter: ' + $fogWrong + '; ' + $fogRestore)
          SCRIPT
        end
      end
    end
  end
end
