# frozen_string_literal: true

require 'fog/hyperv/utils/ps_quote'

module Fog
  module Hyperv
    module Utils
      # The checks a path must pass to be honoured as ONE location inside a
      # caller-named root, and the scripts that remove exactly such files.
      module ContainedPath
        module_function

        # `D:\…` or a UNC share; `C:foo` is drive-relative and names no fixed place.
        ABSOLUTE = /\A(?:[A-Za-z]:\\|\\\\)/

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

        # DestructivePath's answer, then accepted characters, absolute, no `..`.
        def validate_contained_path!(value, request)
          Fog::Hyperv::Utils::DestructivePath.validate_destructive_path!(value, request, allow_unc: true, root: true)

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

          unless value.match?(ABSOLUTE)
            raise Fog::Hyperv::Errors::InvalidDestructivePath,
                  "#{request} refuses a path that is not absolute: `#{value}` names no fixed place — " \
                  'C:foo is drive-relative and resolves against the service process current directory'
          end

          if value.split('\\').include?('..')
            raise Fog::Hyperv::Errors::InvalidDestructivePath,
                  "#{request} refuses `..` in a path: nothing on this side resolves it, so the literal " \
                  'location the caller names and the one the host lands on are not the same place'
          end

          value
        end

        # The same refusal for the operator-supplied root, which must be absolute.
        def validate_root!(value, request)
          Fog::Hyperv::Utils::DestructivePath.validate_destructive_path!(value, request, allow_unc: true, root: true)

          unless value.match?(ALLOWED_CHARS) && colon_ok?(value) && value.match?(ABSOLUTE)
            raise Fog::Hyperv::Errors::InvalidDestructivePath,
                  "#{request} takes the directory it may work inside as an absolute path and got " \
                  "`#{value.inspect}`; a relative or unanchored root contains nothing"
          end

          if segments(value).include?('..')
            raise Fog::Hyperv::Errors::InvalidDestructivePath,
                  "#{request} refuses `..` in its root: the directory it names is not fixed until the " \
                  'process current directory is known'
          end

          value
        end

        # NTFS-style containment: case/separator-insensitive, separator boundary required.
        def contained?(path, root)
          path = normalize(path)
          root = normalize(root)
          return false if path.nil? || root.nil?
          return false if path.split('\\').include?('..') || root.split('\\').include?('..')

          path == root || path.start_with?("#{root}\\")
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

        # One script: absent answers REMOVED=false, a folder is refused, a file goes.
        def build_file_removal_script(path)
          quoted = Fog::Hyperv::Utils::PsQuote.quote(validate_contained_path!(path, 'the file cleanup'))

          <<~SCRIPT
            $fogPath = #{quoted}
            if (-not (Test-Path -LiteralPath $fogPath)) {
              'REMOVED=false'
            } elseif ((Get-Item -LiteralPath $fogPath -Force).PSIsContainer) {
              throw ('remove_file removes one file, not a folder: a folder''s contents are a scope decision it will not take')
            } else {
              Remove-Item -LiteralPath $fogPath -Force
              'REMOVED=true'
            }
          SCRIPT
        end

        # One script answering per file; absence answers removed=false, so retry is safe.
        def build_files_removal_script(paths)
          quoted = paths.map do |path|
            Fog::Hyperv::Utils::PsQuote.quote(validate_contained_path!(path, 'the batched file cleanup'))
          end

          <<~SCRIPT
            $fogPaths = @(#{quoted.join(', ')})
            $fogResults = foreach ($p in $fogPaths) {
              $fogRemoved = $false
              $fogError = ''
              if (-not (Test-Path -LiteralPath $p)) {
              } elseif ((Get-Item -LiteralPath $p -Force).PSIsContainer) {
                $fogError = 'remove_files removes files, not folders: a folder''s contents are a scope decision it will not take'
              } else {
                # One locked file answers its own error; it does not abort the
                # batch (ErrorActionPreference is Stop out here).
                try {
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

        def segments(value)
          value.tr('/', '\\').split('\\')
        end

        def normalize(value)
          return nil unless value.is_a?(String)

          value.tr('/', '\\').upcase.sub(/\\+\z/, '')
        end
      end
    end
  end
end
