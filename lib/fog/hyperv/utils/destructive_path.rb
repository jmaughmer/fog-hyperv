# frozen_string_literal: true

module Fog
  module Hyperv
    module Utils
      # The checks every path handed to a destructive cmdlet passes before it goes
      # on the wire: one exact absolute local-drive location, or nothing deletes.
      # The render is always -LiteralPath, so * and ? stay refused while a bracketed
      # name arrives exactly as written. The rest guard scope: relative paths and
      # .. resolve where the remote shell stands; roots and UNC hold too much.
      module DestructivePath
        module_function

        WILDCARD_CHARS = /[*?]/
        CONTROL_CHARS = /[\u0000-\u001f]/
        DRIVE_ABSOLUTE = /\A[A-Za-z]:\\/
        SPLIT_SEPARATORS = %r{[/\\]+}

        DRIVE_ROOT = %r{\A[A-Za-z]:(?:[\\/][\\/]*)?\z}
        CSV_ROOT = %r{\A[A-Za-z]:\\(?:ClusterStorage|.*\\ClusterStorage)(?:\\Volume[^\\]+)?[\\/]*\z}i
        UNC_ROOT = /\A\\\\[^\\]+(?:\\[^\\]+)?\\*\z/

        # WinRM cannot pass the login on to a file server, and Test-Path answers for a share
        # it cannot open as if the file were gone. The arm goes in front of the if that tests
        # $fogTarget; a local path needs none.
        def unreachable_share_arm(path)
          return '' unless unc_path?(path)

          <<~'PS'.chomp
            if (-not (Test-Path -LiteralPath ([System.IO.Path]::GetDirectoryName($fogTarget)) -ErrorAction SilentlyContinue)) {
              $fogKept = $true; Write-Output ('KEPT-UNREACHABLE ' + $fogTarget)
            }
            else
          PS
        end

        # One exact location on a local drive, returned as given. Refused: a
        # non-string or list, a blank, a wildcard or control character, a relative
        # path, a .. segment, a root, or UNC unless allow_unc. root: true exempts
        # the delete-scope root refusal (a containment anchor is not a delete).
        def validate_destructive_path!(value, request, allow_unc: false, root: false)
          refuse_no_path!(value, request)
          refuse_wildcards!(value, request)
          refuse_control_characters!(value, request)
          refuse_forward_slashes!(value, request)
          unc = unc_path?(value)
          refuse_foreign_location!(value, request, unc: unc, allow_unc: allow_unc)
          refuse_parent_walk!(value, request)
          # A share root is a delete scope too: allow_unc admits the share, not
          # the emptiness of everything under it.
          refuse_root_scope!(value, request) unless root
          value
        end

        def unc_path?(value)
          value.start_with?('//', '\\\\')
        end

        def refuse_no_path!(value, request)
          unless value.is_a?(String)
            raise Fog::Hyperv::Errors::InvalidDestructivePath,
                  "#{request} takes one path as a string and got #{value.class}; a list of paths is a " \
                  'deletion scope this method will not take responsibility for'
          end

          return unless value.strip.empty?

          raise Fog::Hyperv::Errors::InvalidDestructivePath,
                "#{request} refuses an empty path: nothing was named, so nothing may be deleted"
        end

        def refuse_wildcards!(value, request)
          return unless value.match?(WILDCARD_CHARS)

          raise Fog::Hyperv::Errors::InvalidDestructivePath,
                "#{request} refuses a path containing the wildcard characters * or ?: -LiteralPath " \
                'binds them as no file at all while -Path expanded them into a set — ask for one ' \
                'exact location instead'
        end

        def refuse_control_characters!(value, request)
          return unless value.match?(CONTROL_CHARS)

          raise Fog::Hyperv::Errors::InvalidDestructivePath,
                "#{request} refuses a path carrying control characters: a name like that names no " \
                'file a human meant and is the classic shape of a value that was never a path'
        end

        # A mixed-separator path is a value that was never a path for this host:
        # the delete's comparisons would not see a forward slash at all.
        def refuse_forward_slashes!(value, request)
          return unless value.include?('/')

          raise Fog::Hyperv::Errors::InvalidDestructivePath,
                "#{request} refuses the forward slash in #{value.inspect}: a Windows path names one " \
                'exact location with backslashes — name the location the way the host does'
        end

        def refuse_foreign_location!(value, request, unc:, allow_unc:)
          if unc
            # \\.\ is the device prefix of Windows, not a share.
            return if allow_unc && !value.start_with?('\\\\.\\')

            raise Fog::Hyperv::Errors::InvalidDestructivePath,
                  "#{request} refuses the UNC path #{value.inspect}: a share on another machine is " \
                  'not this host\'s storage to empty — pass allow_unc: true if it is'
          end
          return if value.match?(DRIVE_ABSOLUTE)

          raise Fog::Hyperv::Errors::InvalidDestructivePath,
                "#{request} refuses #{value.inspect}: a destructive delete names one absolute " \
                'location on a local drive (C:\...); a relative path resolves against the remote ' \
                'shell\'s working directory, which is nobody\'s promise'
        end

        def refuse_parent_walk!(value, request)
          return unless value.split(SPLIT_SEPARATORS).include?('..')

          raise Fog::Hyperv::Errors::InvalidDestructivePath,
                "#{request} refuses the .. segment in #{value.inspect}: the parent directory it " \
                'names exists only after remote resolution, and a delete must name its target ' \
                'before the wire, not after'
        end

        def refuse_root_scope!(value, request)
          root = value.match?(DRIVE_ROOT) || value.match?(CSV_ROOT) || (unc_path?(value) && value.match?(UNC_ROOT))
          return unless root

          raise Fog::Hyperv::Errors::InvalidDestructivePath,
                "#{request} refuses #{value.inspect}: a drive root, cluster-shared-volume root, or " \
                'share root holds everything under it, not the one being deleted'
        end
      end
    end
  end
end
