# frozen_string_literal: true

module Fog
  module Hyperv
    module Utils
      # The checks every path handed to a destructive cmdlet has to pass
      # before it goes on the wire: one exact location, named before the
      # traffic, or nothing deletes.
      #
      # Why it is strict: Remove-Item's -Path is wildcard semantics, measured
      # — the characters * and ? reach the host as patterns and widen one
      # requested delete into a set. The fixed render here is -LiteralPath,
      # which binds no wildcard at all: a bracketed name like web[12] is a
      # legal NTFS name that arrives exactly as written (the old refusal of
      # brackets protected the -Path render, not the file), while * and ?
      # were never file characters to begin with and stay refused. The rest
      # of the refusals all guard the same scope question: a relative path or
      # a .. segment resolves against wherever the REMOTE shell stands, a
      # drive or cluster-shared-volume root recursively holds every machine
      # on the volume rather than the one being deleted, and a UNC path names
      # another machine's share unless the caller opts in saying otherwise.
      module DestructivePath
        module_function

        # The characters -Path expands and -LiteralPath cannot honour as
        # written. NTFS forbids * and ? in names outright, so a path carrying
        # one was never a file to begin with. Brackets are NOT refused: NTFS
        # permits them, the realistic shape is a legal machine name like
        # web[12], and this module's only render is -LiteralPath — under it
        # the brackets bind as the two characters they are. (The earlier
        # refusal protected the old -Path render; refusing to delete a legal
        # NTFS name protected nobody.)
        WILDCARD_CHARS = /[*?]/

        # One NUL and the control characters a name can never legally carry:
        # a newline or BEL inside a path is a payload, not a filename.
        CONTROL_CHARS = /[\u0000-\u001f]/

        # An absolute local drive path — the only shape a destructive delete
        # on the host may take. Relative paths resolve against whatever the
        # remote shell's working directory happens to be, and a UNC share
        # names somebody else's machine: both are refused below, the second
        # only while the caller has not opted in.
        DRIVE_ABSOLUTE = /\A[A-Za-z]:\\/
        SPLIT_SEPARATORS = %r{[/\\]+}

        DRIVE_ROOT = %r{\A[A-Za-z]:(?:[\\/][\\/]*)?\z}
        CSV_ROOT = %r{\A[A-Za-z]:\\(?:ClusterStorage|.*\\ClusterStorage)(?:\\Volume[^\\]+)?[\\/]*\z}i

        # One path naming one exact location on a local drive, returned as
        # given. What is refused here, before any traffic and naming the
        # request that asked: a non-string, a list (the "#{path}.*" sibling
        # glob destroy used to send), a blank, a wildcard or control
        # character, a relative path, any .. segment (it resolves wherever
        # the REMOTE shell stands, not where the caller meant), a drive or
        # cluster-shared-volume root (deleting one recursively empties every
        # machine's home, not one machine's), and a UNC path unless the
        # caller says so.
        #
        # @param allow_unc [Boolean] opt in to a \\server\share path; the
        #   caller then owns the claim that the share is this deployment's
        #   storage and not an arbitrary host's export.

        # One path naming one location, returned as given. Anything else —
        # blank, a list (the "#{path}.*" sibling glob destroy used to send), a
        # non-string, or a name carrying * ? [ ] — is refused here, before any
        # traffic, naming the request that asked.
        # @param root [Boolean] the value is a containment ANCHOR, not the
        #   scope of a recursing delete: a root argument names the widest
        #   location it may contain, and C:\ is a perfectly good answer to
        #   that question. The root refusal below guards the delete SCOPE.
        def validate_destructive_path!(value, request, allow_unc: false, root: false)
          refuse_no_path!(value, request)
          refuse_wildcards!(value, request)
          refuse_control_characters!(value, request)
          unc = unc_path?(value)
          refuse_foreign_location!(value, request, unc: unc, allow_unc: allow_unc)
          refuse_parent_walk!(value, request)
          refuse_root_scope!(value, request) if !root && !unc
          value
        end

        # A non-string (the old [path, "#{path}.*"] list above all), blank, or
        # whitespace: nothing was named, so nothing may be deleted.
        # Two leading separators: a UNC path names a share on another machine.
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

        # A UNC path names another machine's share; a relative one resolves
        # wherever the REMOTE shell stands. Both are wrong answers unless the
        # caller has said the share is this deployment's storage.
        def refuse_foreign_location!(value, request, unc:, allow_unc:)
          if unc
            return if allow_unc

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
          return unless value.match?(DRIVE_ROOT) || value.match?(CSV_ROOT)

          raise Fog::Hyperv::Errors::InvalidDestructivePath,
                "#{request} refuses #{value.inspect}: a drive root or cluster-shared-volume root " \
                'holds every machine on that volume, not the one being deleted'
        end
      end
    end
  end
end
