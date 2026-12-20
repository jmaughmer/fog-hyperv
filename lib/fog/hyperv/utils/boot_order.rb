# frozen_string_literal: true

require 'fog/json'

module Fog::Hyperv
  module Utils
    # What every boot-order script shares. Set-VMFirmware replaces the whole order, so each
    # script saves the old order, writes a complete one, reads it back, and restores the old one
    # when they differ. Entries are compared by device id.
    module BootOrder
      def self.decode(out)
        body = out.stdout.to_s.strip
        return [] if body.empty?

        Fog::Hyperv.uncamelize(Fog::JSON.decode(body))
      end

      class << self
        # Identity of an entry or bare device as one string: FirmwarePath for File, Id otherwise.
        def identity_functions
          <<~SCRIPT
            function fog-class {
              param($e)
              if ($e.PSObject.Properties.Name -contains 'BootType') {
                $fogT = ("$($e.Device)" -split ' ')[0]
                if ($fogT) { $fogT } else { "$($e.BootType)" }
              } else {
                "$($e)"
              }
            }
            function fog-id {
              param($x)
              if ($x.PSObject.Properties.Name -contains 'BootType') {
                if ($x.BootType -eq 'File') { "$($x.FirmwarePath)" }
                elseif ($null -ne $x.Device) { "$($x.Device.Id)" }
                else { '' }
              } else {
                "$($x.Id)"
              }
            }
          SCRIPT
        end

        def rows_render
          <<~SCRIPT
            $fogI = 0
            ConvertTo-Json -Compress -InputObject @(foreach ($fogE in $fogBoot) {
              $fogI++
              [PSCustomObject]@{
                Position     = $fogI
                BootType     = "$($fogE.BootType)"
                DeviceText   = "$($fogE.Device)"
                DeviceId     = (fog-id $fogE)
                FirmwarePath = "$($fogE.FirmwarePath)"
              }
            })
          SCRIPT
        end

        def indent(script)
          script.lines.map { |line| "  #{line}" }.join
        end

        # Render the BIOS order ($fogBios) as rows in the UEFI read's shape.
        def bios_rows_render
          <<~SCRIPT
            $fogI = 0
            ConvertTo-Json -Compress -InputObject @(foreach ($fogB in $fogBios) {
              $fogI++
              [PSCustomObject]@{
                Position     = $fogI
                BootType     = 'BiosDevice'
                DeviceText   = [string]$fogB
                DeviceId     = [string]$fogB
                FirmwarePath = ''
              }
            })
          SCRIPT
        end

        def bios_verify_tail
          <<~SCRIPT
            Set-VMBios -VM $VM -StartupOrder $fogNew
            $fogAfter = @((Get-VMBios -VM $VM).StartupOrder)
            if (($fogAfter -join ',') -ne ($fogNew -join ',')) {
              $fogRestored = $true
              try { Set-VMBios -VM $VM -StartupOrder $fogOrig } catch { $fogRestored = $false }
              $fogWord = if ($fogRestored) { 'restored' } else { 'NOT restorable' }
              throw "Set-VMBios read back ($($fogAfter -join ',')) instead of ($($fogNew -join ','));" +
                    " the previous order ($($fogOrig -join ',')) was $fogWord"
            }
            $fogBios = @($fogAfter)
            #{bios_rows_render}
          SCRIPT
        end

        # Read the identities back — guarded, a read-back that throws after a good write
        # must still restore — and on mismatch restore best-effort and raise naming both
        # facts. The write above is deliberately unguarded: its atomicity is not assumed.
        def verify_half(label = 'attach_vm_boot_dvd')
          <<~SCRIPT
            $fogBoot = @()
            $fogReadFail = $null
            try { $fogBoot = @(($VM | Get-VMFirmware).BootOrder) } catch { $fogReadFail = $_.Exception.Message }
            $fogGot = @($fogBoot | ForEach-Object { (fog-class $_) + '|' + (fog-id $_) })
            if ($fogReadFail -or (($fogGot -join ';') -ne ($fogWant -join ';'))) {
              $fogRestoreErr = $null
              try { $VM | Set-VMFirmware -BootOrder $fogOrig } catch { $fogRestoreErr = $_.Exception.Message }
              $fogWhy = if ($fogReadFail) { "the read-back itself failed: $fogReadFail" } else \
                        { "the read-back order ($($fogGot -join ';')) is not what was written ($($fogWant -join ';'))" }
              $fogBack = if ($fogRestoreErr) { "RESTORING THE PREVIOUS ORDER ALSO FAILED: $fogRestoreErr" } else \
                         { 'the previous order has been restored' }
              throw ("#{label}: $fogWhy; $fogBack")
            }
            #{rows_render}
          SCRIPT
        end
      end
    end
  end
end
