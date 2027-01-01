# frozen_string_literal: true

# rubocop:disable Metrics/MethodLength

require 'fog/hyperv/utils/ps_quote'

module Fog
  module Hyperv
    module Utils
      module FilePull
        class << self
          # The script of fetch_url_to_path. The GET is anonymous, so everything is checked: the
          # headers before the body, the sha256 during the download, the size on disk, then the
          # rename. Errors remove the .part file. ca_thumbprint pins the SHA-256 thumbprint of
          # the server certificate or of a CA; with a CA the host name, the dates and the chain
          # must be right as well.
          def build_script(url:, path:, sha256:, size:, deadline:, # rubocop:disable Metrics/ParameterLists
                           ca_thumbprint: nil, root: nil)
            quoted_url = Fog::Hyperv::Utils::PsQuote.escape(url)
            quoted_path = Fog::Hyperv::Utils::PsQuote.escape(path)
            quoted_root = root_literal(root)
            pin_block =
              if ca_thumbprint.to_s.empty?
                ''
              else
                # The thumbprint is validated 64-hex client-side: hex digits only.
                quoted_pin = Fog::Hyperv::Utils::PsQuote.quote(ca_thumbprint.to_s.upcase)
                raw = <<~SCRIPT
                  $fogPin = #{quoted_pin}
                  $fogReq.ServerCertificateValidationCallback = {
                    param($fogS, $fogCert, $fogChain, $fogErrors)
                    if ($null -eq $fogCert) { return $false }
                    $fogSha2 = [System.Security.Cryptography.SHA256]::Create()
                    try {
                      $fogPrint = { param($fogRaw) [System.BitConverter]::ToString($fogSha2.ComputeHash($fogRaw)).Replace('-', '') }
                      if ((& $fogPrint $fogCert.GetRawCertData()) -ieq $fogPin) { return $true }
                      # 1 is no certificate and 2 is another host name; 4 is a chain error, read below.
                      if (([int]$fogErrors -band 3) -ne 0 -or $null -eq $fogChain) { return $false }
                      $fogAllowed = @('NoError', 'UntrustedRoot', 'PartialChain', 'RevocationStatusUnknown', 'OfflineRevocation')
                      foreach ($fogState in $fogChain.ChainStatus) {
                        if ($fogAllowed -notcontains [string]$fogState.Status) { return $false }
                      }
                      foreach ($fogEl in $fogChain.ChainElements) {
                        if ((& $fogPrint $fogEl.Certificate.RawData) -ieq $fogPin) { return $true }
                      }
                      return $false
                    } finally { $fogSha2.Dispose() }
                  }
                SCRIPT
                raw.lines.map { |line| line.strip.empty? ? line : "      #{line}" }.join
              end

            <<~SCRIPT
              $fogNonce = [Guid]::NewGuid().ToString('N').Substring(0, 8)
              $fogPart = '#{quoted_path}.' + $fogNonce + '.part'
              $fogSize = #{size}
              $fogDeadline = [DateTime]::UtcNow.AddSeconds(#{deadline})
              $fogRoot = #{quoted_root}
              # Older .NET Framework stacks do not negotiate TLS 1.2 unless asked.
              $fogProto = [Net.ServicePointManager]::SecurityProtocol
              [Net.ServicePointManager]::SecurityProtocol = $fogProto -bor [Net.SecurityProtocolType]::Tls12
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
              #{pin_block}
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
                    $fogSha = [System.Security.Cryptography.SHA256]::Create()
                    $fogBuf = New-Object byte[] 131072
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
                    $fogBeat = [DateTime]::UtcNow
                    while ($true) {
                      $fogRead = $fogNet.Read($fogBuf, 0, $fogBuf.Length)
                      if ($fogRead -le 0) { break }
                      $fogFile.Write($fogBuf, 0, $fogRead)
                      [void]$fogSha.TransformBlock($fogBuf, 0, $fogRead, $null, 0)
                      $fogWritten += $fogRead
                      # A chunked body with no ContentLength is bounded by the
                      # deadline alone; the offered size bounds it per read.
                      if ($fogWritten -gt $fogSize) {
                        $fogFatal = $true
                        throw ('fetch_url_to_path: the body exceeds ' + $fogSize + ' bytes')
                      }
                      if ([DateTime]::UtcNow -gt $fogDeadline) {
                        $fogFatal = $true
                        throw 'fetch_url_to_path: transfer exceeded pull_timeout_seconds deadline'
                      }
                      if ([DateTime]::UtcNow - $fogBeat -gt [TimeSpan]::FromSeconds(30)) {
                        $Host.UI.WriteErrorLine('PROGRESS: ' + $fogWritten + '/' + $fogSize)
                        $fogBeat = [DateTime]::UtcNow
                      }
                    }
                    if ($fogWritten -ne $fogSize) {
                      $fogFatal = ($fogWritten -gt $fogSize)
                      throw ('fetch_url_to_path: the body ended at ' + $fogWritten + ' of ' + $fogSize + ' bytes')
                    }
                    break
                  } catch {
                    # A permanent HTTP answer (404/403/401/416...) throws before
                    # any status check runs; retrying it burns the backoff for
                    # an answer that will not change. 408/429 do retry.
                    # A trust or name failure is that endpoint's own answer: it ends the pull.
                    if (-not $fogFatal) {
                      $fogEx = $_.Exception
                      while ($fogEx -and -not ($fogEx -is [System.Net.WebException])) { $fogEx = $fogEx.InnerException }
                      if ($fogEx -is [System.Net.WebException]) {
                        if (@('TrustFailure', 'NameResolutionFailure') -contains [string]$fogEx.Status) {
                          $fogFatal = $true
                        } elseif ($fogEx.Response) {
                          $fogCode = [int]$fogEx.Response.StatusCode
                          if ($fogCode -ge 400 -and $fogCode -lt 500 -and $fogCode -ne 408 -and $fogCode -ne 429) {
                            $fogFatal = $true
                          }
                        }
                      }
                    }
                    if ($fogFile) { try { $fogFile.Close() } catch { } }
                    if ($fogNet) { try { $fogNet.Close() } catch { } }
                    if ($fogResp) { try { $fogResp.Close() } catch { } }
                    if ($fogSeed) { try { $fogSeed.Close() } catch { } }
                    if ($fogSha) { try { $fogSha.Dispose() } catch { } }
                    $fogAttempt++
                    if ($fogFatal -or $fogAttempt -ge 5 -or [DateTime]::UtcNow -gt $fogDeadline) { throw }
                    $fogWait = [int][Math]::Min([Math]::Pow(2, $fogAttempt), 30)
                    $Host.UI.WriteErrorLine('RETRY ' + $fogAttempt + ': at ' + $fogWritten + '/' + $fogSize +
                                            ' bytes, waiting ' + $fogWait + 's: ' + $_.Exception.Message)
                    Start-Sleep -Seconds $fogWait
                  }
                }
                # The finalize writes run outside the retry's catch: a throwing
                # Flush must still close the handles before the outer catch
                # tries to remove the part (a locked file cannot be removed).
                try {
                  $fogFile.Flush()
                  $fogFile.Close()
                  $fogNet.Close()
                  $fogResp.Close()
                  [void]$fogSha.TransformFinalBlock($fogBuf, 0, 0)
                  $fogDigest = [System.BitConverter]::ToString($fogSha.Hash).Replace('-', '')
                  $fogSha.Dispose()
                } finally {
                  if ($fogFile) { try { $fogFile.Close() } catch { } }
                  if ($fogNet) { try { $fogNet.Close() } catch { } }
                  if ($fogResp) { try { $fogResp.Close() } catch { } }
                  if ($fogSha) { try { $fogSha.Dispose() } catch { } }
                }
                if ($fogDigest -ne '#{sha256.upcase}') {
                  throw ('fetch_url_to_path refuses: the pull''s sha256 is ' + $fogDigest + ', expected #{sha256.upcase}')
                }
                if ((Get-Item -LiteralPath $fogPart).Length -ne $fogSize) {
                  throw ('fetch_url_to_path refuses: the part holds ' + (Get-Item -LiteralPath $fogPart).Length +
                         ' bytes on disk; expected ' + $fogSize)
                }
                # A junction or symlink in the destination chain can redirect
                # the rename outside the location the caller licensed.
                $fogReparse = [System.IO.Path]::GetFullPath('#{quoted_path}')
                while (-not [string]::IsNullOrEmpty($fogReparse)) {
                  if ($fogRoot -and [string]::Equals($fogReparse.TrimEnd('\\'), $fogRoot.TrimEnd('\\'),
                                                     [StringComparison]::OrdinalIgnoreCase)) { break }
                  if (Test-Path -LiteralPath $fogReparse) {
                    if ((Get-Item -LiteralPath $fogReparse -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
                      throw 'fetch_url_to_path refuses: destination or parent directory is a reparse point'
                    }
                  }
                  if (-not $fogRoot) { break }
                  $fogReparse = [System.IO.Path]::GetDirectoryName($fogReparse)
                }
                Move-Item -LiteralPath $fogPart -Destination '#{quoted_path}' -Force
              } catch {
                Remove-Item -LiteralPath $fogPart -Force -ErrorAction SilentlyContinue
                throw
              }
              Write-Output "PULLED=$fogWritten"
            SCRIPT
          end

          # A nil root checks only the destination path itself; a non-nil root
          # also bounds the ancestor reparse walk at that root, without
          # embedding another caller value in the script.
          def root_literal(root)
            return '$null' if root.nil? || root.to_s.empty?

            Fog::Hyperv::Utils::PsQuote.quote(root.to_s)
          end
        end
      end
    end
  end
end
# rubocop:enable Metrics/MethodLength
