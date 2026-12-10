# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The job read behind the Dynflow poll: Get-SCJob by id answers the
    # create's job row — status included — so the plugin's ScvmmJobWait can
    # reconcile scvmm_id → VMId without a second compound. A miss raises
    # Fog::Errors::NotFound through the sentinel.
    # The Status rides the enum NAME — SCVMM serializes enums as integers.
    # @param id [String] the SCVMM job GUID
    # @return [Hash] the job row
    def get_scvmm_job(id:)
      scvmm = Fog::Hyperv::Utils::Scvmm
      quoted = Fog::Hyperv::Utils::PsQuote.quote(id.to_s)
      body = <<~PS
        $fogJob = @(Get-SCJob -Id #{quoted} -VMMServer $script:FogVmmServer) | Select-Object -First 1
        if ($null -eq $fogJob) {
          Fog-ScvmmSentinel '#{scvmm::NOT_FOUND}' "no job matches #{quoted}"
          return
        }
        $fogOut = [PSCustomObject]@{ job = $fogJob | Select-Object Id, Name, @{Name='Status';Expression={ "$($_.Status)" }} }
        Fog-ScvmmJson $fogOut
      PS
      run_scvmm_script(body)[:job]
    end
  end

  class Mock
    def get_scvmm_job(**_args)
      handle_mock_response(_method: 'get_scvmm_job')
    end
  end
end
