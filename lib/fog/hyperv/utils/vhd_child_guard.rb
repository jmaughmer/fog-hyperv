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
            # Both sides canonicalize through GetFullPath after the verbatim
            # prefix strip: a differently-spelled path cannot fail open past an -eq.
            $fogTargetNorm = [System.IO.Path]::GetFullPath(($fogTarget -replace '^\\\\\\\\\\?\\\\', ''))
            try {
              $fogExt = @(#{list})
              $fogAll = @(Get-ChildItem -LiteralPath $fogDir -File -ErrorAction Stop)
              $fogFiles = @($fogAll | Where-Object { $fogExt -contains $_.Extension })
            } catch {
              $fogUnread += ('folder listing failed: ' + $_.Exception.Message)
            }
            foreach ($fogFile in $fogFiles) {
              if ($fogFile.FullName -eq $fogTargetNorm) { continue }
              try {
                # A bracketed name (vm[1].vhdx) is a wildcard class to the
                # -Path binder; the escaped form binds it as the literal.
                $fogVhd = Get-VHD -Path ([Management.Automation.WildcardPattern]::Escape($fogFile.FullName)) -ErrorAction Stop
                # A disk with no parent is not a child; a parent is compared
                # after both sides canonicalize.
                if ($fogVhd.ParentPath) {
                  $fogParent = [System.IO.Path]::GetFullPath(($fogVhd.ParentPath -replace '^\\\\\\\\\\?\\\\', ''))
                  if ($fogParent -eq $fogTargetNorm) { $fogKids += $fogFile.FullName }
                }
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
