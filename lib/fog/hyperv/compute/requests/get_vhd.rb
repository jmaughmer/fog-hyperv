# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def get_vhd(computer_name: nil, **options)
      disk_identifier = options.delete :disk_identifier
      if disk_identifier
        # Get-VHD has no -DiskIdentifier parameter set (and no parameterless
        # set either): a GUID lookup rides -VMId and filters client-side, or
        # refuses when no VM was named. The identifier is never a parameter,
        # and the collection's nil path placeholder is not one either.
        vm_id = options.delete :vm_id
        options.delete :path
        if vm_id.nil? || vm_id.to_s.empty?
          raise ArgumentError,
                'a disk_identifier lookup needs vm_id: Get-VHD has no parameterless set to search'
        end

        rows = [run_cmd('Get-VHD', _target_computer: computer_name, vm_id: vm_id, **options)].flatten
        rows.find { |row| row[:disk_identifier].to_s.casecmp(disk_identifier).zero? }
      else
        requires_one options, :path, :disk_number unless options[:vm_id]
        options.delete :vm_id if options[:path] || options[:disk_number]

        run_cmd 'Get-VHD', _target_computer: computer_name, **options
      end
    end
  end

  class Mock
    def get_vhd(**args)
      requires_one args, :vm_id, :path, :disk_number
      data = handle_mock_response(_method: 'get_vhd', **args)

      # Real gives path/disk_number precedence over vm_id (a named location
      # drops the vm), so the mock prioritizes them the same way.
      if args[:path]
        data = data.find { |d| d[:path].to_s.casecmp(args[:path].to_s).zero? }
      elsif args[:disk_number]
        Fog::Mock.not_implemented
      elsif args[:vm_id]
        data = case args[:vm_id].to_s.downcase
               when '20ff7fe3-fd54-425c-aa97-fbf3c2e7a868'
                 data[1..]
               when '416e49fd-28dd-413c-9743-aa9e69e4807d'
                 data[0]
               end
      end

      # A disk_identifier filter never falls through to the whole fixture —
      # the lookup either resolves to its disk or answers nothing.
      data = [data].flatten.find { |d| d[:disk_identifier].to_s.casecmp(args[:disk_identifier]).zero? } if args[:disk_identifier]

      data
    end
  end
end
