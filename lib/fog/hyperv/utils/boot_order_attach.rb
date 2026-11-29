# frozen_string_literal: true

require 'fog/json'
require 'fog/hyperv/utils/boot_order'
require 'fog/hyperv/utils/ps_quote'

module Fog::Hyperv
  module Utils
    # The attach compound of BootOrder, in its own file so neither outgrows
    # the size cap: this module's length is the size of the PowerShell it
    # renders, and mount-and-promote is a distinct contract from the reorder
    # requests. The same module — callers and tests address one utility,
    # BootOrder.build_attach_script — and the halves it shares with the
    # reorder (identity functions, row rendering, the verify-restore tails)
    # stay single-copied in boot_order.rb.
    module BootOrder
      class << self
        # The bootdisk attach compound in one script: optionally switch the
        # UEFI Secure Boot template, put the media on the VM's DVD drive
        # (adding a drive when it has none), then move that drive to the front
        # of the boot order under the same capture/write-once/read-back/restore
        # contract as build_set_script. The promoted entry is bound at RUNTIME
        # (the drive may not exist until this script adds it), which is why
        # this half names $DVD directly instead of decoding a request JSON.
        # The order of writes is the failure story: the template is the one
        # host-dependent write (an unknown name throws), so it runs first and a
        # refused attach has changed nothing.
        def build_attach_script(path:, secure_boot_template: nil)
          template = secure_boot_template.to_s.strip
          template_lines =
            if template.empty?
              ''
            else
              <<~SCRIPT
                if ($VM.Generation -ne 2) {
                  throw 'attach_vm_boot_dvd refuses: -SecureBootTemplate is a generation 2 (UEFI) firmware setting and this VM is not one'
                }
                $VM | Set-VMFirmware -SecureBootTemplate '#{Fog::Hyperv::Utils::PsQuote.escape(template)}'
              SCRIPT
            end

          <<~SCRIPT
            #{template_lines.empty? ? '' : indent(template_lines)}
            #{attach_drive_half(Fog::Hyperv::Utils::PsQuote.escape(path))}
            if ($VM.Generation -eq 1) {
            #{indent(attach_bios_half)}
            } else {
            #{indent("#{attach_uefi_half}#{verify_half('attach_vm_boot_dvd')}")}
            }
          SCRIPT
        end

        def attach_drive_half(escaped_path)
          <<~SCRIPT
            $DVD = @($VM | Get-VMDvdDrive) | Select-Object -First 1
            if ($null -eq $DVD) { $DVD = $VM | Add-VMDvdDrive -PassThru }
            if ($null -eq $DVD) { throw 'attach_vm_boot_dvd refuses: the host answered no DVD drive, existing or added' }
            $DVD | Set-VMDvdDrive -Path '#{escaped_path}'
          SCRIPT
        end

        # DVD-first on the UEFI side: the drive's own entry moves to the front
        # when the order carries it (compared by device Id, never by object
        # reference), and the freshly held device is placed when it does not —
        # measured, -BootOrder accepts and places a freshly fetched device
        # object. Every other entry rides the tail in its existing order.
        def attach_uefi_half
          <<~SCRIPT
            $fogFw = $VM | Get-VMFirmware
            #{identity_functions}
            $fogOrig = @($fogFw.BootOrder)
            $fogExp = New-Object System.Collections.Generic.List[object]
            $fogWant = New-Object System.Collections.Generic.List[string]
            $fogTaken = New-Object System.Collections.Generic.List[object]
            $fogHere = @($fogOrig | Where-Object { ((fog-class $_) -eq 'DvdDrive') -and ((fog-id $_) -eq "$($DVD.Id)") })
            if ($fogHere.Count -gt 0) {
              $fogTaken.Add($fogHere[0])
              $fogExp.Add($fogHere[0])
            } else {
              $fogExp.Add($DVD)
            }
            $fogWant.Add('DvdDrive|' + "$($DVD.Id)")
            foreach ($fogE in $fogOrig) {
              if (-not $fogTaken.Contains($fogE)) {
                $fogExp.Add($fogE)
                $fogWant.Add((fog-class $fogE) + '|' + (fog-id $fogE))
              }
            }
            $VM | Set-VMFirmware -BootOrder $fogExp.ToArray()
          SCRIPT
        end

        # DVD-first on the BIOS side: the CD class token moves to the front.
        # A BIOS order addresses classes, and one the order does not carry
        # cannot be promoted without inventing a firmware entry — refused,
        # like every other reorder this module does.
        def attach_bios_half
          <<~SCRIPT
            $fogBios = @((Get-VMBios -VM $VM).BootOrder)
            $fogOrig = @($fogBios)
            if ($fogBios -notcontains 'CD') {
              throw "attach_vm_boot_dvd refuses: this VM's BIOS boot order carries no CD entry to promote"
            }
            $fogNew = @('CD') + @($fogBios | Where-Object { $_ -ne 'CD' })
            #{bios_verify_tail}
          SCRIPT
        end
      end
    end
  end
end
