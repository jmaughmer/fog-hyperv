# frozen_string_literal: true

module Fog
  module Hyperv
    class Compute
      # Direct-mode VM removal and fused teardown with disk and folder safety guards.
      module ServerRemoval
        # Remove the VM object from Hyper-V
        # @param [Boolean] underlying remove the underlying configuration directory from disk
        #   on the Hyper-V host as well. FALSE by default.
        #
        # @note if the VM has VHDs, make sure to remove them first to not leave the VM data remaining on disk
        # @note underlying will remove the +full+ path of the VM, make sure this is what you want before using it
        def destroy(underlying: false)
          require_machine_id
          requires :path if underlying
          # SCVMM removes machines through VMM rather than direct folder proofs.
          return scvmm_destroy if service.scvmm?

          # The opt-in is verified, not trusted: proof runs before anything mutates.
          folder_present = underlying && verify_underlying_deletable!
          stop turn_off: true if ready?

          service.remove_vm(computer_name: computer_name, id: id)
          destroy_folder if folder_present
          true
        end

        # Remove the VM and everything the caller named in one script: stop-if-running,
        # unregister, the approved VHDs, and the verified folder when opted into.
        #
        # @param delete_vhd_paths [Array<String>] disk paths to delete after the unregister; a disk
        #   a child names, or whose folder holds a disk that cannot be read, is kept and logged,
        #   and so is the folder that holds it.
        # @param [Boolean] underlying also remove the verified configuration directory, same proof as {#destroy}.
        # @param [Boolean] remove_cluster_role first remove the machine's clustered role, so a
        #   clustered destroy runs the whole chain in one shell.
        def teardown(delete_vhd_paths: [], underlying: false, remove_cluster_role: false)
          # SCVMM removes through the VMM server — a teardown that never unregistered is worse than a refusal.
          raise Fog::Hyperv::Errors::OperationRefused, 'use service.remove_scvmm_vm in SCVMM mode' if service.scvmm?

          requires :id
          requires :path if underlying

          vhd_paths = Array(delete_vhd_paths).map do |vhd_path|
            Fog::Hyperv::Utils::DestructivePath.validate_destructive_path!(vhd_path, :teardown, allow_unc: true)
          end
          # Check the folder before anything is sent: it must carry the machine's name and must
          # not be a root. The script looks for junctions right before the delete.
          if underlying
            Fog::Hyperv::Utils::DestructivePath.validate_destructive_path!(path, :teardown)
            Fog::Hyperv::Utils::FolderProof.refuse_segment!(path, attributes[:name])
            Fog::Hyperv::Utils::FolderProof.refuse_root!(path)
          end

          out = service.run_cmd(
            teardown_script(vhd_paths, underlying, remove_cluster_role),
            _target_computer: computer_name,
            _skip_json: true,
            _retryable: false
          )
          # The VM is already unregistered here, so a keep is reported, never raised:
          # the machine is gone either way, and re-running the teardown re-asks.
          out.stdout.to_s.lines.map(&:strip).select { |line| line.start_with?('KEPT-') }.each do |line|
            Fog::Logger.warning("teardown kept what it could not prove safe to delete: #{line}")
          end
          self.state = :Off
          true
        end

        private

        # The one script #teardown runs: the optional role removal, stop unless Off, unregister,
        # delete approved disks, then the verified folder — the proof walk fused in right before
        # the folder delete. A disk that cannot be proven childless is kept, and so is the folder
        # that holds it.
        def teardown_script(vhd_paths, underlying, remove_cluster_role)
          lines = []
          if remove_cluster_role
            lines << "$WarningPreference = 'SilentlyContinue'"
            lines << Fog::Hyperv::Utils::ClusterRole::VM_ID_HELPER
            lines << Fog::Hyperv::Utils::ClusterRole.build_role_removal_body(id)
          end
          lines += [
            "$fogVm = Get-VM -Id '#{Fog::Hyperv::Utils::PsQuote.escape(id)}'",
            # A saved machine has no process to stop: its state file is removed instead.
            "if ($fogVm.State -eq 'Saved' -or $fogVm.State -eq 'SavedCritical') {",
            '  $null = Remove-VMSavedState -VM $fogVm',
            '} elseif ($fogVm.State -ne \'Off\') {',
            '  $null = Stop-VM -VM $fogVm -TurnOff -Force',
            '}',
            'Remove-VM -VM $fogVm -Force',
            '$fogKept = $false'
          ]
          vhd_paths.each do |vhd_path|
            share_arm = Fog::Hyperv::Utils::DestructivePath.unreachable_share_arm(vhd_path)
            lines += [
              "$fogTarget = '#{Fog::Hyperv::Utils::PsQuote.escape(vhd_path)}'",
              "#{share_arm}if (Test-Path -LiteralPath $fogTarget) {",
              '$fogDir = [System.IO.Path]::GetDirectoryName($fogTarget)',
              Fog::Hyperv::Utils::VhdChildGuard.scan_half,
              "if ($fogKids.Count -gt 0) { $fogKept = $true; Write-Output ('KEPT-CHAIN ' + $fogTarget) }",
              'elseif ($fogUnread.Count -gt 0) { $fogKept = $true; ' \
              "Write-Output ('KEPT-UNREADABLE ' + $fogTarget + ' :: ' + ($fogUnread -join '; ')) }",
              'else { Remove-Item -LiteralPath $fogTarget -Force }',
              '}'
            ]
          end
          lines << folder_proof_half if underlying
          lines.join("\n")
        end

        # Re-check the folder immediately before its recursive delete, in the
        # same shell after the unregister.
        def destroy_folder
          return service.remove_item(path: path, computer_name: computer_name, recurse: true) unless fused_destroy?

          script = "$fogKept = $false\n#{folder_proof_half}"
          out = service.run_cmd(
            script,
            _target_computer: computer_name,
            _skip_json: true,
            _retryable: false
          )
          out.stdout.to_s.lines.map(&:strip).select { |line| line.start_with?('KEPT-') }.each do |line|
            Fog::Logger.warning("destroy kept what it could not prove safe to delete: #{line}")
          end
        end

        # Older service doubles expose only the legacy request; the real client
        # also exposes run_cmdlist and takes the fused path.
        def fused_destroy?
          service.respond_to?(:run_cmd) && (service.respond_to?(:run_cmdlist) || !service.respond_to?(:remove_item))
        end

        # Fused reparse-safe folder check right before deletion, mirroring FolderProof.
        def folder_proof_half
          folder = Fog::Hyperv::Utils::PsQuote.quote(path)
          proof = format(Fog::Hyperv::Utils::FolderProof::FOLDER_PROOF_SCRIPT, path: folder)
          name_lc = Fog::Hyperv::Utils::PsQuote.quote(attributes[:name].to_s.downcase)
          id_lc = Fog::Hyperv::Utils::PsQuote.quote(id.to_s.downcase)
          <<~PS
            $fogProof = & {
            #{proof}
            }
            if ($fogKept) { Write-Output ('KEPT-FOLDER ' + #{folder} + ' :: DISKS-KEPT') }
            elseif ($fogProof -eq 'ABSENT') {
              # already gone, nothing to delete
            }
            elseif ($fogProof -match '^KEEP:(?<reason>[A-Z-]+)$') { Write-Output ('KEPT-FOLDER ' + #{folder} + ' :: ' + $Matches['reason']) }
            elseif ($fogProof -eq 'DIRS-ONLY') {
              # No file remains: this destroy's own unregister and sweep emptied it.
              Remove-Item -LiteralPath #{folder} -Recurse -Force
            }
            elseif ($fogProof -like 'NAMES:*') {
              $fogNameList = @($fogProof.Substring(6) -split '\\|' | ForEach-Object { $_.Trim().ToLower() } | Where-Object { $_ })
              $fogOwn = @(#{name_lc}, #{id_lc})
              $fogConfigs = @($fogNameList | Where-Object { $_ -like '*.vmcx' -or $_ -like '*.vmrs' })
              $fogForeign = @($fogConfigs | Where-Object { $fogOwn -notcontains ($_ -replace '\\.(vmcx|vmrs)$', '') })
              $fogOwnVmcx = @($fogConfigs | Where-Object { $_ -like '*.vmcx' -and $fogOwn -contains ($_ -replace '\\.(vmcx|vmrs)$', '') })
              if ($fogForeign.Count -gt 0) { Write-Output ('KEPT-FOLDER ' + #{folder} + ' :: FOREIGN-CONFIG') }
              elseif ($fogOwnVmcx.Count -eq 0) { Write-Output ('KEPT-FOLDER ' + #{folder} + ' :: NO-OWN-CONFIG') }
              else { Remove-Item -LiteralPath #{folder} -Recurse -Force }
            }
            else { Write-Output ('KEPT-FOLDER ' + #{folder} + ' :: UNREADABLE-VERDICT') }
          PS
        end

        # @return [Boolean] false only when the folder is already absent
        def verify_underlying_deletable!
          Fog::Hyperv::Utils::DestructivePath.validate_destructive_path!(path, :destroy, root: true)
          Fog::Hyperv::Utils::FolderProof.verify_deletable!(
            service: service,
            folder: path.to_s,
            name: attributes[:name],
            id: attributes[:id],
            computer_name: computer_name
          )
        end
      end
    end
  end
end
