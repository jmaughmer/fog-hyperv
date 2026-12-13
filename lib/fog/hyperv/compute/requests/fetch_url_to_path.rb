# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    require 'uri'
    require 'fog/hyperv/utils/contained_path'
    require 'fog/hyperv/utils/file_pull'

    # Pull a URL onto the host over HTTP into one literal path, verify it, then
    # Move-Item the .part onto that name: response headers first (200, or 206 on a
    # resume), the streamed sha256, the size on disk. A dead socket or early body end
    # resumes with Range under a deadline; checks ride WinRM, not the URL. No Mock:
    # the answer is a marker the script prints, not a drive shape a fixture carries.
    # The WS-Man operation timeout stays bounded — raising it above the receive
    # timeout kills a WAN pull mid-transfer; the heartbeat + deadline govern duration.
    def fetch_url_to_path(url:, path:, sha256:, size:, computer_name: nil, # rubocop:disable Metrics/ParameterLists
                          pull_timeout_seconds: nil, ca_thumbprint: nil)
      uri =
        begin
          URI.parse(url.to_s)
        rescue URI::InvalidURIError
          nil
        end
      unless uri.is_a?(URI::HTTP) && !uri.host.to_s.empty? && !url.to_s.match?(/[\s\x00-\x1f]/)
        raise ArgumentError, "url must be an http(s) URL the host can reach; got #{url.inspect}"
      end

      dest = Fog::Hyperv::Utils::ContainedPath.validate_contained_path!(path, __method__)

      raise ArgumentError, "sha256 must be 64 hex digits; got #{sha256.inspect}" unless sha256.to_s.match?(/\A[0-9a-fA-F]{64}\z/)
      raise ArgumentError, "size must be a positive Integer; got #{size.inspect}" unless size.is_a?(Integer) && size.positive?

      unless pull_timeout_seconds.nil? || (pull_timeout_seconds.is_a?(Integer) && pull_timeout_seconds.positive?)
        raise ArgumentError, "pull_timeout_seconds must be a positive Integer or nil; got #{pull_timeout_seconds.inspect}"
      end

      # The pin is a certificate thumbprint or nothing — never a blanket trust-all.
      unless ca_thumbprint.nil? || ca_thumbprint.to_s.match?(/\A\h{64}\z/i)
        raise ArgumentError, "ca_thumbprint must be 64 hex digits or nil; got #{ca_thumbprint.inspect}"
      end

      deadline = pull_timeout_seconds || default_pull_deadline(size)
      out = run_cmd(
        Fog::Hyperv::Utils::FilePull.build_script(url: url, path: dest, sha256: sha256, size: size,
                                                  deadline: deadline, ca_thumbprint: ca_thumbprint),
        _skip_json: true,
        _target_computer: computer_name
      )

      # Anything other than PULLED=<bytes> means the script stopped short of its checks.
      case out.stdout.to_s.strip
      when /\APULLED=(\d+)\z/
        Regexp.last_match(1).to_i
      else
        raise Fog::Hyperv::Errors::PullVerdictUninterpretable,
              "the pull printed #{out.stdout.to_s.inspect}; it prints PULLED=<bytes> and nothing else, " \
              'so how many verified bytes landed is unknown'
      end
    end

    # Deadline budget: size at a 128 KiB/s floor plus slack, capped.
    PULL_DEADLINE_BYTES_PER_SECOND = 131_072
    PULL_DEADLINE_SLACK_SECONDS = 300
    PULL_DEADLINE_CEILING_SECONDS = 7_200

    private

    def default_pull_deadline(size)
      [size.fdiv(PULL_DEADLINE_BYTES_PER_SECOND).ceil + PULL_DEADLINE_SLACK_SECONDS,
       PULL_DEADLINE_CEILING_SECONDS].min
    end
  end
end
