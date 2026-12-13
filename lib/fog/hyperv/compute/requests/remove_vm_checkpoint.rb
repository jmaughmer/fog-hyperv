# frozen_string_literal: true

require 'fog/json'

class Fog::Hyperv::Compute
  class Real
    # The direct checkpoint removal: the machine resolves (a miss raises the
    # cmdlet's own error), the snapshot resolves by Id, and a miss answers the
    # NOT_FOUND verdict with the remover never running. Unretryable: a
    # repeated remove of a gone checkpoint must never re-run.
    # @return [Boolean] true when the checkpoint was removed
    def remove_vm_checkpoint(vm_id:, id:, computer_name: nil)
      [vm_id, id].each do |value|
        next if value.to_s.match?(Fog::Hyperv::Utils::ClusterCapacity::GUID_SHAPE)

        raise ArgumentError, 'remove_vm_checkpoint needs a GUID machine id and a GUID checkpoint id'
      end

      script = <<~PS
        $fogVm = Get-VM -Id '#{Fog::Hyperv::Utils::PsQuote.escape(vm_id.to_s)}' -ErrorAction Stop
        $fogCp = @(Get-VMSnapshot -VM $fogVm | Where-Object { [string]$_.Id -ieq '#{Fog::Hyperv::Utils::PsQuote.escape(id.to_s)}' }) | Select-Object -First 1
        if ($null -eq $fogCp) {
          ConvertTo-Json -Compress -InputObject ([PSCustomObject]@{ removed = $false; error = 'NOT_FOUND' })
        }
        else {
          $null = Remove-VMSnapshot -VM $fogCp
          ConvertTo-Json -Compress -InputObject ([PSCustomObject]@{ removed = $true; error = $null })
        }
      PS
      out = run_cmd(script, _skip_json: true, _retryable: false, _target_computer: computer_name)
      body = out.stdout.to_s.strip
      raise Fog::Hyperv::Errors::ServiceError, 'the checkpoint removal answered nothing' if body.empty?

      reply = begin
        Fog::Hyperv.uncamelize(Fog::JSON.decode(body))
      rescue StandardError
        raise Fog::Hyperv::Errors::ServiceError, 'the checkpoint removal answered no decodable JSON'
      end
      raise Fog::Hyperv::Errors::ServiceError, "the checkpoint #{id} was not found" if reply[:error]

      reply[:removed]
    end
  end

  class Mock
    def remove_vm_checkpoint(**args)
      requires args, :vm_id
      requires args, :id
      row = handle_mock_response(_method: 'remove_vm_checkpoint').first
      raise Fog::Hyperv::Errors::ServiceError, 'the checkpoint was not found' if row[:error]

      row[:removed]
    end
  end
end
