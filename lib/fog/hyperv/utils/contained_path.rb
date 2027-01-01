# frozen_string_literal: true

require 'fog/hyperv/utils/ps_quote'

module Fog
  module Hyperv
    module Utils
      # The checks a path must pass to be honoured as ONE location inside a
      # caller-named root, and the scripts that remove exactly such files.
      module ContainedPath
        module_function

        # Characters the removal script renders without the shell re-reading them.
        # Colon only as the drive prefix: elsewhere it names an alternate data stream.
        ALLOWED_CHARS = /\A[\p{L}\p{N} .\-_:\\'()+,@]+\z/

        def colon_ok?(value)
          if value.start_with?('\\\\')
            value.index(':').nil?
          else
            value.match?(/\A[A-Za-z]:\\/) && value.index(':', 2).nil?
          end
        end

        def validate_contained_path!(value, request, allow_root: false)
          Fog::Hyperv::Utils::DestructivePath.validate_destructive_path!(value, request,
                                                                         allow_unc: true, root: allow_root)

          unless value.match?(ALLOWED_CHARS)
            raise Fog::Hyperv::Errors::InvalidDestructivePath,
                  "#{request} refuses a path outside the accepted characters " \
                  "(letters, digits, space, . - _ : \\ ' ( ) + , @): $ and a backtick are expanded by " \
                  'the shell, ; | < > would end the statement, and / is a real NTFS separator a ' \
                  'containment comparison on \\ alone would not see'
          end

          unless colon_ok?(value)
            raise Fog::Hyperv::Errors::InvalidDestructivePath,
                  "#{request} refuses a colon outside the drive prefix: `#{value}` names an NTFS " \
                  'alternate data stream, and deleting a stream answers success while the file the ' \
                  'containment check licensed still stands'
          end

          value
        end

        # The same refusal for the operator-supplied root, which must be absolute.
        def validate_root!(value, request)
          Fog::Hyperv::Utils::DestructivePath.validate_destructive_path!(value, request, allow_unc: true, root: true)

          unless value.match?(ALLOWED_CHARS) && colon_ok?(value)
            raise Fog::Hyperv::Errors::InvalidDestructivePath,
                  "#{request} takes the directory it may work inside as an absolute path and got " \
                  "`#{value.inspect}`; a relative or unanchored root contains nothing"
          end

          value
        end

        # NTFS-style containment: case/separator-insensitive, separator boundary required.
        def contained?(path, root)
          path = normalize(path)
          root = normalize(root)
          return false if path.nil? || root.nil?
          return false if path.split('\\').include?('..') || root.split('\\').include?('..')

          prefix = root.end_with?('\\') ? root : "#{root}\\"
          path == root || path.start_with?(prefix)
        end

        # Refuse, naming both sides, unless the path is inside the root.
        def validate_contained!(path, root, request)
          unless contained?(path, root)
            raise Fog::Hyperv::Errors::InvalidDestructivePath,
                  "#{request} refuses #{path} because it is neither #{root} nor inside it: the root is " \
                  'the scope this request may touch, and a path outside it names something the caller ' \
                  'never meant to reach'
          end

          path
        end

        # One script answering per file; absence answers removed=false, so retry is safe.
        def build_files_removal_script(paths, roots: nil)
          anchored = !roots.nil?
          quoted = paths.map do |path|
            Fog::Hyperv::Utils::PsQuote.quote(validate_contained_path!(path, 'the batched file cleanup',
                                                                       allow_root: anchored))
          end
          anchors = quote_removal_anchors(paths.length, roots)

          <<~SCRIPT
            $fogPaths = @(#{quoted.join(', ')})
            $fogRoots = @(#{anchors.join(', ')})
            $fogCleanDirs = @{}
            $fogResults = for ($fogIndex = 0; $fogIndex -lt $fogPaths.Count; $fogIndex++) {
              $p = $fogPaths[$fogIndex]
              $fogRemoved = $false
              $fogError = ''
              if (-not (Test-Path -LiteralPath $p)) {
                $fogItem = $null
              } else {
                $fogItem = Get-Item -LiteralPath $p -Force
              }
              if ($null -eq $fogItem) {
              } elseif ($fogItem.PSIsContainer) {
                $fogError = 'remove_files removes files, not folders: a folder''s contents are a scope decision it will not take'
              } else {
                # One locked file answers its own error; it does not abort the
                # batch (ErrorActionPreference is Stop out here).
                try {
                  if ($fogItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                    throw 'remove_files refuses: destination or parent directory is a reparse point'
                  }
                  #{removal_reparse_guard}
                  Remove-Item -LiteralPath $p -Force
                  $fogRemoved = $true
                } catch {
                  $fogError = $_.Exception.Message
                }
              }
              [ordered]@{ path = $p; removed = $fogRemoved; error = $fogError }
            }
            $fogResults | ConvertTo-Json -Compress -Depth 3
          SCRIPT
        end

        def quote_removal_anchors(count, roots)
          Array.new(count) do |index|
            root = roots.is_a?(Array) ? roots[index] : roots
            root ? Fog::Hyperv::Utils::PsQuote.quote(root) : '$null'
          end
        end

        def removal_reparse_guard
          <<~PS.strip
            $fogReparse = [System.IO.Path]::GetDirectoryName([System.IO.Path]::GetFullPath($p))
            $fogStop = if ($fogIndex -lt $fogRoots.Count) { $fogRoots[$fogIndex] } else { $null }
            while (-not [string]::IsNullOrEmpty($fogReparse)) {
              $fogKey = $fogReparse.TrimEnd('\\').ToUpperInvariant()
              if ($fogCleanDirs.ContainsKey($fogKey)) { break }
              if ($fogStop -and [string]::Equals($fogReparse.TrimEnd('\\'), $fogStop.TrimEnd('\\'), [StringComparison]::OrdinalIgnoreCase)) { break }
              if (Test-Path -LiteralPath $fogReparse) {
                if ((Get-Item -LiteralPath $fogReparse -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
                  throw 'remove_files refuses: destination or parent directory is a reparse point'
                }
                $fogCleanDirs[$fogKey] = $true
              }
              if (-not $fogStop) { break }
              $fogReparse = [System.IO.Path]::GetDirectoryName($fogReparse)
            }
          PS
        end

        def normalize(value)
          return nil unless value.is_a?(String)

          cleaned = value.tr('/', '\\').upcase.sub(/\\+\z/, '')
          cleaned.match?(/\A[A-Z]:\z/) ? "#{cleaned}\\" : cleaned
        end
      end
    end
  end
end
