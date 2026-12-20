# frozen_string_literal: true

require 'fog/json'

class Fog::Hyperv::Compute
  class Real
    # The direct checkpoint list: one machine's snapshots in ONE shell. The
    # timestamp projects as an ISO string — the legacy /Date(ms)/ JSON form
    # decodes as a raw string in this gem.
    # @return [Array<Hash>] the checkpoint rows
    def get_vm_checkpoints(vm_id:, computer_name: nil)
      vm_id = vm_id.to_s
      raise ArgumentError, 'vm_id must be a GUID' unless vm_id.match?(Fog::Hyperv::Utils::ClusterCapacity::GUID_SHAPE)

      script = <<~PS
        $fogFields = @(
          'Id', 'Name', 'ParentSnapshotId',
          @{Name='CreationTime';Expression={ if ($null -ne $_.CreationTime) { $_.CreationTime.ToString('o') } else { $null } }}
        )
        ConvertTo-Json -Compress -Depth 3 -InputObject @(Get-VMSnapshot -VM (Get-VM -Id '#{Fog::Hyperv::Utils::PsQuote.escape(vm_id)}') | Select-Object $fogFields)
      PS
      out = run_cmd(script, _skip_json: true, _target_computer: computer_name)
      Fog::Hyperv.wrap_rows(Fog::Hyperv.decode_json_body!(out.stdout, 'the checkpoint read'))
    end
  end

  class Mock
    def get_vm_checkpoints(**args)
      requires args, :vm_id
      Fog::Hyperv.wrap_rows(handle_mock_response(_method: 'get_vm_checkpoints'))
    end
  end
end
