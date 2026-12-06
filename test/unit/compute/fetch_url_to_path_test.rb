# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/utils/file_pull'
require 'fog/hyperv/compute/requests/fetch_url_to_path'

# The Hyper-V host pulls the built ISO over HTTP instead of receiving it
# base64-pushed through WinRM — spike 0.1 measured the push at 0.54-0.75 MB/s
# (5.2-7.2 min per host, with a 16 MB chunk faulting in pwrshplugin.dll) against
# 148.9 MB/s for the host pulling the same file (1.6 s). Pulling moves the trust
# problem: the WinRM channel was authenticated, the HTTP pull is anonymous, so
# the CHECKS move onto the pull itself, and their order is the contract:
#
#   the response headers first — 200 (206 on a resume) and the advertised
#   length, refused before a body byte is read, because a redirect or a
#   wrong-size answer should cost a header read, not 245 MB;
#   then size, then sha256 — the hash streamed with the body, so verifying
#   never reads the file back off disk — all while the file is still .part;
#   only then Move-Item to the final name.
#
# So a truncated or redirected body never wears the name the caller will mount.
# The body streams through a fixed buffer at constant memory (the response
# object a buffering pull parked in wsmprovhost's working set), a dead socket
# resumes with HTTP Range instead of starting the fifteen-minute ride over, a
# PROGRESS heartbeat every ~30 s keeps the WinRM Receive stream and any NAT
# alive, and the script's own wall-clock deadline — padded into the call's
# operation window — keeps the verdict the script names rather than the host's
# kill. The progress bar that measurably throttles PowerShell 5.1 downloads is
# off at the runspace opening, ahead of every script that runs on it.
class UnitFetchUrlToPathTest < Minitest::Test
  # The OfflineClient shape: connect dials nothing and run_cmdlist records —
  # which is also what run_cmd funnels into.
  class RecordingClient < Fog::Hyperv::Compute::Real
    attr_reader :list_calls
    attr_accessor :verdict

    def initialize(options)
      @list_calls = []
      @verdict = 'PULLED=245'
      super
    end

    private

    def connect(_endpoint = nil)
      @connection = Struct.new(:logger).new(Struct.new(:level).new(nil))
    end

    def run_cmdlist(commands, **options)
      @list_calls << [commands, options]
      Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(@verdict, '', 0)
    end
  end

  DEST = 'C:\ClusterStorage\Volume1\foreman-bootdisk\6\1c51c4ee\full-host.iso'
  URL = 'http://pull.example.com/bootdisk-pull/1c51c4ee000000000000000000000000.iso'
  SHA = 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855'

  def setup
    @client = RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
  end

  def call_fetch(url: URL, path: DEST, sha256: SHA, size: 245, # rubocop:disable Metrics/ParameterLists
                 computer_name: 'NODE2', **rest)
    @client.fetch_url_to_path(url: url, path: path, sha256: sha256, size: size,
                              computer_name: computer_name, **rest)
  end

  def script
    commands, = @client.list_calls.first
    commands.map { |command, _args| command }.join("\n")
  end

  def index_of(needle)
    position = script.index(needle)

    refute_nil position, "expected the script to contain #{needle.inspect}"
    position
  end

  # --- the order of the guards --------------------------------------------------

  def test_the_progress_bar_is_off_before_the_pull_and_the_pull_streams
    call_fetch

    # The PS 5.1 progress bar measurably throttles downloads; the setting
    # rides the runspace opening, so a pull script that re-set it per call
    # paid the byte for nothing.
    refute_includes script, '$ProgressPreference',
                    'the session setting belongs to the runspace opening, not to every pull script'
    assert_operator index_of('[System.Net.HttpWebRequest]::Create'), :>=, 0,
                    'the pull streams through the request object'
    assert_includes script, '$fogReq.AllowAutoRedirect = $false',
                    'a redirect body must not silently replace the ISO behind the caller\'s back'
    assert_includes script, '$fogReq.Timeout = 30000'
    assert_includes script, '$fogReq.ReadWriteTimeout = 60000'
    refute_includes script, 'Invoke-WebRequest',
                    'the buffering pull parked the whole response in wsmprovhost working set'
    # rubocop:enable Minitest/MultipleAssertions
  end

  def test_the_headers_are_refused_before_any_body_byte
    call_fetch

    assert_operator index_of('$fogStatus -ne 200'), :<, index_of('$fogResp.GetResponseStream()'),
                    'the status question is answered from the headers: a 3xx is refused before ' \
                    'the body costs anything'
    assert_operator index_of('$fogResp.ContentLength -ne $fogSize'), :<, index_of('$fogResp.GetResponseStream()'),
                    'the advertised length is refused at the header too, not discovered after ' \
                    'the whole download'
  end

  def test_the_pull_lands_on_a_part_name_and_nothing_moves_until_the_checks_pass
    # rubocop:disable Minitest/MultipleAssertions
    call_fetch

    assert_includes script, "$fogPart = '#{DEST}.part'",
                    'the part name is the final name plus .part — same directory, one rename away'
    assert_operator index_of('TransformFinalBlock'), :<, index_of('Move-Item'),
                    'the streamed hash is finalized while the file is still the part'
    assert_operator index_of('Get-Item -LiteralPath $fogPart'), :<, index_of('Move-Item'),
                    'the on-disk size is the last gate before the name changes'
    assert_operator index_of('$fogDigest -ne'), :<, index_of('Move-Item'),
                    'the sha256 is the last gate before the name changes'
    # rubocop:enable Minitest/MultipleAssertions
  end

  def test_a_failing_check_removes_the_part_and_reraises
    # rubocop:disable Minitest/MultipleAssertions
    call_fetch

    tail = script[script.rindex('} catch {')..]

    refute_nil tail, 'every failure path must run through one outer cleanup'
    assert_includes tail, 'Remove-Item -LiteralPath $fogPart'
    assert_includes tail, 'throw', 'and the caller learns which check said no'
    assert_equal 'Write-Output "PULLED=$fogWritten"', tail.lines.last.chomp,
                 'the cleanup catch is the last thing before the success marker'
    # rubocop:enable Minitest/MultipleAssertions
  end

  def test_the_rename_is_forced_so_a_retry_replaces_a_stale_final_file
    call_fetch

    move = script[/Move-Item[^\n]*/]

    assert_includes move, '-Force'
    assert_includes move, "-Destination '#{DEST}'"
  end

  # --- streaming, resuming, heartbeating ----------------------------------------

  def test_the_body_streams_in_fixed_chunks_and_hashes_as_it_lands
    # rubocop:disable Minitest/MultipleAssertions
    call_fetch

    assert_includes script, 'New-Object byte[] 131072',
                    'a fixed 128 KiB buffer: constant memory whatever the ISO size'
    assert_includes script, '[System.IO.FileMode]::Append'
    assert_operator index_of('TransformBlock'), :<, index_of('TransformFinalBlock'),
                    'the hash is computed during the stream, not by reading the file back'
    refute_includes script, 'Get-FileHash',
                    'the second full read of a 245 MB file off the shared disk is the old shape'
    # rubocop:enable Minitest/MultipleAssertions
  end

  def test_a_dead_socket_resumes_from_the_bytes_already_written
    # rubocop:disable Minitest/MultipleAssertions
    call_fetch

    assert_includes script, '$fogReq.AddRange($fogWritten)',
                    'the resume asks for the bytes that are not on disk yet'
    assert_includes script, '$fogStatus -ne 206',
                    'a resume that is not 206 Partial Content is refused, not appended blind'
    assert_includes script, '[System.IO.File]::OpenRead($fogPart)',
                    'the hasher re-seeds over the surviving bytes before new ones extend it'
    assert_operator index_of('$fogSeed.Read'), :<, index_of('GetResponseStream'),
                    'the seed runs before any new byte arrives'
    assert_includes script, '$fogAttempt -ge 5'
    assert_includes script, '[Math]::Pow(2, $fogAttempt)',
                    'five attempts, exponential backoff, then the named refusal'
    # rubocop:enable Minitest/MultipleAssertions
  end

  # The first live-lab pull caught this: the attempt wrote every byte, the
  # loop asked again with Range: bytes=<size>-, the server answered 416
  # Requested Range Not Satisfiable, and a pull that had already succeeded
  # died at the attempt cap. A finished attempt must leave the loop.
  def test_the_attempt_that_finished_every_byte_leaves_the_loop
    call_fetch

    finished = script.index('the body ended at')
    leaves = Regexp.new('\n[ \t]*break[ \t]*\n').match(script, finished)
    closes = script.index('} catch {', finished)

    refute_nil finished, 'the test lost the end-of-body check'
    refute_nil leaves, 'the success path must break out of the attempt loop'
    assert_operator leaves.begin(0), :<, closes,
                    'the break is the last act of a good attempt, before the retry catch'
  end

  # The same first live-lab run then tried to move a file it still had open:
  # Windows refuses the move of a handle this very script holds, and the
  # digest check that precedes it reads a file that is not flushed yet. The
  # finished attempt must hand the part back before anything hashes or moves
  # it.
  def test_the_finished_part_is_closed_before_it_is_hashed_and_moved
    call_fetch

    body_end = script.index('the body ended at')
    flush = script.index('$fogFile.Flush()', body_end)
    digest = script.index('TransformFinalBlock')

    refute_nil flush, 'the success path must close its own write handle'
    assert_operator flush, :<, digest,
                    'the part is flushed and closed before the digest reads the hasher'
    assert_includes script[flush...digest], '$fogNet.Close()',
                    'the response stream is closed too, on every success path'
  end

  # A resumed GET answered 200 (not 206) is a server that does not speak Range
  # and is serving the whole file again; appending it to the surviving bytes
  # would write the file twice, so the attempt restarts from zero.
  def test_a_server_that_ignores_the_resume_range_restarts_clean
    call_fetch

    restart = script[script.index('elseif ($fogStatus -eq 200)')..script.index('elseif ($fogStatus -ne 206)')]

    assert_includes restart, 'Remove-Item -LiteralPath $fogPart'
    assert_includes restart, '$fogWritten = [long]0'
  end

  def test_the_heartbeat_keeps_the_receive_stream_warm
    call_fetch

    assert_includes script, 'TimeSpan]::FromSeconds(30)'
    assert_includes script, "WriteErrorLine('PROGRESS: '",
                    'the error channel, not stdout: the PULLED marker must stay alone there'
    assert_operator index_of('WriteErrorLine'), :<, index_of('TransformFinalBlock'),
                    'the beat rides the transfer loop, not the wrap-up'
  end

  # The seed handle and the hasher are handles on this attempt: a seed read
  # that dies mid-file would otherwise keep the .part locked into the next
  # attempt's own writes, and the hasher is disposable. The seed therefore
  # closes in a finally, the catch closes it again in case the OpenRead
  # itself died elsewhere, and the hasher is disposed once its digest is
  # read and in the retry catch besides.
  def test_the_seed_handle_closes_whatever_the_read_answers
    call_fetch

    seed_start = script.index('$fogSha = [System.Security.Cryptography.SHA256]::Create()')
    seed_block = script[script.index('try {', seed_start)...script.index('$fogNet =', seed_start)]

    assert_includes seed_block, '$fogSeed = [System.IO.File]::OpenRead($fogPart)'
    assert_includes seed_block, 'finally'
    assert_includes seed_block, '$fogSeed.Close()',
                    'the seed handle returns the part whatever the seed read does'
  end

  def test_the_retry_catch_closes_the_seed_and_disposes_the_hasher
    call_fetch

    retry_catch = script[script.index('} catch {', script.index('$fogNet.Read'))...script.index('$fogAttempt++')]

    assert_includes retry_catch, '$fogSeed.Close()'
    assert_includes retry_catch, '$fogSha.Dispose()'
  end

  def test_the_hasher_is_disposed_once_its_digest_is_read
    call_fetch

    after_final_block = script[script.index('TransformFinalBlock')...script.index('-ne \'', script.index('TransformFinalBlock'))]

    assert_includes after_final_block, '$fogSha.Dispose()',
                    'the digest is read, the hasher handed back, then the checks run'
  end

  # A server dripping bytes at 1 KB/s keeps every Read happy, so no attempt
  # ever fails and the between-attempts deadline check never runs: the
  # transfer loop itself must consult the deadline or the pull streams past
  # its own wall clock and outlives the very window sized from it.
  def test_the_transfer_loop_consults_the_deadline_per_chunk
    call_fetch

    loop_body = script[script.index('$fogNet.Read($fogBuf')...script.index('if ($fogWritten -ne $fogSize)')]

    assert_includes loop_body, '[DateTime]::UtcNow -gt $fogDeadline',
                    'the drip is bounded inside the loop, not only between attempts'
    assert_includes loop_body, '$fogFatal = $true',
                    'a passed deadline is fatal: no retry streams past it again'
    assert_includes loop_body, 'transfer exceeded pull_timeout_seconds deadline'
  end

  # --- the four hardenings the pull audit called for ----------------------------

  def test_a_permanent_http_answer_is_fatal_instead_of_retried
    call_fetch

    # GetResponse THROWS on a 404/403/401/416 before any status check runs;
    # the catch inspects the response code, and a 4xx that is not 408/429 is
    # fatal — retrying it burns the backoff for an answer that will not change.
    webex_at = index_of('$fogEx -is [System.Net.WebException]')
    status_at = index_of('$fogEx.Response.StatusCode')
    range_at = index_of('$fogCode -ge 400')

    assert_operator webex_at, :<, status_at
    assert_operator status_at, :<, range_at
    assert_includes script, '$fogCode -ne 408 -and $fogCode -ne 429'
  end

  def test_a_chunked_body_is_bounded_per_read_not_only_by_the_deadline
    call_fetch

    written_at = index_of('$fogWritten += $fogRead')
    bound_at = index_of('if ($fogWritten -gt $fogSize)')

    assert_operator written_at, :<, bound_at,
                    'the size guard rides the increment: a chunked body with no ContentLength ' \
                    'is bounded by the offered size, not only by the deadline'
    assert_includes script, 'the body exceeds'
  end

  def test_tls_1_2_is_enabled_for_older_stacks
    call_fetch

    assert_includes script, '[Net.SecurityProtocolType]::Tls12',
                    'older .NET Framework stacks do not negotiate TLS 1.2 unless asked'
  end

  def test_the_finalize_writes_close_the_handles_before_the_part_is_removed
    call_fetch

    flush_at = index_of('$fogFile.Flush()')
    # The seed loop has a finally of its own earlier in the script; the one
    # under test guards the finalize writes.
    finally_at = script.index('} finally {', flush_at)

    refute_nil finally_at, 'the finalize writes ride a try/finally'

    # A throwing Flush must not leave a locked file for the outer catch's
    # Remove-Item: the finally re-closes every handle first.
    tail = script[finally_at...]

    assert_includes tail, 'if ($fogFile) { try { $fogFile.Close() } catch { } }'
    assert_includes tail, 'if ($fogSha) { try { $fogSha.Dispose() } catch { } }'
  end

  # --- the wall-clock deadline ----------------------------------------------------

  # The script carries its own overall deadline — a byte budget at a ~1 Mbps
  # floor plus slack, capped at two hours — so a stall that keeps trickling
  # heartbeats still ends in a named refusal that removes the .part. Default
  # for 245 bytes: one budget-second (rounded up) plus 300 s of slack.
  def test_the_script_carries_its_own_wall_clock_deadline
    call_fetch(size: 245)

    assert_includes script, '$fogDeadline = [DateTime]::UtcNow.AddSeconds(301)'
    assert_includes script, '[DateTime]::UtcNow -gt $fogDeadline',
                    'the retry loop consults the deadline before trying again'
  end

  def test_the_clock_is_utc_now_and_no_cmdlet_is_called_for_the_time
    call_fetch

    assert_includes script, '[DateTime]::UtcNow',
                    'the deadline, the beat, and every check read the same static UTC clock'
    refute_includes script, 'Get-Date',
                    'the cmdlet costs a pipeline element per call inside the chunk loop'
  end

  def test_a_named_pull_timeout_rides_both_the_script_and_the_window
    call_fetch(size: 245, pull_timeout_seconds: 90)

    assert_includes script, '$fogDeadline = [DateTime]::UtcNow.AddSeconds(90)'
    assert_equal 390, last_options[:operation_timeout],
                 'the window outlasts the script deadline by the margin: the script verdicts, ' \
                 'the host does not kill'
  end

  def test_an_unusable_pull_timeout_is_refused_before_any_call
    assert_raises(ArgumentError) { call_fetch(pull_timeout_seconds: 0) }
    assert_raises(ArgumentError) { call_fetch(pull_timeout_seconds: 'soon') }

    assert_empty @client.list_calls
  end

  # --- what travels, and where it is quoted ---------------------------------------

  def test_the_expected_size_and_hash_travel_into_the_script_verbatim
    call_fetch

    assert_includes script, '$fogSize = 245', 'the expected size gates both the header and the part'
    assert_includes script, SHA.upcase, 'the digest renders uppercase; the expectation rides there too'
  end

  def test_a_single_quote_in_the_url_is_doubled_for_the_script
    call_fetch(url: "http://host/a'b.iso")

    assert_includes script, "a''b.iso", 'one un-doubled quote would end the PS string early'
  end

  # --- the verdict ------------------------------------------------------------------

  def test_the_answer_is_the_pulled_byte_count
    assert_equal 245, call_fetch
  end

  def test_a_body_the_script_could_not_have_printed_is_not_read_as_success
    @client.verdict = 'PROGRESS: 244/245'

    assert_raises(Fog::Hyperv::Errors::PullVerdictUninterpretable) { call_fetch }
  end

  # --- refusals that need no traffic --------------------------------------------------

  def test_paths_that_are_not_one_literal_location_are_refused_before_any_call
    # rubocop:disable Minitest/MultipleAssertions
    # The same refusers remove_file already answers with, reused whole: one
    # literal absolute location, no wildcard, no traversal (InvalidDestructivePath
    # is that answer's name in this fork).
    assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) { call_fetch(path: 'relative\\full-host.iso') }
    assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) { call_fetch(path: 'C:drive-relative.iso') }
    assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) { call_fetch(path: "#{DEST}*.iso") }
    assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) { call_fetch(path: 'C:\store\..\escape.iso') }
    assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) { call_fetch(path: "#{DEST}:marker") }

    assert_empty @client.list_calls, 'a refused pull must not have reached the host'
    # rubocop:enable Minitest/MultipleAssertions
  end

  def test_url_sha256_and_size_are_validated_before_any_call
    # rubocop:disable Minitest/MultipleAssertions
    assert_raises(ArgumentError) { call_fetch(url: 'ftp://host/x.iso') }
    assert_raises(ArgumentError) { call_fetch(sha256: 'deadbeef') }
    assert_raises(ArgumentError) { call_fetch(size: 0) }
    assert_raises(ArgumentError) { call_fetch(size: 'lots') }

    assert_empty @client.list_calls
    # rubocop:enable Minitest/MultipleAssertions
  end

  def test_an_option_the_request_never_reads_raises_at_the_call
    # The signature names the inputs the script reads and nothing else.
    # A catch-all there swallows a typo'd keyword — computer_nmae: would have
    # pulled the ISO on the DEFAULT endpoint while the caller believed it had
    # named a host — so an option nobody reads is refused at the call as the
    # caller error it is, rather than silently dropped before any traffic.
    assert_raises(ArgumentError) do
      @client.fetch_url_to_path(url: URL, path: DEST, sha256: SHA, size: 245, computer_nmae: 'NODE2')
    end

    assert_empty @client.list_calls, 'refused at the signature, no traffic'
  end

  # --- the operation window this one call rides ---------------------------------------

  # The WinRM operation timeout is a PER-CONNECTION setting (the gem answers 60 s
  # when nobody configures it; this fork's plugin pins 90), and the whole pull
  # script must finish inside it. This request computes the window from the size
  # it carries — one MiB/s of budget, clamped to [90, 3600] seconds, never below
  # the operation timeout the client itself was configured with — and the window
  # additionally never falls below the script's own wall-clock deadline plus a
  # margin: on the slowest lawful pull the verdict is the script's (named
  # refusal, .part removed, heartbeats seen by the NAT) rather than the WinRM
  # service killing the shell mid-retry with the .part left behind.

  def last_options
    @client.list_calls.last.last
  end

  def window_for(size, client = @client, **rest)
    client.fetch_url_to_path(url: URL, path: DEST, sha256: SHA, size: size,
                             computer_name: 'NODE2', **rest)
    client.list_calls.last.last[:operation_timeout]
  end

  def test_the_pull_window_scales_with_the_size_it_carries
    # The 128 KiB/s deadline budget outlasts the 1 MiB/s window budget by 8x,
    # so the deadline + 300 s margin is what rides for every pull big enough
    # to matter; the MiB/s computation and its clamps keep working underneath
    # (and decide the floor for tiny files whose deadline is short).
    assert_equal 601, window_for(245), '301 s default deadline for 245 bytes, plus the 300 s margin'

    # The measured full-host ISO: deadline is 1872 budget-seconds + 300 s,
    # the window answers 2472 — the review's arithmetic (245 MB against a
    # fixed 90 s needs ~2.8 MB/s) is not just uncliffed, it is padded past the
    # script's own worst lawful run.
    assert_equal 2472, window_for(245_366_784)

    assert_equal 7_500, window_for(10 * (1024**3)),
                 'the deadline cap (7200 s) + margin bounds the window even past the hour cap'
  end

  def test_the_window_never_lowers_a_configured_operation_timeout
    # rubocop:disable Minitest/MultipleAssertions
    pinned = RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman', hyperv_operation_timeout: 120)

    assert_equal 601, window_for(245, pinned),
                 'the deadline + margin beats an operator-pinned 120: this call may widen the window, never narrow'
    assert_equal 2472, window_for(245_366_784, pinned),
                 'and the padded deadline beats a smaller configured value for the big ride — max, not override'

    wide = RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman', hyperv_operation_timeout: 7_200)

    assert_equal 7_200, window_for(245_366_784, wide),
                 'an explicit pin above the padded deadline is respected as-is'
    assert_equal 7_500, window_for(10 * (1024**3), wide),
                 'even a 7200 s pin yields to the capped deadline plus margin: the script verdicts first'
    # rubocop:enable Minitest/MultipleAssertions
  end

  def test_the_window_rides_the_one_call_and_leaks_nothing_into_the_args
    call_fetch(size: 245_366_784)

    assert_equal 1, @client.list_calls.size, 'the window is an option on the pull, not an extra round trip'

    commands, = @client.list_calls.first
    _command, args = commands.first

    assert_empty args, 'the meta-argument is consumed by the plumbing; the pscall args stay clean'
    assert_equal 2472, last_options[:operation_timeout]
  end
end
