# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def new_vm(computer_name: nil, **options)
      # New-VM's New VHD set makes -NewVHDPath and -NewVHDSizeBytes mutually
      # mandatory: whichever one is present, both must be.
      requires options, :new_vhd_path, :new_vhd_size_bytes \
        if options[:new_vhd_path] || options[:new_vhd_size_bytes]

      # A retried New-VM runs the create twice; a VM the host already made is
      # a host-side error the caller must see, not a second attempt.
      run_cmd 'New-VM', _target_computer: computer_name, _retryable: false, **options
    end
  end
end
