# frozen_string_literal: true

require 'fog/hyperv/utils/ps_quote'

module Fog
  module Hyperv
    module Utils
      # The convert compound of one legacy network adapter: remove it and add a
      # synthetic one in its place, carrying the machine's network identity across.
      # Legacy adapters are driven by the tulip family that enterprise Linux
      # installers removed, so a machine booted from media sees no network through
      # one; synthetic is the supported shape. The script guards first (a refused
      # convert has changed nothing), reads the new adapter back, and on any
      # disagreement restores the legacy adapter best-effort and raises naming
      # both facts — the same contract the boot-order compounds keep.
      module NicConvert
        module_function

        # Identity carried: a materialized static MAC is re-pressed onto the new
        # adapter so BOOTIF and administered ranges survive; a MAC not yet
        # materialized (the zero address a fresh machine answers) stays dynamic
        # for the host flow to pin later, exactly as it would have been.
        def build_script(id:, switch_name: nil)
          adapter_id = Fog::Hyperv::Utils::PsQuote.escape(id.to_s)

          <<~SCRIPT
            $FogNic = @($VM | Get-VMNetworkAdapter | Where-Object { $_.Id -eq '#{adapter_id}' }) | Select-Object -First 1
            if ($null -eq $FogNic) {
              throw "convert_vm_network_adapter refuses: this machine has no network adapter with id #{adapter_id}"
            }
            if (-not $FogNic.IsLegacy) {
              #{rows_render('$FogNic')}
              return
            }
            if ($VM.State.ToString() -ne 'Off') {
              throw "convert_vm_network_adapter refuses: the machine is $($VM.State); removing its legacy adapter needs it Off"
            }
            $fogMac = $FogNic.MacAddress
            $fogKeep = if ($fogMac -and $fogMac -ne '000000000000' -and -not $FogNic.DynamicMacAddressEnabled) { $fogMac } else { $null }
            $fogSwitch = if ('#{switch_name.to_s.strip}'.Length -gt 0) { '#{Fog::Hyperv::Utils::PsQuote.escape(switch_name.to_s.strip)}' } elseif ($FogNic.SwitchName) { $FogNic.SwitchName } else { $null }
            $FogNic | Remove-VMNetworkAdapter
            $fogArgs = @{}
            if ($fogSwitch) { $fogArgs['SwitchName'] = $fogSwitch }
            if ($fogKeep) { $fogArgs['StaticMacAddress'] = $fogKeep } else { $fogArgs['DynamicMacAddress'] = $true }
            $FogNew = $VM | Add-VMNetworkAdapter @fogArgs -Passthru | Select-Object -First 1
            if ($null -eq $FogNew) {
              throw 'convert_vm_network_adapter refuses: Add-VMNetworkAdapter answered nothing after the legacy adapter came off'
            }
            $fogReadFail = $null
            $fogBack = $null
            try {
              $fogBack = @($VM | Get-VMNetworkAdapter | Where-Object { $_.Id -eq $FogNew.Id }) | Select-Object -First 1
            } catch { $fogReadFail = $_.Exception.Message }
            $fogWrong = if ($fogReadFail) { $fogReadFail } \
              elseif ($null -eq $fogBack -or $fogBack.IsLegacy) { 'the read-back answers no synthetic adapter behind the one added' } \
              elseif ($fogKeep -and $fogBack.MacAddress -ne $fogKeep) { "the read-back MAC $($fogBack.MacAddress) is not the carried $($fogKeep)" } \
              elseif ($fogSwitch -and $fogBack.SwitchName -ne $fogSwitch) { "the read-back switch $($fogBack.SwitchName) is not the carried $fogSwitch" } \
              else { $null }
            if ($fogWrong) {
              $fogRestoreErr = $null
              try {
                if ($fogBack) { $fogBack | Remove-VMNetworkAdapter }
                $fogRA = @{ IsLegacy = $true }
                if ($fogSwitch) { $fogRA['SwitchName'] = $fogSwitch }
                if ($fogKeep) { $fogRA['StaticMacAddress'] = $fogKeep }
                $VM | Add-VMNetworkAdapter @fogRA | Out-Null
              } catch { $fogRestoreErr = $_.Exception.Message }
              $fogRestore = if ($fogRestoreErr) { "RESTORING THE LEGACY ADAPTER ALSO FAILED: $fogRestoreErr" } \
                            else { 'the legacy adapter has been restored' }
              throw "convert_vm_network_adapter: $fogWrong; $fogRestore"
            }
            #{rows_render('$fogBack')}
          SCRIPT
        end

        def rows_render(variable)
          <<~SCRIPT
            ConvertTo-Json -Compress -Depth 3 -InputObject @(
              [pscustomobject]@{
                Id = #{variable}.Id
                Name = #{variable}.Name
                MacAddress = #{variable}.MacAddress
                IsLegacy = #{variable}.IsLegacy
                DynamicMacAddressEnabled = #{variable}.DynamicMacAddressEnabled
                SwitchName = #{variable}.SwitchName
                ManagementOS = #{variable}.ManagementOS
                VMName = #{variable}.VMName
              }
            )
          SCRIPT
        end
      end
    end
  end
end
