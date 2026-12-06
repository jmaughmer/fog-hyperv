# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def get_vm_network_adapter(computer_name: nil, **options)
      requires_one options, :vm_id, :all, :management_os

      id = options.delete :id
      management_os = options.delete :management_os
      vm_id = options.delete :vm_id

      # Management routes first: a real management adapter carries the
      # all-zero VMId truthy, so branching on vm_id alone dials Get-VM with it.
      if management_os || vm_id.to_s.downcase == Fog::Hyperv::MANAGEMENT_OS_VM_ID
        run_cmd 'Get-VMNetworkAdapter', _by_id: id, _target_computer: computer_name, management_os: true, **options
      elsif vm_id
        options.delete :all
        run_cmdlist(
          [
            ['$VM = Get-VM', { id: vm_id }],
            ['$VM | Get-VMNetworkAdapter', { _by_id: id, **options }]
          ],
          target_computer: computer_name
        )
      else
        run_cmd 'Get-VMNetworkAdapter', _by_id: id, _target_computer: computer_name, **options
      end
    end
  end

  class Mock
    # Real filters on vm_id (requires_one :vm_id, :all, :management_os) and a
    # VM's adapters are ALL of them — a multi-NIC machine answers an array,
    # so unfiltered reads select rather than truncate to the first.
    def get_vm_network_adapter(**args)
      requires_one args, :vm_id, :all, :management_os

      data = handle_mock_response(**args)
      return data if args[:all]

      if args[:management_os]
        data.find { |i| i[:is_management_os] }
      elsif args[:vm_id]
        wanted = args[:id] || args[:_by_id]
        rows = data.select do |i|
          next false unless i[:vm_id].to_s.casecmp(args[:vm_id].to_s).zero?

          wanted.nil? || i[:id].to_s.casecmp(wanted.to_s).zero?
        end
        # The host pipeline answers nil, one bare row, or every row — the mock
        # mirrors all three shapes, and an unfiltered read never truncates a
        # multi-NIC machine to its first adapter.
        return nil if rows.empty?
        return rows.first if rows.size == 1

        rows
      end
    end
  end
end
