# frozen_string_literal: true

require 'fog/json'
require 'fog/hyperv/utils/ps_quote'

module Fog
  module Hyperv
    module Utils
      # One script answering the display page's firmware, adapters, drives and Get-VHD legs in
      # a single shell; a failed section rides as nil so the lazy per-attribute path serves it.
      module DisplaySummary
        # One template, six independent legs — collapsing them into one bag
        # would hide which section each key feeds.
        # rubocop:disable-next Metrics/ParameterLists
        def self.build_script(vm_id:, firmware_command:, firmware_fields:, adapter_fields:,
                              drive_fields:, vhd_fields:)
          <<~SCRIPT
            $fogOut = $null
            $fogErr = $null
            try {
              $fogVM = Get-VM -Id #{Fog::Hyperv::Utils::PsQuote.quote(vm_id.to_s)} -ErrorAction Stop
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
            if ($fogOut) { $fogOut } else { $fogMsg = if ($fogErr.Exception.Message) { $fogErr.Exception.Message } else { $fogErr.ErrorDetails.Message }; ConvertTo-Json -Compress -InputObject ([PSCustomObject]@{ error = "$($fogErr.Exception.GetType().Name): $fogMsg" }) }
          SCRIPT
        end

        # Decodes the batch JSON (uncamelized, symbol-keyed); raises on failure or unreadable shape.
        def self.decode(out)
          body = out.stdout.to_s.strip
          raise Fog::Hyperv::Errors::ServiceError, 'the display summary read answered nothing' if body.empty?

          reply = begin
            Fog::Hyperv.uncamelize(Fog::JSON.decode(body))
          rescue StandardError
            raise Fog::Hyperv::Errors::ServiceError, 'the display summary read answered no decodable JSON'
          end
          # A decoded JSON array or scalar has no sections to read: the error
          # check below would index it with a Symbol and crash instead.
          raise Fog::Hyperv::Errors::ServiceError, 'the display summary read answered no decodable JSON object' unless reply.is_a?(Hash)
          raise Fog::Hyperv::Errors::ServiceError, "the display summary read failed (#{reply[:error]})" if reply[:error]
          unless reply[:hard_drives].is_a?(Array)
            raise Fog::Hyperv::Errors::ServiceError,
                  'the display summary read answered no drive section'
          end

          reply
        end

        # Field projections ride single-quoted literals, comma-joined.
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
