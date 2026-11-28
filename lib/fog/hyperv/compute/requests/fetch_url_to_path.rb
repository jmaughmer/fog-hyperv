# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    require 'fog/hyperv/utils/contained_path'
    require 'fog/hyperv/utils/file_pull'

    # Pull a URL down to one literal path on the host, verify it, and only then
    # let it wear that path.
    #
    #   fetch_url_to_path(url: 'http://foreman/bootdisk-pull/<32-hex-nonce>.iso',
    #                     path: 'C:\ClusterStorage\Volume1\foreman-bootdisk\6\...\full-host.iso',
    #                     sha256: 'e3b0c442...', size: 245_000_000)
    #   # => 245000000
    #
    # The host pulls over HTTP instead of the caller pushing base64 through
    # WinRM: spike 0.1 measured the push at 0.54-0.75 MB/s against the host's
    # pull at 148.9 MB/s for the same file. What the authenticated WinRM push
    # got for free, the anonymous GET has to check for itself, and the request
    # carries the expectations for exactly that — the caller's sha256 and byte
    # count travel over WinRM (the authenticated channel), never in the URL.
    #
    # The script behind this reads the response headers before the body —
    # 200 (or 206 on a resume) and the advertised length — then streams the
    # body in 128 KiB chunks into <path>.part at constant memory, hashing it
    # as it lands, and only then checks size and sha256 and Move-Item -Forces
    # onto the final name, so a truncated, redirected or wrong-size body never
    # presents as the complete ISO a later step will mount. A dead socket or an
    # early body end resumes with HTTP Range from the bytes already on disk —
    # five attempts, exponential backoff, and an overall wall-clock deadline of
    # `pull_timeout_seconds` (default: one second per 128 KiB, +300 s, capped
    # at two hours, which is a ~128 KiB/s floor — slower than any link this gem
    # serves and far slower than any it has measured). Only a refusal, the
    # fifth failed attempt, or the passed deadline removes the .part and
    # rethrows, so what is left on disk after a refusal is what was there
    # before it. Every ~30 s the pull writes a PROGRESS line to the host's
    # error channel so the WinRM Receive stream and any intermediate NAT see
    # active traffic across a pull that legitimately takes fifteen minutes on
    # a satellite link.
    #
    # Refusals before any traffic: a path that is not one literal absolute
    # location (the same refusers remove_file answers with), a URL that is not
    # http(s), a sha256 that is not 64 hex digits, a size that is not a positive
    # Integer, a pull_timeout_seconds that is not one. The signature names the
    # inputs the script reads and takes no catch-all: an unknown keyword here is
    # a caller typo, and swallowing one — computer_nmae: say — would pull the
    # ISO on the default endpoint under a caller that believed it had named a
    # host. Answers the pulled byte count; a stdout the script could not have
    # printed raises PullVerdictUninterpretable rather than being read as a
    # successful pull.
    #
    # No Mock, like remove_file: the answer is a marker the script prints, not a
    # drive shape a fixture could carry.
    #
    # The one call rides its OWN operation window — the script's deadline plus
    # the margin below, widened but never narrowed by a configured
    # hyperv_operation_timeout — so the verdict a slow pull gets is the
    # script's (PROGRESS heartbeats, .part cleanup, named refusal) rather
    # than the WinRM service killing the shell mid-retry.
    def fetch_url_to_path(url:, path:, sha256:, size:, computer_name: nil, # rubocop:disable Metrics/ParameterLists
                          pull_timeout_seconds: nil)
      raise ArgumentError, "url must be an http(s) URL the host can reach; got #{url.inspect}" unless url.to_s.match?(%r{\Ahttps?://})

      dest = Fog::Hyperv::Utils::ContainedPath.validate_contained_path!(path, __method__)

      raise ArgumentError, "sha256 must be 64 hex digits; got #{sha256.inspect}" unless sha256.to_s.match?(/\A[0-9a-fA-F]{64}\z/)
      raise ArgumentError, "size must be a positive Integer; got #{size.inspect}" unless size.is_a?(Integer) && size.positive?

      unless pull_timeout_seconds.nil? || (pull_timeout_seconds.is_a?(Integer) && pull_timeout_seconds.positive?)
        raise ArgumentError, "pull_timeout_seconds must be a positive Integer or nil; got #{pull_timeout_seconds.inspect}"
      end

      deadline = pull_timeout_seconds || default_pull_deadline(size)
      out = run_cmd(
        Fog::Hyperv::Utils::FilePull.build_script(url: url, path: dest, sha256: sha256, size: size, deadline: deadline),
        _skip_json: true,
        _target_computer: computer_name,
        _operation_timeout: [deadline + PULL_WINDOW_MARGIN_SECONDS, @hyperv_operation_timeout.to_i].max
      )

      # The script's last act prints PULLED=<bytes> and nothing else can reach
      # stdout behind it — any other body means the script did not run to the end
      # of its checks, and a caller that staged on the strength of it would be
      # betting on a pull this request cannot describe.
      case out.stdout.to_s.strip
      when /\APULLED=(\d+)\z/
        Regexp.last_match(1).to_i
      else
        raise Fog::Hyperv::Errors::PullVerdictUninterpretable,
              "the pull printed #{out.stdout.to_s.inspect}; it prints PULLED=<bytes> and nothing else, " \
              'so how many verified bytes landed is unknown'
      end
    end

    # The budget under which the script's deadline is set: 128 KiB/s
    # (~1 Mbps), the floor the streaming pull's retries and heartbeats assume
    # for slow links. The lab's WAN emulator (850 ms RTT, 3 Mbps) drove this
    # pull at 341 KB/s — 2.6x the budget — and the fork's LAN measurements at
    # 148.9 MB/s, so every measured link finishes well inside the deadline it
    # computes, while a slower link gets proportionally more time instead of a
    # fixed-window cliff. Measured on that emulator (245 MB in 754 s), this
    # budget-based deadline made the fork-era per-byte operation-window
    # formula pure restatement: at 1 MiB/s of window budget the formula ran
    # 5.7 s per MiB against the deadline's 8 s per MiB plus 600 s, so it could
    # never win the max, and it went. A file that cannot cross its link inside
    # the deadline is a file that will never land on that link, and the
    # deadline says so by name — with the .part removed — instead of streaming
    # into a shell the host eventually kills.
    PULL_DEADLINE_BYTES_PER_SECOND = 131_072
    PULL_DEADLINE_SLACK_SECONDS = 300
    PULL_DEADLINE_CEILING_SECONDS = 7_200

    # Slack that makes the script's verdict beat the host's kill on the
    # slowest lawful pull: the window the WinRM service grants the command
    # must outlast the script's own deadline by the worst overshoot past its
    # last deadline check — a read still in flight (bounded by the script's
    # 60 s ReadWriteTimeout), the close, and the final hash.
    PULL_WINDOW_MARGIN_SECONDS = 300

    # @param size [Integer] the byte count the request already carries
    # @return [Integer] the script-side wall-clock deadline in seconds
    def default_pull_deadline(size)
      [size.fdiv(PULL_DEADLINE_BYTES_PER_SECOND).ceil + PULL_DEADLINE_SLACK_SECONDS,
       PULL_DEADLINE_CEILING_SECONDS].min
    end
  end
end
