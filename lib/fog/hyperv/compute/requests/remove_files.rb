# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    require 'fog/hyperv/utils/contained_path'

    # Delete many files in one round trip; answers a per-file array of { path:, removed:, error: }.
    # Every { path:, root: } pair is validated before any traffic; one bad entry refuses the call.
    #   remove_files(targets: [{ path: 'C:\store\full-host.iso', root: 'C:\ClusterStorage\Volume1' }],
    #                computer_name: 'node2')
    def remove_files(targets:, computer_name: nil, **_options)
      return [] if targets.nil? || targets.empty?

      paths = []
      roots = []
      targets.each do |target|
        anchor = Fog::Hyperv::Utils::ContainedPath.validate_root!(target[:root], __method__)
        contained = Fog::Hyperv::Utils::ContainedPath.validate_contained_path!(target[:path], __method__,
                                                                               allow_root: true)
        Fog::Hyperv::Utils::ContainedPath.validate_contained!(contained, anchor, __method__)
        paths << contained
        roots << anchor
      end

      out = run_cmd(Fog::Hyperv::Utils::ContainedPath.build_files_removal_script(paths, roots: roots),
                    _skip_json: true, _target_computer: computer_name)

      # A one-element pipeline result arrives as a bare object, not a one-element array.
      uninterpretable = Fog::Hyperv::Errors::RemovalVerdictUninterpretable
      rows = Fog::Hyperv.wrap_rows(
        Fog::Hyperv.decode_json_body!(out.stdout, 'the batched removal', error_class: uninterpretable)
      )
      unless rows.any? && rows.all?(Hash)
        raise uninterpretable, 'the batched removal did not answer { path, removed, error } objects, ' \
                               'so which file met which fate is unknown'
      end

      rows.map do |row|
        { path: row[:path], removed: row[:removed] == true, error: row[:error].to_s }
      end
    end
  end
end
