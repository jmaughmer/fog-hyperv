# frozen_string_literal: true

module Fog
  module Hyperv
    module Utils
      # The cluster media-write dance, measured on Windows Server 2025: a
      # Set-VMDvdDrive on a clustered VM APPLIES the media while the cmdlet's
      # automatic sync throws Update-ClusterVirtualMachineConfiguration; the
      # documented -VMId repair answers OK where -Name refuses an offline
      # machine. Swallow only that message, only on clustered machines, prove
      # every write by a fresh read, run the sync; elsewhere the cmdlet's own
      # error stays the verdict.
      module DvdMedia
        class << self
          # Defines $fogClustered; a refused cluster read counts as not clustered.
          # Remote clustering cmdlets warn into the shell fog parses answers from.
          def clustered_guard_half
            <<~SCRIPT
              $fogClustered = $false
              if (Get-Command Get-ClusterGroup -ErrorAction SilentlyContinue) { $fogClustered = (& { $WarningPreference = 'SilentlyContinue'; try { (@(Get-ClusterGroup -VMId ([guid]$VM.Id) -WarningAction SilentlyContinue -ErrorAction Stop 3>$null).Count -gt 0) } catch { $false } }) }
            SCRIPT
          end

          # The scope is what reaches the nested sync's warning: a -WarningAction
          # on the cmdlet measured back useless against it.
          def media_write_half(path_literal)
            <<~SCRIPT
              & { $WarningPreference = 'SilentlyContinue'; try { $DVD | Set-VMDvdDrive -Path #{path_literal} -ErrorAction Stop } catch { if (-not $fogClustered) { throw }; if ($_.Exception.Message -notlike '*Update-ClusterVirtualMachineConfiguration*') { throw } } }
            SCRIPT
          end

          # Attach's proof: the drive, re-read and matched by device Id, names the
          # media it was just given.
          def drive_proof_half(path_literal)
            <<~SCRIPT
              $fogDriveBack = @($VM | Get-VMDvdDrive) | Where-Object { $_.Id -eq $DVD.Id } | Select-Object -First 1
              if (([string]$fogDriveBack.Path) -ne #{path_literal}) { throw ("attach_vm_boot_dvd refuses: the drive read back (" + [string]$fogDriveBack.Path + ") instead of the media it was given") }
            SCRIPT
          end

          def cluster_sync_half
            <<~SCRIPT
              if ($fogClustered) { (& { $WarningPreference = 'SilentlyContinue'; Update-ClusterVirtualMachineConfiguration -VMId ([guid]$VM.Id) -WarningAction SilentlyContinue -ErrorAction Stop 3>$null }) | Out-Null }
            SCRIPT
          end

          # Guard, write, sync: for requests whose proof is the read that closes
          # the same shell after the script.
          def media_dance(path_literal)
            [clustered_guard_half, media_write_half(path_literal), cluster_sync_half].join
          end
        end
      end
    end
  end
end
