# frozen_string_literal: true

require 'fog/json'
require 'fog/hyperv/utils/boot_order'
require 'fog/hyperv/utils/dvd_media'
require 'fog/hyperv/utils/ps_quote'

module Fog
  module Hyperv
    module Utils
      # The attach compound of BootOrder; the halves it shares with the reorder
      # stay single-copied in boot_order.rb under this same module name.
      module BootOrder
        class << self
          # One script: the optional Secure Boot template switch (generation 2 only),
          # the media onto the DVD drive (added when absent), then it to boot first.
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
              #{indent(template_lines) unless template_lines.empty?}
              #{attach_drive_half(Fog::Hyperv::Utils::PsQuote.escape(path))}
              if ($VM.Generation -eq 1) {
              #{indent(attach_bios_half)}
              } else {
              #{indent("#{attach_uefi_half}#{verify_half('attach_vm_boot_dvd')}")}
              }
              # The sync rides the END: every write above must land before the cluster config refreshes.
              #{Fog::Hyperv::Utils::DvdMedia.cluster_sync_half}
            SCRIPT
          end

          def attach_drive_half(escaped_path)
            literal = "'#{escaped_path}'"
            <<~SCRIPT
              #{Fog::Hyperv::Utils::DvdMedia.clustered_guard_half}
              $DVD = @($VM | Get-VMDvdDrive) | Select-Object -First 1
              if ($null -eq $DVD) { #{Fog::Hyperv::Utils::DvdMedia.add_drive_half} }
              if ($null -eq $DVD) { throw 'attach_vm_boot_dvd refuses: the host answered no DVD drive, existing or added' }
              #{Fog::Hyperv::Utils::DvdMedia.media_write_half(literal)}
              #{Fog::Hyperv::Utils::DvdMedia.drive_proof_half(literal)}
            SCRIPT
          end

          # The drive's entry — matched by device Id, never object reference — moves
          # to the front, or the held device is placed when the order lacks one.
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

          # The BIOS order is a whole device-CLASS list written via -StartupOrder: the
          # cmdlet has no BootOrder (that phantom read answers empty, which made every
          # attach refuse) and rejects partial orders (0x80041008), so an empty read
          # takes the host default and only an order naming no CD is refused.
          def attach_bios_half
            <<~SCRIPT
              $fogReported = @((Get-VMBios -VM $VM).StartupOrder)
              $fogDefault = @('CD','IDE','LegacyNetworkAdapter','Floppy')
              $fogOrig = if ($fogReported.Count -eq 0) { $fogDefault } else { $fogReported }
              if ($fogOrig -notcontains 'CD') {
                throw "attach_vm_boot_dvd refuses: this VM's BIOS boot order carries no CD entry to promote"
              }
              $fogNew = @('CD') + @($fogOrig | Where-Object { $_ -ne 'CD' })
              #{bios_verify_tail}
            SCRIPT
          end
        end
      end
    end
  end
end
