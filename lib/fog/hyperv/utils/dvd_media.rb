# frozen_string_literal: true

module Fog
  module Hyperv
    module Utils
      # Set-VMDvdDrive on a clustered machine changes the media, but its automatic cluster
      # update throws. That one error is ignored on clustered machines when a new read proves
      # the change; then the update runs with -VMId, which also works for an offline machine.
      module DvdMedia
        class << self
          # Defines $fogClustered; a refused cluster read counts as not clustered.
          # Remote clustering cmdlets warn into the shell fog parses answers from.
          def clustered_guard_half
            "$fogClustered = $false\n" \
              'if (Get-Command Get-ClusterGroup -ErrorAction SilentlyContinue) { ' \
              "$fogClustered = (& { $WarningPreference = 'SilentlyContinue'; try { " \
              '(@(Get-ClusterGroup -VMId ([guid]$VM.Id) -WarningAction SilentlyContinue ' \
              "-ErrorAction Stop 3>$null).Count -gt 0) } catch { $false } }) }\n"
          end

          # The scope is what reaches the nested sync's warning: a -WarningAction
          # on the cmdlet does not reach it. $fogSwallowed answers
          # whether the cluster error was the one this dance exists for.
          def media_write_half(path_literal, allow_unverified: false)
            flag = allow_unverified ? ' -AllowUnverifiedPaths' : ''
            "$fogSwallowed = & { $WarningPreference = 'SilentlyContinue'; try { " \
              "$DVD | Set-VMDvdDrive -Path #{path_literal}#{flag} -ErrorAction Stop; $false } " \
              'catch { if (-not $fogClustered) { throw }; ' \
              "if ($_.Exception.Message -notlike '*Update-ClusterVirtualMachineConfiguration*') { throw }; " \
              "$true } }\n"
          end

          # The add on a clustered machine can answer the same Update-ClusterVirtualMachineConfiguration:
          # swallow only that message, only when clustered, and re-read the drive.
          # The assignment rides the OUTER scope: inside an & { } scriptblock it
          # would stay local and the caller would still hold no drive.
          def add_drive_half
            "$fogPrevWarn = $WarningPreference; $WarningPreference = 'SilentlyContinue'; try { " \
              '$DVD = $VM | Add-VMDvdDrive -PassThru -ErrorAction Stop; $fogSwallowed = $false } ' \
              'catch { if (-not $fogClustered) { throw }; ' \
              "if ($_.Exception.Message -notlike '*Update-ClusterVirtualMachineConfiguration*') { throw }; " \
              '$DVD = @($VM | Get-VMDvdDrive) | Select-Object -First 1; $fogSwallowed = $true } ' \
              "finally { $WarningPreference = $fogPrevWarn }\n"
          end

          # The proof every swallowed cluster error is conditional on: the drive,
          # re-read by device Id, names the media it was given ('' for an eject).
          # The ([string]) cast on the right is required: '' -ne $null is true.
          def drive_proof_half(path_literal, request: 'attach_vm_boot_dvd')
            "$fogDriveBack = @($VM | Get-VMDvdDrive) | Where-Object { $_.Id -eq $DVD.Id } | Select-Object -First 1\n" \
              "if ($null -eq $fogDriveBack) { throw '#{request} refuses: the drive it wrote no longer " \
              "answers a re-read' }\n" \
              "if (([string]$fogDriveBack.Path) -ne ([string]#{path_literal})) { " \
              "throw (\"#{request} refuses: the drive read back (\" + [string]$fogDriveBack.Path + " \
              "\") instead of the media it was given\") }\n"
          end

          def cluster_sync_half
            "if ($fogClustered) { (& { $WarningPreference = 'SilentlyContinue'; " \
              'Update-ClusterVirtualMachineConfiguration -VMId ([guid]$VM.Id) ' \
              "-WarningAction SilentlyContinue -ErrorAction Stop 3>$null }) | Out-Null }\n"
          end

          # Guard, write, and — only when the cluster error was swallowed — the
          # re-read proof, then the sync.
          def media_dance(path_literal, request:, allow_unverified: false)
            [clustered_guard_half,
             media_write_half(path_literal, allow_unverified: allow_unverified),
             "if ($fogSwallowed) {\n", drive_proof_half(path_literal, request: request), "}\n",
             cluster_sync_half].join
          end

          def clustered_mutate(write_stmt, proof_stmt)
            [clustered_guard_half,
             "$fogPrevWarn = $WarningPreference; $WarningPreference = 'SilentlyContinue'\n" \
             "$fogSwallowed = try {\n#{Array(write_stmt).join("\n")}\n$false\n} " \
             'catch { if (-not $fogClustered) { throw }; ' \
             "if ($_.Exception.Message -notlike '*Update-ClusterVirtualMachineConfiguration*') { throw }; " \
             "$true } finally { $WarningPreference = $fogPrevWarn }\n",
             "if ($fogSwallowed) { #{proof_stmt} }\n",
             cluster_sync_half].join
          end
        end
      end
    end
  end
end
