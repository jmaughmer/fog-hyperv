# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def get_vm_firmware(vm_id:, computer_name: nil, **options)
      run_cmdlist(
        [
          ['$VM = Get-VM', { id: vm_id }],
          ['$VM | Get-VMFirmware', options]
        ],
        target_computer: computer_name
      )
    end
  end

  class Mock
    # Real requires vm_id and answers one firmware row per VM; the mock
    # filters on the same key (the fixture rows carry VMId) instead of a
    # vm_name the models never send.
    def get_vm_firmware(**args)
      requires args, :vm_id

      handle_mock_response(_method: 'get_vm_firmware', **args).find { |b| b[:vm_id].to_s.casecmp(args[:vm_id].to_s).zero? }
    end
  end
end
