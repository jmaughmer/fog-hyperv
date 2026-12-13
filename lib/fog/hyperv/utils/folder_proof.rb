# frozen_string_literal: true

require 'fog/hyperv/utils/destructive_path'
require 'fog/hyperv/utils/ps_quote'

module Fog
  module Hyperv
    module Utils
      # The proof a recursing folder delete must obtain before it may recurse: in
      # one read taken before anything mutates, the folder is this machine's own
      # home — it holds a .vmcx of this machine's name or GUID and no config file
      # of any other machine — and is neither reparse point nor hidden location.
      module FolderProof
        module_function

        # Existence and contents in one read; %<path>s is a single-quoted literal
        # and names arrive '|'-joined because ';' is a legal NTFS filename. The walk
        # is an explicit queue: -Recurse descends through child junctions, and a proof
        # that walks through one never sees it to refuse it.
        FOLDER_PROOF_SCRIPT = <<~PS
          $fogPath = %<path>s
          if (-not (Test-Path -LiteralPath $fogPath -PathType Container)) { 'ABSENT' }
          else {
            $fogRoot = Get-Item -LiteralPath $fogPath -Force
            if ($fogRoot.Attributes -band [IO.FileAttributes]::ReparsePoint) { 'KEEP:REPARSE' }
            elseif ($fogRoot.Attributes -band [IO.FileAttributes]::Hidden) { 'KEEP:HIDDEN' }
            else {
              $fogQueue = New-Object System.Collections.Generic.Queue[string]
              $fogQueue.Enqueue($fogPath)
              $fogAll = New-Object System.Collections.ArrayList
              $fogNested = $false
              while (-not $fogNested -and $fogQueue.Count -gt 0) {
                $fogCur = $fogQueue.Dequeue()
                foreach ($fogEntry in [System.IO.DirectoryInfo]::new($fogCur).GetFileSystemInfos()) {
                  if ($fogEntry.Attributes -band [IO.FileAttributes]::ReparsePoint) { $fogNested = $true; break }
                  $null = $fogAll.Add($fogEntry)
                  if ($fogEntry -is [System.IO.DirectoryInfo]) { $fogQueue.Enqueue($fogEntry.FullName) }
                }
              }
              if ($fogNested) { 'KEEP:NESTED-REPARSE' }
              elseif (@($fogAll | Where-Object { $_ -isnot [System.IO.DirectoryInfo] }).Count -eq 0) { 'DIRS-ONLY' }
              else { 'NAMES:' + (($fogAll | ForEach-Object { $_.Name }) -join '|') }
            }
          }
        PS

        DRIVE_ROOT = %r{\A[A-Za-z]:(?:[\\/][\\/]*)?\z}
        CSV_FOLDER = %r{\A[A-Za-z]:[\\/]+ClusterStorage(?:[\\/]+[^\\/]+)?[\\/]*\z}i

        KEEP_REASONS = {
          'REPARSE' => 'the folder itself is a junction or symlink — its target holds the bytes',
          'HIDDEN' => 'the folder is hidden, a default or system location rather than a placed machine home',
          'NESTED-REPARSE' => 'a nested entry is a junction or symlink, and PS 5.1 Remove-Item -Recurse ' \
                              'deletes through a child junction into its target'
        }.freeze

        # Anything the read cannot answer refuses: the caller licensed the delete.
        # @return [Boolean] false only when the folder is already absent
        def verify_deletable!(service:, folder:, name:, id:, computer_name:)
          refuse_segment!(folder, name)
          refuse_root!(folder)

          answer = service.run_cmd(
            format(FOLDER_PROOF_SCRIPT, path: Fog::Hyperv::Utils::PsQuote.quote(folder)),
            _target_computer: computer_name,
            _skip_json: true
          ).stdout.to_s.strip
          return false if answer == 'ABSENT'
          return true if answer == 'DIRS-ONLY'

          keep = /\AKEEP:(?<reason>[A-Z-]+)\z/.match(answer)
          if keep
            reason = KEEP_REASONS[keep[:reason]]
            raise Fog::Hyperv::Errors::UnsafeDeletion,
                  "refusing to delete #{folder.inspect}: #{reason || "an unknown KEEP verdict (#{keep[:reason]}) " \
                                                                     'names a state this rule cannot license a recursive delete from'}"
          end
          unless answer.start_with?('NAMES:')
            raise Fog::Hyperv::Errors::UnsafeDeletion,
                  "refusing to delete #{folder.inspect}: the contents read answered #{answer[0, 60].inspect}, " \
                  'not the shape this rule understands'
          end
          refute_foreign_configs!(folder, answer, name, id)
          true
        end

        def refuse_segment!(folder, name)
          segment = folder.to_s.split(%r{[/\\]+}).last.to_s
          return unless segment.empty? || !segment.casecmp(name.to_s).zero?

          raise Fog::Hyperv::Errors::UnsafeDeletion,
                "refusing to delete #{folder.inspect} as the config folder of #{name.inspect}: " \
                'its last path segment is not the machine name'
        end

        def refuse_root!(folder)
          value = folder.to_s
          return unless value.match?(DRIVE_ROOT) || value.match?(Fog::Hyperv::Utils::DestructivePath::CSV_ROOT) ||
                        value.match?(CSV_FOLDER)

          raise Fog::Hyperv::Errors::UnsafeDeletion,
                "refusing to recurse into #{value.inspect}: a drive root or cluster-shared-volume root " \
                'holds more machines than the one being destroyed'
        end

        # No config of any other machine, and a positive .vmcx of this one.
        def refute_foreign_configs!(folder, answer, name, id)
          names = answer.delete_prefix('NAMES:').to_s.split('|').map { |n| n.strip.downcase }.reject(&:empty?)
          configs = names.select { |n| n.end_with?('.vmcx', '.vmrs') }
          attributed = [id.to_s.downcase, name.to_s.downcase]
          config_base = ->(n) { n.sub(/\.(?:vmcx|vmrs)\z/, '') }

          foreign = configs.reject { |n| attributed.include?(config_base.call(n)) }
          unless foreign.empty?
            raise Fog::Hyperv::Errors::UnsafeDeletion,
                  "refusing to delete #{folder.inspect}: another machine's config file lives in it (#{foreign.first})"
          end
          return if configs.any? { |n| n.end_with?('.vmcx') && attributed.include?(config_base.call(n)) }

          raise Fog::Hyperv::Errors::UnsafeDeletion,
                "refusing to delete #{folder.inspect}: the folder holds no config file of this machine"
        end
      end
    end
  end
end
