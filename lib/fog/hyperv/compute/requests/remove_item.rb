# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    require 'fog/hyperv/utils/destructive_path'

    # Delete one exact file or folder via -LiteralPath, so names like web[12] are not
    # read as wildcards. recurse: is the only caller dial; -Force and the validated
    # path ride last, fixed.
    #   remove_item(path: 'C:\VMs\web1\web1.vhdx', computer_name: 'node2', recurse: true)
    def remove_item(path:, computer_name: nil, **options)
      literal = Fog::Hyperv::Utils::DestructivePath.validate_destructive_path!(path, __method__)

      recurse = options.delete(:recurse)
      if options.any?
        Fog::Logger.debug "remove_item ignoring caller options #{options.keys.join(', ')}: only " \
                          'recurse: is a caller dial; the path and -Force are this request\'s promise'
      end

      run_cmd 'Remove-Item', _target_computer: computer_name, _skip_json: true, _retryable: false,
                             **{ recurse: recurse }.compact, literal_path: literal, force: true
    end
  end
end
