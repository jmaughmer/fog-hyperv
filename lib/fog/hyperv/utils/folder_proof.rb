# frozen_string_literal: true

require 'English'
require 'fog/hyperv/utils/destructive_path'
require 'fog/hyperv/utils/ps_quote'

module Fog
  module Hyperv
    module Utils
      # The proof a recursing folder delete must obtain before it is allowed
      # to recurse: the folder is this machine's own home, on this node, in
      # one read taken before anything mutates.
      #
      # Attribution rule: the folder belongs to this machine only if it holds
      # a .vmcx of THIS machine's name or GUID and no config file (.vmcx or
      # .vmrs) of any other machine. The read answers child NAMES only, never
      # full paths — a parent junction's whole target would otherwise ride in
      # every child's reported path and confuse the exact base-name
      # attribution below.
      #
      # Reparse and hidden locations are KEEP verdicts rather than deletes:
      # a junction's or symlink's target holds the bytes, and PS 5.1
      # Remove-Item -Recurse deletes THROUGH a child junction into its
      # target — so a reparse anywhere inside (the folder itself or a nested
      # entry) voids the recursive delete. A hidden folder is a default or
      # system location, not a machine's placed home.
      module FolderProof
        module_function

        # Exists and contents in one script; %<path>s takes the folder as a
        # single-quoted literal. Names arrive '|'-joined because ';' is a
        # legal NTFS filename character — a ';'-split would slice one foreign
        # config into two harmless fragments.
        FOLDER_PROOF_SCRIPT = <<~'PS'.freeze
          $fogPath = %<path>s
          if (-not (Test-Path -LiteralPath $fogPath -PathType Container)) { 'ABSENT' }
          else {
            $fogRoot = Get-Item -LiteralPath $fogPath -Force
            if ($fogRoot.Attributes -band [IO.FileAttributes]::ReparsePoint) { 'KEEP:REPARSE' }
            elseif ($fogRoot.Attributes -band [IO.FileAttributes]::Hidden) { 'KEEP:HIDDEN' }
            else {
              $fogAll = @(Get-ChildItem -LiteralPath $fogPath -Force -Recurse)
              if (@($fogAll | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint }).Count -gt 0) { 'KEEP:NESTED-REPARSE' }
              else { 'NAMES:' + (($fogAll | ForEach-Object { $_.Name }) -join '|') }
            }
          }
        PS

        # Why each KEEP verdict voids the recursive delete.
        KEEP_REASONS = {
          'REPARSE' => 'the folder itself is a junction or symlink — its target holds the bytes',
          'HIDDEN' => 'the folder is hidden, a default or system location rather than a placed machine home',
          'NESTED-REPARSE' => 'a nested entry is a junction or symlink, and PS 5.1 Remove-Item -Recurse ' \
                             'deletes through a child junction into its target'
        }.freeze

        DRIVE_ROOT = %r{\A[A-Za-z]:(?:[\\/][\\/]*)?\z}
        # Bare ClusterStorage, a volume folder, with or without trailing
        # separators: every shape holds more machines than the one being
        # destroyed.
        CSV_FOLDER = %r{\A[A-Za-z]:[\\/]+ClusterStorage(?:[\\/]+[^\\/]+)?[\\/]*\z}i

        # The checks a recursing delete must pass, and the one read they
        # need. Anything the read cannot answer (an error, a shape this rule
        # does not know) refuses: the caller licensed the delete, and no
        # answer licenses it.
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

        # The last path segment must BE the machine name — a suffix match let
        # C:\VMs\my-other-vm delete as "vm".
        def refuse_segment!(folder, name)
          segment = folder.to_s.split(%r{[/\\]+}).last.to_s
          return unless segment.empty? || !segment.casecmp(name.to_s).zero?

          raise Fog::Hyperv::Errors::UnsafeDeletion,
                "refusing to delete #{folder.inspect} as the config folder of #{name.inspect}: " \
                'its last path segment is not the machine name'
        end

        # A drive or cluster-shared-volume root — trailing separators
        # included — recursively holds every machine on the volume.
        def refuse_root!(folder)
          value = folder.to_s
          return unless value.match?(DRIVE_ROOT) || value.match?(Fog::Hyperv::Utils::DestructivePath::CSV_ROOT) ||
                        value.match?(CSV_FOLDER)

          raise Fog::Hyperv::Errors::UnsafeDeletion,
                "refusing to recurse into #{value.inspect}: a drive root or cluster-shared-volume root " \
                'holds more machines than the one being destroyed'
        end

        # The read answered this machine's names, '|'-joined. Attribution is
        # exact on the base name: the folder must hold no config file of any
        # other machine, and must positively hold a .vmcx of this machine
        # (a folder of nobody's files, or only .vmrs runtime files, is not
        # proven to be the machine's home).
        def refute_foreign_configs!(folder, answer, name, id)
          names = answer.delete_prefix('NAMES:').to_s.split('|').map { |n| n.strip.downcase }.reject(&:empty?)
          configs = names.select { |n| n.end_with?('.vmcx', '.vmrs') }
          attributed = [id.to_s.downcase, name.to_s.downcase]
          config_base = lambda { |n| n.sub(/\.(?:vmcx|vmrs)\z/, '') }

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
