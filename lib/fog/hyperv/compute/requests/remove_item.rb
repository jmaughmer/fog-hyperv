# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    require 'fog/hyperv/utils/destructive_path'

    # Delete one exact file or folder on the Hyper-V host.
    #
    #   remove_item(path: 'C:\VMs\web1\web1.vhdx', computer_name: 'hv-node2', recurse: true)
    #
    # The path is validated first and sent as -LiteralPath. -Path — what the
    # published gem renders — is wildcard semantics: a machine named web[12] is
    # legal on NTFS, passes every name check this side can run, and reaches
    # Remove-Item as a character class, which then deletes the sibling folders
    # web1 and web2 and leaves web[12] standing. A name that cannot be a
    # literal path is refused here rather than honoured under either render,
    # because the two renders disagree about what the name means and neither
    # answer is safe to pick silently.
    #
    # force: true rides by default (review F8): upstream always sent it, and
    # the -LiteralPath rewrite dropped it without saying so.
    # Without -Force the folder cleanup behind Server#destroy(true) dies on a
    # hidden or read-only item — a read-only parent .vhdx, a file flagged by
    # backup software — AFTER Remove-VM already succeeded. Neither -Force nor
    # the validated literal_path: is a caller dial: the fixed pair rides LAST,
    # where the old ordering let a caller splat literal_path: and re-point the
    # validated path. recurse: stays the caller's (a folder delete without it
    # changes meaning); anything else is dropped, debug-logged, off the wire.
    def remove_item(path:, computer_name: nil, **options)
      literal = Fog::Hyperv::Utils::DestructivePath.validate_destructive_path!(path, __method__)

      recurse = options.delete(:recurse)
      if options.any?
        Fog::Logger.debug "remove_item ignoring caller options #{options.keys.join(', ')}: only " \
                          'recurse: is a caller dial; the path and -Force are this request\'s promise'
      end

      run_cmd 'Remove-Item', _target_computer: computer_name, _skip_json: true,
                             **{ recurse: recurse }.compact, literal_path: literal, force: true
    end
  end
end
