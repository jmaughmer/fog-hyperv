# frozen_string_literal: true

require 'test_helper'
require_relative '../../support/recording_client'

require 'fog/hyperv/utils/file_pull'
require 'fog/hyperv/compute/requests/fetch_url_to_path'

# The Hyper-V host pulls the built ISO over HTTP instead of receiving it
# base64-pushed through WinRM — a WinRM push runs at 0.54-0.75 MB/s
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
# alive, and the script's own wall-clock deadline keeps the verdict the
# script names rather than the host's kill — the transport keeps its bounded
# operation window (a widened one above the receive timeout kills a WAN pull
# mid-transfer), so the script, not the window, carries the duration. The
# progress bar that measurably throttles PowerShell 5.1 downloads is
# off at the runspace opening, ahead of every script that runs on it.
class UnitFetchUrlToPathTest < Minitest::Test
  DEST = 'C:\ClusterStorage\Volume1\foreman-bootdisk\6\1c51c4ee\full-host.iso'
  URL = 'http://pull.example.com/bootdisk-pull/1c51c4ee000000000000000000000000.iso'
  SHA = 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855'

  def setup
    @client = TestSupport::RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
    @client.verdict = 'PULLED=245'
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

    assert_includes script, "$fogPart = '#{DEST}.' + $fogNonce + '.part'",
                    'the part name is the final name plus a per-run nonce plus .part — same directory, ' \
                    'one rename away, and a name another writer on the host cannot predict in advance'
    assert_includes script, "$fogNonce = [Guid]::NewGuid().ToString('N').Substring(0, 8)",
                    'the nonce is eight hex digits drawn per script run'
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

  # The retry-loop hazard: an attempt wrote every byte, the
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

  # The next hazard: a move of a file the same script still had open:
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
    # The checks of remove_files: one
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

  # --- the transport window this call rides (or rather: does not touch) ----------

  # The WinRM operation timeout is a PER-CONNECTION setting that must stay
  # BELOW the receive timeout — raising it above the partner kills a WAN pull
  # mid-transfer, which is exactly the regression this shape replaces. The old
  # "deadline + margin widened the window" composition is gone: the pull's
  # total duration rides the script's own 30 s heartbeat + wall-clock
  # $fogDeadline (the heartbeat is what keeps the WinRM Receive stream and any
  # NAT alive), and the transport keeps the connection's bounded window at
  # every size.

  def last_options
    @client.list_calls.last.last
  end

  def test_a_named_pull_timeout_rides_the_script_and_never_the_window
    call_fetch(size: 245, pull_timeout_seconds: 90)

    assert_includes script, '$fogDeadline = [DateTime]::UtcNow.AddSeconds(90)'
    assert_nil last_options[:operation_timeout],
               'the transport window belongs to the connection; the duration rides the script'
  end

  def test_the_pull_never_widens_the_transport_window
    call_fetch

    assert_nil last_options[:operation_timeout], 'a 245-byte pull widens nothing'

    call_fetch(size: 245_366_784)

    assert_nil last_options[:operation_timeout], 'a full-host ISO rides the same bounded window'

    call_fetch(size: 10 * (1024**3), pull_timeout_seconds: 7_200)

    assert_nil last_options[:operation_timeout], 'an explicit deadline is the script side, not the window'
  end

  def test_a_configured_operation_timeout_is_neither_raised_nor_lowered_by_the_pull
    pinned = TestSupport::RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman', hyperv_operation_timeout: 120)
    pinned.verdict = 'PULLED=245'

    pinned.fetch_url_to_path(url: URL, path: DEST, sha256: SHA, size: 245_366_784, computer_name: 'NODE2')

    assert_nil pinned.list_calls.last.last[:operation_timeout],
               'the transport window stays as configured — always below the receive timeout'
  end

  def test_the_pull_costs_one_call_and_leaks_nothing_into_the_args
    call_fetch(size: 245_366_784)

    assert_equal 1, @client.list_calls.size, 'the pull is one call, not an extra round trip'

    commands, = @client.list_calls.first
    _command, args = commands.first

    assert_empty args, 'no meta-arguments leak into the pscall args'
  end

  # --- the certificate pin and the fast-fail verdicts ----------------------------

  def test_a_thumbprint_that_is_not_64_hex_digits_is_refused_before_any_call
    ['AB12', 'z' * 64, "#{'a' * 63}g", ''].each do |bad|
      error = assert_raises(ArgumentError, "#{bad.inspect} must be refused") do
        call_fetch(ca_thumbprint: bad)
      end
      assert_match(/ca_thumbprint/, error.message)
    end
    assert_empty @client.list_calls, 'a refused pin dials nothing'
  end

  def test_the_pin_rides_the_request_and_names_the_certificates_it_accepts
    pin = 'E3B0C44298FC1C149AFBF4C8996FB92427AE41E4649B934CA495991B7852B855'
    call_fetch(ca_thumbprint: pin)

    # rubocop:disable Minitest/MultipleAssertions -- one pin per gate, in order
    assert_includes script, "$fogPin = '#{pin}'"
    assert_includes script, 'ServerCertificateValidationCallback'
    assert_includes script, '(& $fogPrint $fogCert.GetRawCertData()) -ieq $fogPin',
                    'the presented certificate meets the pin'
    assert_operator index_of('[int]$fogErrors -band 3'), :<, index_of('$fogEl.Certificate.RawData'),
                    'a CA in the chain meets the pin only for the right host name'
    assert_operator index_of('$fogAllowed -notcontains'), :<, index_of('$fogEl.Certificate.RawData'),
                    'and only when no certificate in the chain is expired or revoked'
    assert_operator index_of('$fogReq.ServerCertificateValidationCallback'), :<,
                    index_of('$fogReq.GetResponse()'),
                    'the callback is attached before the handshake dials'
    # rubocop:enable Minitest/MultipleAssertions
  end

  def test_a_pull_without_a_pin_attaches_no_callback
    call_fetch

    refute_includes script, 'ServerCertificateValidationCallback',
                    'the default pull rides the process trust store, unchanged'
  end

  # A trust or name failure is a statement about the endpoint itself: the
  # retry re-asks the same question and gets the same answer, so it ends the
  # pull instead of burning the backoff.
  def test_a_trust_or_name_failure_ends_the_pull_instead_of_retrying_it
    call_fetch

    needle = "@('TrustFailure', 'NameResolutionFailure') -contains [string]$fogEx.Status"

    assert_includes script, needle
    assert_operator index_of(needle), :<, index_of('if ($fogFatal -or $fogAttempt -ge 5'),
                    'the fast-fail runs inside the catch, before the retry decision'
  end

  # .NET Framework wraps the trust failure in an AuthenticationException whose
  # InnerException chain no longer ends at the WebException: unwrapping past it
  # would hide Status 'TrustFailure' and retry an endpoint's own answer.
  def test_the_exception_unwrap_stops_at_the_web_exception
    call_fetch

    assert_includes script,
                    'while ($fogEx -and -not ($fogEx -is [System.Net.WebException])) { $fogEx = $fogEx.InnerException }',
                    'the unwrap must not walk past the WebException that carries Status'
  end

  # --- SSRF and destination scope ---------------------------------------------

  def test_loopback_link_local_and_unspecified_url_hosts_are_refused_before_traffic
    [
      'http://127.0.0.1/a.iso',
      'http://localhost/a.iso',
      'http://foo.localhost/a.iso',
      'http://[::1]/a.iso',
      'http://[::ffff:127.0.0.1]/a.iso',
      'http://169.254.169.254/latest/meta-data',
      'http://[::ffff:169.254.169.254]/latest/meta-data',
      'http://[fe80::1]/a.iso',
      'http://0.0.0.0/a.iso',
      'http://[::]/a.iso'
    ].each do |url|
      assert_raises(ArgumentError, url) { call_fetch(url: url) }
    end

    assert_empty @client.list_calls
  end

  def test_rfc1918_and_regular_dns_hosts_remain_allowed
    call_fetch(url: 'http://10.1.2.3/a.iso')
    call_fetch(url: 'http://172.16.1.2/a.iso')
    call_fetch(url: 'http://198.51.100.2/a.iso')
    call_fetch(url: 'https://foreman.example.com/a.iso')

    assert_equal 4, @client.list_calls.size
  end

  def test_a_root_contains_the_destination_and_bounds_the_reparse_walk
    call_fetch(root: 'C:\ClusterStorage\Volume1\foreman-bootdisk')

    assert_includes script, "$fogRoot = 'C:\\ClusterStorage\\Volume1\\foreman-bootdisk'"
    assert_includes script, 'destination or parent directory is a reparse point'
    assert_operator index_of('[IO.FileAttributes]::ReparsePoint'), :<, index_of('Move-Item')
  end

  def test_a_destination_outside_the_root_is_refused_before_traffic
    assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) do
      call_fetch(path: 'C:\VMs\full-host.iso', root: 'C:\ClusterStorage\Volume1\foreman-bootdisk')
    end

    assert_empty @client.list_calls
  end

  def test_an_empty_root_keeps_the_existing_unscoped_call_shape
    call_fetch(root: '')

    assert_includes script, '$fogRoot = $null'
    assert_equal 1, @client.list_calls.size
  end

  def test_the_destination_reparse_check_is_present_without_a_root
    call_fetch

    assert_includes script, '(Get-Item -LiteralPath $fogReparse -Force).Attributes -band [IO.FileAttributes]::ReparsePoint'
    assert_includes script, 'fetch_url_to_path refuses: destination or parent directory is a reparse point'
  end
end
