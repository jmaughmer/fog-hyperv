# frozen_string_literal: true

module Fog
  module Hyperv
    class Compute
      # Removing a machine and everything the caller named: the plain remove,
      # the one-script teardown with its approved-disk sweep and verified
      # folder, and the proof the folder opt-in rides.
      module ServerRemoval
        # Remove the VM object from Hyper-V
        # @param [Boolean] underlying remove the underlying configuration directory from disk
        #   on the Hyper-V host as well. FALSE by default.
        #
        # @note if the VM has VHDs, make sure to remove them first to not leave the VM data remaining on disk
        # @note underlying will remove the +full+ path of the VM, make sure this is what you want before using it
        def destroy(underlying: false)
          requires :id
          requires :path if underlying
          # The SCVMM mode removes through the VMM server — the folder proof
          # is a direct-mode concept, and the plugin's lifecycle owns the
          # richer SCVMM destroy flow.
          return scvmm_destroy if service.scvmm?

          # The opt-in is verified, not trusted: proof runs before anything mutates.
          folder_present = underlying && verify_underlying_deletable!
          stop turn_off: true if ready?

          service.remove_vm(computer_name: computer_name, id: id)
          service.remove_item(path: path, computer_name: computer_name, recurse: true) if folder_present
          true
        end

        # Remove the VM and everything the caller named in one script: stop-if-running,
        # unregister, the approved VHDs, and the verified folder when opted into.
        #
        # @param delete_vhd_paths [Array<String>] disk paths to delete after the unregister; a disk
        #   a child names, or whose folder holds a disk that cannot be read, is kept and logged,
        #   and so is the folder that holds it.
        # @param [Boolean] underlying also remove the verified configuration directory, same proof as {#destroy}.
        def teardown(delete_vhd_paths: [], underlying: false)
          # SCVMM removes through the VMM server — a teardown that never unregistered is worse than a refusal.
          raise Fog::Hyperv::Errors::OperationRefused, 'use service.remove_scvmm_vm in SCVMM mode' if service.scvmm?

          requires :id
          requires :path if underlying

          vhd_paths = Array(delete_vhd_paths).map do |vhd_path|
            Fog::Hyperv::Utils::DestructivePath.validate_destructive_path!(vhd_path, :teardown, allow_unc: false)
          end
          folder_present = underlying && verify_underlying_deletable!

          out = service.run_cmd(
            teardown_script(vhd_paths, folder_present),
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

        # The one script #teardown runs: stop unless Off, unregister, delete approved disks,
        # then the verified folder. A disk that cannot be proven childless is kept, and
        # so is the folder that holds it.
        def teardown_script(vhd_paths, folder_present)
          lines = [
            "$fogVm = Get-VM -Id '#{Fog::Hyperv::Utils::PsQuote.escape(id)}'",
            # A Saved machine holds its state in the file: discard it first;
            # only another state rides the hard stop.
            "if ($fogVm.State -eq 'Saved' -or $fogVm.State -eq 'SavedCritical') {",
            '  $null = Remove-VMSavedState -VM $fogVm',
            '} elseif ($fogVm.State -ne \'Off\') {',
            '  $null = Stop-VM -VM $fogVm -TurnOff -Force',
            '}',
            'Remove-VM -VM $fogVm -Force',
            '$fogKept = $false'
          ]
          vhd_paths.each do |vhd_path|
            lines += [
              "$fogTarget = '#{Fog::Hyperv::Utils::PsQuote.escape(vhd_path)}'",
              'if (Test-Path -LiteralPath $fogTarget) {',
              '$fogDir = [System.IO.Path]::GetDirectoryName($fogTarget)',
              Fog::Hyperv::Utils::VhdChildGuard.scan_half,
              "if ($fogKids.Count -gt 0) { $fogKept = $true; Write-Output ('KEPT-CHAIN ' + $fogTarget) }",
              'elseif ($fogUnread.Count -gt 0) { $fogKept = $true; ' \
              "Write-Output ('KEPT-UNREADABLE ' + $fogTarget + ' :: ' + ($fogUnread -join '; ')) }",
              'else { Remove-Item -LiteralPath $fogTarget -Force }',
              '}'
            ]
          end
          if folder_present
            folder = Fog::Hyperv::Utils::PsQuote.escape(path)
            lines << "if ($fogKept) { Write-Output 'KEPT-FOLDER #{folder}' } " \
                     "else { Remove-Item -LiteralPath '#{folder}' -Recurse -Force }"
          end
          lines.join("\n")
        end

        # @return [Boolean] false only when the folder is already absent
        def verify_underlying_deletable!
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
