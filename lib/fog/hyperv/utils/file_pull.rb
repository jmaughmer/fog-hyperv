# frozen_string_literal: true

# The module is one PowerShell script literal: the length cops measure Ruby
# lines this module does not execute.
# rubocop:disable Metrics/ModuleLength, Metrics/MethodLength

require 'fog/hyperv/utils/ps_quote'

module Fog::Hyperv
  module Utils
    # The pull script behind fetch_url_to_path (:file_pull).
    #
    # Spike 0.1 measured why the pull exists: base64-pushing the built ISO
    # through WinRM runs 0.54-0.75 MB/s (5.2-7.2 min per host, with a 16 MB
    # chunk faulting in pwrshplugin.dll), while the Hyper-V host pulling the
    # same file over HTTP ran 148.9 MB/s (1.6 s). Pulling also changes who to
    # trust: the WinRM channel was authenticated, the HTTP GET is anonymous, so
    # the integrity checks ride on the pull itself — and their ORDER is the
    # contract:
    #
    #   1. The response headers first, before any body byte: 200 (206 on a
    #      resume) and the advertised length against the caller's expectation.
    #      A redirect or a wrong-size answer is refused at the header, not
    #      discovered after 245 MB of download.
    #   2. Size and sha256 after the body lands — and the hash is computed
    #      DURING the stream, chunk by chunk, so the verification never reads
    #      the file back off the (cluster shared) disk a second time.
    #   3. Only then Move-Item the .part onto the final name. A truncated or
    #      redirected body therefore never wears the name the caller will mount.
    #
    # The body streams through a 128 KiB buffer into a FileStream: the old
    # Invoke-WebRequest -PassThru answer held the whole response object in
    # wsmprovhost's working set — 245 MB of ISO for a caller that reads one
    # number out of it — on a host that pays real memory for every megabyte of
    # that buffer. The streaming pull runs at constant memory whatever the file
    # size, and the expectations (sha256, byte count) travel over WinRM, the
    # authenticated channel, never in the URL.
    #
    # A dead socket or an early body end is not a failed pull, it is a pause:
    # the attempt resumes from the bytes already on disk with HTTP Range, the
    # hasher re-seeds over those bytes, and five attempts with exponential
    # backoff and an overall wall-clock deadline bound the retry loop. A server
    # that answers a resumed GET with 200 instead of 206 does not speak Range;
    # the script restarts from zero rather than writing the file twice. Every
    # ~30 s of transfer writes a PROGRESS line to the host's error channel —
    # measured to arrive on the WinRM stderr without an error record — so the
    # Receive stream, and any NAT or satellite PEP watching it, sees active
    # traffic across a pull that can legitimately take fifteen minutes.
    module FilePull
      class << self
        # One script; stdout ends in PULLED=<bytes> and nothing else. Every
        # failure path funnels through the same outer catch: delete the .part
        # (it is this script's own trash, never the caller's final file) and
        # rethrow, so the transport surfaces WHICH check said no. The retries
        # keep the .part — that is the whole point of resuming — and only the
        # terminal failure (refusal, fifth attempt, or passed deadline) removes
        # it.
        def build_script(url:, path:, sha256:, size:, deadline:)
          quoted_url = Fog::Hyperv::Utils::PsQuote.escape(url)
          quoted_path = Fog::Hyperv::Utils::PsQuote.escape(path)

          <<~SCRIPT
            $ProgressPreference = 'SilentlyContinue'
            $fogPart = '#{quoted_path}.part'
            $fogSize = #{size}
            $fogDeadline = (Get-Date).AddSeconds(#{deadline})
            try {
              $fogWritten = [long]0
              $fogAttempt = 0
              if (Test-Path -LiteralPath $fogPart) { Remove-Item -LiteralPath $fogPart -Force }
              while ($true) {
                $fogFatal = $false
                $fogResp = $null
                $fogNet = $null
                $fogFile = $null
                $fogSeed = $null
                $fogSha = $null
                try {
                  $fogReq = [System.Net.HttpWebRequest]::Create('#{quoted_url}')
                  $fogReq.AllowAutoRedirect = $false
                  $fogReq.Timeout = 30000
                  $fogReq.ReadWriteTimeout = 60000
                  if ($fogWritten -gt 0) { $fogReq.AddRange($fogWritten) }
                  $fogResp = $fogReq.GetResponse()
                  $fogStatus = [int]$fogResp.StatusCode
                  if ($fogWritten -eq 0) {
                    if ($fogStatus -ne 200) {
                      $fogFatal = $true
                      throw ('fetch_url_to_path refuses: the pull answered HTTP ' + $fogStatus + ', only 200 carries the ISO')
                    }
                    if ($fogResp.ContentLength -ge 0 -and $fogResp.ContentLength -ne $fogSize) {
                      $fogFatal = $true
                      throw ('fetch_url_to_path refuses: the pull offers ' + $fogResp.ContentLength + ' bytes; expected ' + $fogSize)
                    }
                  } elseif ($fogStatus -eq 200) {
                    # A resumed GET answered 200, not 206: this server does not
                    # speak Range and is serving the whole file from the top.
                    # The bytes already on disk would be written twice, so the
                    # honest reading of the answer is to start over.
                    $fogResp.Close(); $fogResp = $null
                    Remove-Item -LiteralPath $fogPart -Force -ErrorAction SilentlyContinue
                    $fogWritten = [long]0
                    continue
                  } elseif ($fogStatus -ne 206) {
                    $fogFatal = $true
                    throw ('fetch_url_to_path refuses: the resume answered HTTP ' + $fogStatus + ', only 206 continues a part')
                  } elseif ($fogResp.ContentLength -ge 0 -and $fogResp.ContentLength -ne ($fogSize - $fogWritten)) {
                    $fogFatal = $true
                    throw ('fetch_url_to_path refuses: the resume offers ' + $fogResp.ContentLength + ' bytes; expected ' + ($fogSize - $fogWritten))
                  }
                  # The hasher counts every byte the disk got, in order, so a
                  # new attempt must say again what the old one said about the
                  # bytes that survived: fresh hasher, seeded with the .part,
                  # before any new byte arrives. On the first attempt the seed
                  # reads nothing.
                  $fogSha = [System.Security.Cryptography.SHA256]::Create()
                  $fogBuf = New-Object byte[] 131072
                  # The seed handle belongs to this block: whatever the read
                  # answers, the window back to the disk is paid here, so a
                  # failing seed cannot leave the .part locked into the retry.
                  try {
                    if ($fogWritten -gt 0) {
                      $fogSeed = [System.IO.File]::OpenRead($fogPart)
                      while (($fogRead = $fogSeed.Read($fogBuf, 0, 131072)) -gt 0) {
                        [void]$fogSha.TransformBlock($fogBuf, 0, $fogRead, $null, 0)
                      }
                    }
                  } finally {
                    if ($fogSeed) { $fogSeed.Close(); $fogSeed = $null }
                  }
                  $fogNet = $fogResp.GetResponseStream()
                  $fogFile = [System.IO.File]::Open($fogPart, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write)
                  $fogBeat = Get-Date
                  while ($true) {
                    $fogRead = $fogNet.Read($fogBuf, 0, $fogBuf.Length)
                    if ($fogRead -le 0) { break }
                    $fogFile.Write($fogBuf, 0, $fogRead)
                    [void]$fogSha.TransformBlock($fogBuf, 0, $fogRead, $null, 0)
                    $fogWritten += $fogRead
                    # The deadline is consulted per chunk, not only between
                    # attempts: a server dripping 1 KB/s keeps every attempt
                    # alive and would otherwise stream past its own deadline.
                    if ((Get-Date) -gt $fogDeadline) {
                      $fogFatal = $true
                      throw 'fetch_url_to_path: transfer exceeded pull_timeout_seconds deadline'
                    }
                    if ((Get-Date) - $fogBeat -gt [TimeSpan]::FromSeconds(30)) {
                      # The heartbeat this pull exists for: WS-Man Receive, and
                      # every NAT between, see traffic while the body crawls.
                      $Host.UI.WriteErrorLine('PROGRESS: ' + $fogWritten + '/' + $fogSize)
                      $fogBeat = Get-Date
                    }
                  }
                  if ($fogWritten -ne $fogSize) {
                    # A body that stopped short is the server hanging up
                    # mid-write: transient, resumed with Range like a dead
                    # socket. A body that ran PAST the size is arithmetic no
                    # resume can fix.
                    $fogFatal = ($fogWritten -gt $fogSize)
                    throw ('fetch_url_to_path: the body ended at ' + $fogWritten + ' of ' + $fogSize + ' bytes')
                  }
                  # The attempt delivered every byte: leave the retry loop.
                  # Without this the loop re-asks for the finished part with
                  # Range: bytes=<size>-, a server correctly answers 416, and
                  # a pull that already succeeded dies at the attempt cap —
                  # measured on the lab the day this shipped.
                  break
                } catch {
                  if ($fogFile) { try { $fogFile.Close() } catch { } }
                  if ($fogNet) { try { $fogNet.Close() } catch { } }
                  if ($fogResp) { try { $fogResp.Close() } catch { } }
                  if ($fogSeed) { try { $fogSeed.Close() } catch { } }
                  if ($fogSha) { try { $fogSha.Dispose() } catch { } }
                  $fogAttempt++
                  if ($fogFatal -or $fogAttempt -ge 5 -or (Get-Date) -gt $fogDeadline) { throw }
                  $fogWait = [int][Math]::Min([Math]::Pow(2, $fogAttempt), 30)
                  $Host.UI.WriteErrorLine('RETRY ' + $fogAttempt + ': at ' + $fogWritten + '/' + $fogSize +
                                          ' bytes, waiting ' + $fogWait + 's: ' + $_.Exception.Message)
                  Start-Sleep -Seconds $fogWait
                }
              }
              # Windows will not move an open file: hand the part back to the
              # disk before the digest check and the move ask anything of it.
              # Measured on the lab — the move hit a sharing violation on the
              # pull's own write handle, and the hash then read a file still
              # being flushed.
              $fogFile.Flush()
              $fogFile.Close()
              $fogNet.Close()
              $fogResp.Close()
              [void]$fogSha.TransformFinalBlock($fogBuf, 0, 0)
              $fogDigest = [System.BitConverter]::ToString($fogSha.Hash).Replace('-', '')
              $fogSha.Dispose()
              if ($fogDigest -ne '#{sha256.upcase}') {
                throw ('fetch_url_to_path refuses: the pull''s sha256 is ' + $fogDigest + ', expected #{sha256.upcase}')
              }
              if ((Get-Item -LiteralPath $fogPart).Length -ne $fogSize) {
                throw ('fetch_url_to_path refuses: the part holds ' + (Get-Item -LiteralPath $fogPart).Length +
                       ' bytes on disk; expected ' + $fogSize)
              }
              Move-Item -LiteralPath $fogPart -Destination '#{quoted_path}' -Force
            } catch {
              Remove-Item -LiteralPath $fogPart -Force -ErrorAction SilentlyContinue
              throw
            }
            Write-Output "PULLED=$fogWritten"
          SCRIPT
        end
      end
    end
  end
end
# rubocop:enable Metrics/ModuleLength, Metrics/MethodLength
