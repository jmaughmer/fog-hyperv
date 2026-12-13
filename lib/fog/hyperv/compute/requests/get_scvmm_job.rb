# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The job read behind the Dynflow poll: Get-SCJob by id answers the
    # create's job row — status, progress, error details. A non-GUID id is
    # refused in Ruby before the shell; a miss raises NotFound. The error
    # details ride the measured ErrorInfo shape with the ErrorCodeString /
    # CSMMessageString fallbacks — absent or throwing fields answer null.
    # @param id [String] the SCVMM job GUID
    # @return [Hash] the job row
    def get_scvmm_job(id:)
      scvmm = Fog::Hyperv::Utils::Scvmm
      unless id.to_s.match?(Fog::Hyperv::Utils::ClusterCapacity::GUID_SHAPE)
        raise Fog::Errors::NotFound, "no virtual machine job matches #{id}"
      end

      quoted = Fog::Hyperv::Utils::PsQuote.quote(id.to_s)
      job = run_scvmm_script(scvmm_job_body(scvmm, quoted, id), retryable: true)[:job]
      scvmm_cap_job_strings(job) if job.is_a?(Hash)
      job
    end

    private

    # The body: the indexed job read, then the error-detail extraction — the
    # measured ErrorInfo shape first, the flat fallbacks second, each field in
    # its own try/catch. The status rides the enum NAME (enums serialize as ints).
    def scvmm_job_body(scvmm, quoted, id)
      <<~PS
        $fogJob = @(Get-SCJob -Id #{quoted} -VMMServer $script:FogVmmServer -ErrorAction SilentlyContinue) | Select-Object -First 1
        if ($null -eq $fogJob) {
          #{scvmm.not_found_sentinel('job', id)}
          return
        }
        $fogErrCode = $null
        $fogErrMessage = $null
        $fogRecAction = $null
        $fogProgress = $null
        try {
          if ($null -ne $fogJob.ErrorInfo) {
            $fogErrCode = $fogJob.ErrorInfo.Code
            $fogErrMessage = $fogJob.ErrorInfo.Problem
            $fogRecAction = $fogJob.ErrorInfo.RecommendedAction
          }
        } catch { }
        if ([string]::IsNullOrEmpty([string]$fogErrCode)) {
          try { $fogErrCode = $fogJob.ErrorCodeString } catch { }
        }
        if ([string]::IsNullOrEmpty([string]$fogErrMessage)) {
          try { $fogErrMessage = $fogJob.CSMMessageString } catch { }
        }
        try { $fogProgress = $fogJob.Progress } catch { }
        if ($null -eq $fogProgress) {
          try { $fogProgress = $fogJob.ProgressValue } catch { }
        }
        $fogFields = @(
          'Id', 'Name',
          @{Name='Status';Expression={ "$($_.Status)" }},
          @{Name='Progress';Expression={ if ($null -ne $fogProgress) { "$fogProgress" } else { $null } }},
          @{Name='ErrorCode';Expression={ if ($null -ne $fogErrCode -and "$fogErrCode" -ne '') { "$fogErrCode" } else { $null } }},
          @{Name='ErrorMessage';Expression={ if ($null -ne $fogErrMessage -and "$fogErrMessage" -ne '') { "$fogErrMessage" } else { $null } }},
          @{Name='RecommendedAction';Expression={ if ($null -ne $fogRecAction -and "$fogRecAction" -ne '') { "$fogRecAction" } else { $null } }}
        )
        $fogOut = [PSCustomObject]@{ job = $fogJob | Select-Object $fogFields }
        Fog-ScvmmJson $fogOut
      PS
    end

    # The 500-char cap: a job's failure text can run long; the row stays bounded.
    def scvmm_cap_job_strings(job)
      %i[error_code error_message recommended_action].each do |key|
        value = job[key].to_s
        job[key] = value[0, 500] if value.length > 500
      end
      job
    end
  end

  class Mock
    def get_scvmm_job(**args)
      requires args, :id

      handle_mock_response(_method: 'get_scvmm_job')
    end
  end
end
