# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # Creates an SCVMM checkpoint for one machine in ONE shell. Never retried.
    # @return [Hash] the created checkpoint row
    def new_scvmm_vm_checkpoint(id:, name: nil, description: nil, scvmm_id: nil)
      scvmm = Fog::Hyperv::Utils::Scvmm
      parts = ['-VM $fogVM', '-VMMServer $script:FogVmmServer']
      cp_name = name.to_s.strip
      parts << "-Name #{Fog::Hyperv::Utils::PsQuote.quote(cp_name)}" unless cp_name.empty?
      cp_desc = description.to_s.strip
      parts << "-Description #{Fog::Hyperv::Utils::PsQuote.quote(cp_desc)}" unless cp_desc.empty?

      body = <<~PS
        #{scvmm.require_vm_snippet(id: id, scvmm_id: scvmm_id)}
        $fogCp = New-SCVMCheckpoint #{parts.join(' ')}
        $fogFields = @(
          'ID', 'Name', 'Description',
          @{Name='AddedTime';Expression={ if ($null -ne $_.AddedTime) { $_.AddedTime.ToString('o') } else { $null } }}
        )
        $fogOut = $fogCp | Select-Object $fogFields
        Fog-ScvmmJson $fogOut
      PS
      run_scvmm_script(body, retryable: false)
    end
  end

  class Mock
    def new_scvmm_vm_checkpoint(**args)
      requires args, :id
      row = handle_mock_response(_method: 'new_scvmm_vm_checkpoint').first.dup
      row[:name] = args[:name].to_s.strip unless args[:name].to_s.strip.empty?
      row[:description] = args[:description].to_s.strip unless args[:description].to_s.strip.empty?
      row
    end
  end
end
