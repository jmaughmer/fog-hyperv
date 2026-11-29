# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    require 'fog/hyperv/utils/contained_path'

    # Delete many files that each live inside a directory the caller names,
    # and answer per file whether there was anything to delete.
    #
    #   remove_files(targets: [
    #     { path: 'C:\ClusterStorage\Volume1\foreman-bootdisk\6\1c51c4ee\full-host.iso',
    #       root: 'C:\ClusterStorage\Volume1' },
    #   ], computer_name: 'hv-node2')
    #
    # This is remove_file's contract lifted to a batch, because a caller that
    # sweeps a store (the janitor over every machine's ISO) would otherwise pay
    # one round trip per file and stop at the first already-gone path:
    #
    # One call, one script: every path is quoted into one array and one loop
    # answers per file, so the sweep is a single round trip whose verdict is a
    # per-file array of { path:, removed:, error: } hashes — removed=true
    # deleted something, removed=false with a blank error found nothing to
    # delete, and a non-blank error (a folder, which is refused per file rather
    # than deleted) names what stopped that one file without losing the others.
    #
    # Two, unchanged from remove_file: the scope is explicit per entry, and
    # EVERY { path:, root: } pair is validated — path contained, root absolute,
    # pair contained — BEFORE any traffic, so one bad entry in a list of a
    # hundred refuses the whole call without touching the host.
    #
    # No Mock of its own, like remove_file: the fork's mutating requests are
    # exercised against a recording client, not against Fog.mock!.
    def remove_files(targets:, computer_name: nil, **_options)
      return [] if targets.nil? || targets.empty?

      # Validate every pair first: a refusal then costs nothing, whereas a
      # script that died on entry seven would leave entries one to six already
      # deleted and the caller unable to tell what ran.
      paths = targets.map do |target|
        contained = Fog::Hyperv::Utils::ContainedPath.validate_contained_path!(target[:path], __method__)
        anchor = Fog::Hyperv::Utils::ContainedPath.validate_root!(target[:root], __method__)
        Fog::Hyperv::Utils::ContainedPath.validate_contained!(contained, anchor, __method__)
        contained
      end

      out = run_cmd(Fog::Hyperv::Utils::ContainedPath.build_files_removal_script(paths),
                    _skip_json: true, _target_computer: computer_name)

      # A body this contract does not describe — unparseable, a stray scalar, a
      # warning that reached stdout — is refused rather than guessed at, same
      # as remove_file refuses an unreadable verdict. PowerShell collapses a
      # one-element pipeline result to a bare object, so one row can arrive as
      # a hash rather than a one-element array.
      rows =
        begin
          Fog::Hyperv.uncamelize(Fog::JSON.decode(out.stdout.to_s))
        rescue StandardError
          nil
        end
      rows = rows.is_a?(Hash) ? [rows] : Array(rows)
      unless rows.is_a?(Array) && rows.any? && rows.all?(Hash)
        raise Fog::Hyperv::Errors::RemovalVerdictUninterpretable,
              "the batched removal printed #{out.stdout.to_s.inspect}; it prints one JSON array of " \
              '{ path, removed, error } objects, so which file met which fate is unknown'
      end

      rows.map do |row|
        { path: row[:path], removed: row[:removed] == true, error: row[:error].to_s }
      end
    end
  end
end
