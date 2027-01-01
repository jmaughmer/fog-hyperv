# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # Live-migrates one SCVMM machine to a destination host, optionally into a
    # path. The lookup is the shared either-id resolution; a move is never retried.
    # @return [Hash] { id:, computer_name:, moved: true, job_id: [String,nil] }
    # rubocop:disable Metrics/ParameterLists
    def move_scvmm_vm(id:, destination_host:, path: nil, scvmm_id: nil, operation_timeout: nil, asynchronous: false)
      # rubocop:enable Metrics/ParameterLists
      vm_id = id.to_s
      raise ArgumentError, 'move_scvmm_vm requires a non-empty id' if vm_id.strip.empty?

      unless Fog::Hyperv::Utils::HostInput.valid_host_input?(destination_host)
        raise ArgumentError, "move_scvmm_vm requires a valid destination_host, got #{destination_host.inspect}"
      end

      location = path&.to_s
      if location && (location.include?('..') || location.include?('/') || location.match?(/\p{Cntrl}/))
        raise ArgumentError, "move_scvmm_vm refuses path #{location.inspect}: no '..', '/', or control characters"
      end

      scvmm = Fog::Hyperv::Utils::Scvmm
      quoted_host = Fog::Hyperv::Utils::PsQuote.quote(destination_host)
      parts = ['-VM $fogVM', '-VMHost $fogHost']
      parts << "-Path #{Fog::Hyperv::Utils::PsQuote.quote(location)}" unless location.nil?
      parts += ['-RunAsynchronously', "-JobVariable 'fogJob'"] if asynchronous

      answer = 'id = [string]$fogVM.VMId; computer_name = [string]$fogHost.Name; moved = $true'
      answer += '; job_id = [string]$fogJob.ID' if asynchronous

      body = <<~PS
        #{scvmm.require_vm_snippet(id: vm_id, scvmm_id: scvmm_id)}
        $fogHost = Get-SCVMHost -VMMServer $script:FogVmmServer -ComputerName #{quoted_host} -ErrorAction Stop
        if ($null -eq $fogHost) { throw 'move_scvmm_vm found no host named the destination' }
        Move-SCVirtualMachine #{parts.join(' ')} -ErrorAction Stop
        $fogOut = [PSCustomObject]@{ #{answer} }
        Fog-ScvmmJson $fogOut
      PS
      options = { retryable: false }
      if !operation_timeout.nil? && method(:run_scvmm_script).parameters.any? { |type, name| type == :key && name == :operation_timeout }
        options[:operation_timeout] = operation_timeout
      end
      run_scvmm_script(body, **options)
    end
  end

  class Mock
    def move_scvmm_vm(**args)
      requires args, :id, :destination_host
      { id: args[:id], computer_name: args[:destination_host], moved: true }
    end
  end
end
