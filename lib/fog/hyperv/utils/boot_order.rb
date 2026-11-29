# frozen_string_literal: true

require 'fog/json'

# rubocop:disable Metrics/ModuleLength

# file-scoped for the same reason winrm.rb carries it: this module's length is
# the size of the PowerShell it renders, and the fork's other script-builder
# utils (cluster_capacity, cluster_role) already live over the limit

module Fog::Hyperv
  module Utils
    # The fragments every boot-order script shares: the identity helpers a
    # script classifies and compares boot entries with, the row renderer every
    # boot-order answer ends on, the BIOS write's verify-restore tail, the
    # read-back/verify/restore tail, and the decode that turns a script's own
    # JSON answer back into rows. The attach compound (boot_order_attach.rb)
    # renders all of these; a half belongs here only while more than one
    # caller needs it.
    #
    # Two measured host facts shape them. Set-VMFirmware -BootOrder replaces
    # the WHOLE order, so a script that writes only the devices it cares about
    # silently deletes everything else — measured on the lab VM, which wrote
    # the hard drive out of its own boot order (the read-back came back N=1) —
    # and so every write here captures the original, writes one complete order,
    # reads it back, and restores plus raises when the read-back disagrees.
    # And a device object fetched fresh does not reference-equal the Device
    # inside a boot entry, so "is it already in the order" compares device Ids,
    # while the class a caller names is matched against the class rendered from
    # the entry's Device ("DvdDrive (...)", "VMNetworkAdapter (...)") and not
    # against BootType: a NIC entry answers BootType 'Network', so a
    # BootType-first classifier never matched a requested adapter, the same
    # adapter was listed twice, and Set-VMFirmware refused the duplicate with
    # WMI's Element not found (0x80070490) — on the host, twice. A File entry's
    # Device is null, which is the one case the entry's BootType still answers.
    module BootOrder
      # Decode a script's own ConvertTo-Json body the way the transport decodes
      # the answers it parses: uncamelized, symbol-keyed rows. The boot-order
      # scripts render JSON themselves (the batch has to end in one render no
      # matter which branch wrote it), so the batch runs with the transport's
      # JSON skipped and the shape rules live here instead.
      def self.decode(out)
        body = out.stdout.to_s.strip
        return [] if body.empty?

        Fog::Hyperv.uncamelize(Fog::JSON.decode(body))
      end

      class << self
        # Identity of a boot entry or a bare device, as one string. For an entry:
        # the FirmwarePath for File, the Device's Id for anything with a Device.
        # For a device object fetched outside the order: its own Id. The write
        # halves compare want/got sequences built through this same function on
        # both sides, so the two sides cannot disagree by construction.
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

        # Nest a rendered half inside the generation branch, two spaces in.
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

        # The shared BIOS write tail: ONE Set-VMBios of the complete list,
        # read back, and restore + raise on any disagreement — the whole-order
        # trap and the restore promise are the same whichever half computed
        # $fogNew. Answers the read-back rows.
        def bios_verify_tail
          <<~SCRIPT
            Set-VMBios -VM $VM -BootOrder $fogNew
            $fogAfter = @((Get-VMBios -VM $VM).BootOrder)
            if (($fogAfter -join ',') -ne ($fogNew -join ',')) {
              $fogRestored = $true
              try { Set-VMBios -VM $VM -BootOrder $fogOrig } catch { $fogRestored = $false }
              $fogWord = if ($fogRestored) { 'restored' } else { 'NOT restorable' }
              throw "Set-VMBios read back ($($fogAfter -join ',')) instead of ($($fogNew -join ','));" +
                    " the previous order ($($fogOrig -join ',')) was $fogWord"
            }
            $fogBios = @($fogAfter)
            #{bios_rows_render}
          SCRIPT
        end

        # Read the full ordered identity sequence back — guarded, because a
        # read-back that throws after a successful write must still restore —
        # and on any mismatch restore the captured order best-effort (guarded
        # too: a restore that itself throws reports inside the mismatch error
        # rather than replacing it) and raise naming both facts. The write the
        # caller renders above is deliberately NOT guarded: if that single
        # Set-VMFirmware throws, the error reaches the caller raw, because
        # whether a refused write leaves the order intact is a host fact this
        # project has never measured, and a restore invented around an
        # unmeasured atomicity could itself be the thing that reorders the VM.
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
# rubocop:enable Metrics/ModuleLength
