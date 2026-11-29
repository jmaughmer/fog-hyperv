# frozen_string_literal: true

require 'fog/json'
require 'fog/hyperv/utils/ps_quote'

module Fog
  module Hyperv
    module Utils
      # One PowerShell script that answers everything the VM display page reads:
      # the firmware branch for the machine's generation, its network adapters,
      # its hard drives, and Get-VHD for every drive path the drive leg named —
      # in a single shell instead of one shell per section and one per disk.
      #
      # The per-section field projections are passed in (the request owns them,
      # derived from the model classes) so each leg answers field-for-field what
      # the lazy per-attribute request answers for that section. A section whose
      # read failed rides as nil and the lazy path stays untouched for it: the
      # batch is an optimization, and a page that degrades section by section
      # tells the truth while a page from a failed batch that trusted partial
      # rows would not.
      module DisplaySummary
        def self.build_script(vm_id:, firmware_command:, firmware_fields:, adapter_fields:,
                              drive_fields:, vhd_fields:)
          <<~SCRIPT
            $fogOut = $null
            $fogErr = $null
            try {
              $fogVM = Get-VM -VMId #{Fog::Hyperv::Utils::PsQuote.quote(vm_id.to_s)} -ErrorAction Stop
              $fogFw = try { @($fogVM | #{firmware_command} -ErrorAction Stop | Select-Object -Property #{fields(firmware_fields)}) } catch { $null }
              $fogNic = try { @($fogVM | Get-VMNetworkAdapter -ErrorAction Stop | Select-Object -Property #{fields(adapter_fields)}) } catch { $null }
              $fogDsk = @($fogVM | Get-VMHardDiskDrive -ErrorAction Stop | Select-Object -Property #{fields(drive_fields)})
              $fogVhd = @()
              foreach ($fogD in $fogDsk) {
                if ($fogD.Path) {
                  try { $fogVhd += @(Get-VHD -Path $fogD.Path -ErrorAction Stop | Select-Object -Property #{fields(vhd_fields)}) } catch { }
                }
              }
              $fogOut = ConvertTo-Json -Compress -Depth 5 -InputObject ([PSCustomObject]@{ firmware = $fogFw; network_adapters = $fogNic; hard_drives = $fogDsk; vhds = $fogVhd })
            } catch { $fogErr = $_ }
            if ($fogOut) { $fogOut } else { ConvertTo-Json -Compress -InputObject ([PSCustomObject]@{ error = "$($fogErr.Exception.GetType().Name): $($fogErr.ErrorDetails.Message)" }) }
          SCRIPT
        end

        # Decode the batch's own JSON the way the transport decodes what it
        # parses: uncamelized, symbol-keyed. A missing machine, a failed core
        # read, and an unreadable shape all raise; the empty per-section arrays
        # are answers and pass through.
        def self.decode(out)
          body = out.stdout.to_s.strip
          raise Fog::Hyperv::Errors::ServiceError, 'the display summary read answered nothing' if body.empty?

          reply = begin
            Fog::Hyperv.uncamelize(Fog::JSON.decode(body))
          rescue StandardError
            raise Fog::Hyperv::Errors::ServiceError, 'the display summary read answered no decodable JSON'
          end
          raise Fog::Hyperv::Errors::ServiceError, "the display summary read failed (#{reply[:error]})" if reply[:error]
          raise Fog::Hyperv::Errors::ServiceError, 'the display summary read answered no drive section' unless reply[:hard_drives].is_a?(Array)

          reply
        end

        # The projections ride single-quoted literals exactly as build_pscall
        # renders them — same quoting, same comma-joined argument mode.
        def self.fields(list)
          Fog::Hyperv.camelize([list].flatten)
                  .map { |field| Fog::Hyperv::Utils::PsQuote.quote(field.to_s) }
                  .join(',')
        end

        private_class_method :fields
      end
    end
  end
end
