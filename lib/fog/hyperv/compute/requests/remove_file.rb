# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    require 'fog/hyperv/utils/contained_path'

    # Delete one file inside a caller-named root; returns true if deleted, false if absent.
    # root and path are validated before any traffic; a folder is refused, not deleted.
    #
    #   remove_file(path: 'C:\ClusterStorage\Volume1\foreman-bootdisk\6\1c51c4ee\full-host.iso',
    #               root: 'C:\ClusterStorage\Volume1', computer_name: 'node2')
    def remove_file(path:, root:, computer_name: nil, **_options)
      contained = Fog::Hyperv::Utils::ContainedPath.validate_contained_path!(path, __method__)
      anchor = Fog::Hyperv::Utils::ContainedPath.validate_root!(root, __method__)
      Fog::Hyperv::Utils::ContainedPath.validate_contained!(contained, anchor, __method__)

      out = run_cmd(Fog::Hyperv::Utils::ContainedPath.build_file_removal_script(contained),
                    _skip_json: true, _target_computer: computer_name)

      case out.stdout.to_s.strip
      when 'REMOVED=true' then true
      when 'REMOVED=false' then false
      else
        raise Fog::Hyperv::Errors::RemovalVerdictUninterpretable,
              "the file removal printed #{out.stdout.to_s.inspect}; it prints REMOVED=true or " \
              'REMOVED=false and nothing else, so whether anything was deleted is unknown'
      end
    end
  end
end
