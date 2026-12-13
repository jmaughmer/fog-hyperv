# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The job read behind the Dynflow poll: Get-SCJob by id answers the
    # create's job row — status included — so the plugin's ScvmmJobWait can
    # reconcile scvmm_id → VMId without a second compound. The id is a GUID
    # on the wire (Nullable[Guid], measured), so a non-GUID id is refused in
    # Ruby before the shell — the miss sentinel stays a miss, not a binder
    # error. A miss raises Fog::Errors::NotFound through the sentinel.
    # The Status rides the enum NAME — SCVMM serializes enums as integers.
    # @param id [String] the SCVMM job GUID
    # @return [Hash] the job row
    def get_scvmm_job(id:)
      scvmm = Fog::Hyperv::Utils::Scvmm
      unless id.to_s.match?(Fog::Hyperv::Utils::ClusterCapacity::GUID_SHAPE)
        raise Fog::Errors::NotFound, "no virtual machine job matches #{id}"
      end

      quoted = Fog::Hyperv::Utils::PsQuote.quote(id.to_s)
      body = <<~PS
        $fogJob = @(Get-SCJob -Id #{quoted} -VMMServer $script:FogVmmServer -ErrorAction SilentlyContinue) | Select-Object -First 1
        if ($null -eq $fogJob) {
          #{scvmm.not_found_sentinel('job', id)}
          return
        }
        $fogOut = [PSCustomObject]@{ job = $fogJob | Select-Object Id, Name, @{Name='Status';Expression={ "$($_.Status)" }} }
        Fog-ScvmmJson $fogOut
      PS
      run_scvmm_script(body, retryable: true)[:job]
    end
  end

  class Mock
    def get_scvmm_job(**args)
      requires args, :id

      handle_mock_response(_method: 'get_scvmm_job')
    end
  end
end
