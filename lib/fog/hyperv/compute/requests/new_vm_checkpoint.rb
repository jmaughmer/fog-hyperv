# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # Creates a checkpoint for one machine in ONE shell. Never retried.
    # @return [Hash] the created checkpoint row
    def new_vm_checkpoint(vm_id:, name: nil, computer_name: nil)
      vm_id = vm_id.to_s
      raise ArgumentError, 'vm_id must be a GUID' unless vm_id.match?(Fog::Hyperv::GUID_SHAPE)

      cp_name = name.to_s.strip
      name_arg = cp_name.empty? ? '' : " -SnapshotName #{Fog::Hyperv::Utils::PsQuote.quote(cp_name)}"
      script = <<~PS
        $fogVm = Get-VM -Id '#{Fog::Hyperv::Utils::PsQuote.escape(vm_id)}' -ErrorAction Stop
        $fogCp = Checkpoint-VM -VM $fogVm#{name_arg} -Passthru -ErrorAction Stop
        $fogFields = @(
          'Id', 'Name', 'ParentSnapshotId',
          @{Name='CreationTime';Expression={ if ($null -ne $_.CreationTime) { $_.CreationTime.ToString('o') } else { $null } }}
        )
        ConvertTo-Json -Compress -Depth 3 -InputObject ($fogCp | Select-Object $fogFields)
      PS
      out = run_cmd(script, _skip_json: true, _retryable: false, _target_computer: computer_name)
      Fog::Hyperv.decode_json_body!(out.stdout, 'the checkpoint creation')
    end
  end

  class Mock
    def new_vm_checkpoint(**args)
      requires args, :vm_id
      row = handle_mock_response(_method: 'new_vm_checkpoint').first.dup
      row[:name] = args[:name].to_s.strip unless args[:name].to_s.strip.empty?
      row
    end
  end
end
