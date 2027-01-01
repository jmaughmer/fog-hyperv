# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # Live-migrates one machine to a destination host, standalone or as a
    # clustered role. A move changes something: never retried.
    # @return [Hash] { id:, computer_name:, moved: true }
    def move_vm(id:, destination_host:, computer_name: nil, clustered: false, operation_timeout: nil)
      vm_id = id.to_s
      raise ArgumentError, 'move_vm requires a non-empty id' if vm_id.strip.empty?

      host = Fog::Hyperv::Utils::HostInput.valid_host_input?(destination_host) ? destination_host : nil
      raise ArgumentError, "move_vm requires a valid destination_host, got #{destination_host.inspect}" if host.nil?

      quoted_host = Fog::Hyperv::Utils::PsQuote.quote(host)
      script =
        if clustered
          <<~PS
            $fogGroup = @(Get-ClusterGroup -VMId ([guid]'#{Fog::Hyperv::Utils::PsQuote.escape(vm_id)}')) | Select-Object -First 1
            if ($null -eq $fogGroup) { throw 'move_vm found no cluster group for the machine' }
            Move-ClusterVirtualMachineRole -Name $fogGroup.Name -Node #{quoted_host} -ErrorAction Stop
          PS
        else
          <<~PS
            $fogVm = Get-VM -Id '#{Fog::Hyperv::Utils::PsQuote.escape(vm_id)}' -ErrorAction Stop
            Move-VM -VM $fogVm -DestinationHost #{quoted_host} -ErrorAction Stop
          PS
        end
      options = { _target_computer: computer_name, _skip_json: true, _retryable: false }
      options[:_operation_timeout] = operation_timeout unless operation_timeout.nil?
      run_cmd(script, **options)
      { id: vm_id, computer_name: host, moved: true }
    end
  end

  class Mock
    def move_vm(**args)
      requires args, :id, :destination_host
      { id: args[:id], computer_name: args[:destination_host], moved: true }
    end
  end
end
