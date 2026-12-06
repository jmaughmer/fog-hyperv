# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def new_vhd(path:, size_bytes: nil, computer_name: nil, **options)
      # A retried New-VHD collides with the disk the first attempt may have
      # made: no retry.
      run_cmd 'New-VHD', _target_computer: computer_name, path: path, size_bytes: size_bytes,
                         _retryable: false, **options
    end
  end
end
