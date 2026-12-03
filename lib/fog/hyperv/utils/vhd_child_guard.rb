# frozen_string_literal: true

module Fog
  module Hyperv
    module Utils
      # Fail-closed differencing-child scan shared by Server#teardown and Vhd#destroy.
      # Expects $fogTarget and $fogDir; populates $fogKids and $fogUnread.
      module VhdChildGuard
        EXTENSIONS = %w[.vhd .vhdx .avhd .avhdx].freeze

        module_function

        def scan_half
          list = EXTENSIONS.map { |ext| "'#{ext}'" }.join(', ')
          <<~SCRIPT
            $fogKids = @()
            $fogUnread = @()
            $fogFiles = @()
            try {
              $fogExt = @(#{list})
              $fogAll = @(Get-ChildItem -LiteralPath $fogDir -File -ErrorAction Stop)
              $fogFiles = @($fogAll | Where-Object { $fogExt -contains $_.Extension })
            } catch {
              $fogUnread += ('folder listing failed: ' + $_.Exception.Message)
            }
            foreach ($fogFile in $fogFiles) {
              if ($fogFile.FullName -eq $fogTarget) { continue }
              try {
                $fogVhd = Get-VHD -Path $fogFile.FullName -ErrorAction Stop
                if ($fogVhd.ParentPath -eq $fogTarget) { $fogKids += $fogFile.FullName }
              } catch {
                $fogUnread += $fogFile.FullName
              }
            }
          SCRIPT
        end
      end
    end
  end
end
