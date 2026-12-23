# frozen_string_literal: true

require 'open3'
require 'tmpdir'
require 'timeout'

module TestSupport
  # Executes composed device requests against small Hyper-V stubs. The first
  # read is empty and the proof read returns the newly added row, allowing the
  # real cluster catch and proof branches to run without a Hyper-V host.
  class ClusterMutationHarness
    Result = Struct.new(:stdout, :stderr, :status, :calls)

    PRELUDE = <<~POWERSHELL
      $script:FogDriveReads = 0
      $script:FogNicReads = 0
      function Get-VM {
        [CmdletBinding()] param($Id)
        [PSCustomObject]@{ Id = [string]$Id }
      }
      function Get-ClusterGroup {
        [CmdletBinding()] param($VMId)
        if ($env:FOG_TEST_CLUSTERED -eq '1') { return [PSCustomObject]@{ VMId = [string]$VMId } }
        return @()
      }
      function Update-ClusterVirtualMachineConfiguration {
        [CmdletBinding()] param($VMId)
        Add-Content -Path $env:FOG_TEST_CALLLOG -Value 'sync'
      }
      function Get-VMHardDiskDrive {
        [CmdletBinding()] param([Parameter(ValueFromPipeline)]$VM)
        process {
          $script:FogDriveReads++
          if ($script:FogDriveReads -eq 1) { return @() }
          if ($env:FOG_TEST_PROOF_MISSING -eq '1') { return @() }
          [PSCustomObject]@{ Id = '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709'; Path = $env:FOG_TEST_PATH; Extra = 'disk-full' }
        }
      }
      function Add-VMHardDiskDrive {
        [CmdletBinding()] param([Parameter(ValueFromPipeline)]$VM, $Path, [switch]$Passthru)
        process {
          if ($env:FOG_TEST_WRITE_ERROR -eq 'cluster') { throw 'Update-ClusterVirtualMachineConfiguration failed' }
          if ($env:FOG_TEST_WRITE_ERROR -eq 'other') { throw 'unrelated failure' }
          if ($Passthru) { [PSCustomObject]@{ Id = '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709'; Path = $Path; Extra = 'disk-full' } }
        }
      }
      function Get-VMNetworkAdapter {
        [CmdletBinding()] param([Parameter(ValueFromPipeline)]$VM)
        process {
          $script:FogNicReads++
          if ($script:FogNicReads -eq 1) { return @() }
          if ($env:FOG_TEST_PROOF_MISSING -eq '1') { return @() }
          [PSCustomObject]@{ Id = '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709'; Name = 'new-nic'; Extra = 'nic-full' }
        }
      }
      function Add-VMNetworkAdapter {
        [CmdletBinding()] param([Parameter(ValueFromPipeline)]$VM, $Name, $SwitchName, $IsLegacy, $StaticMacAddress,
                                [switch]$Passthru, $ManagementOS)
        process {
          if ($env:FOG_TEST_WRITE_ERROR -eq 'cluster') { throw 'Update-ClusterVirtualMachineConfiguration failed' }
          if ($env:FOG_TEST_WRITE_ERROR -eq 'other') { throw 'unrelated failure' }
          if ($Passthru) { [PSCustomObject]@{ Id = '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709'; Name = $Name; Extra = 'nic-full' } }
        }
      }
    POWERSHELL

    def initialize(pwsh)
      @pwsh = pwsh
    end

    def render(commands, client)
      commands.map.with_index do |(command, args), index|
        client.send(:build_pscall, command, _to_json: index == commands.size - 1, **args)
      end.join("\n")
    end

    def execute(script, env = {})
      Dir.mktmpdir('cluster-mutation') do |dir|
        harness = File.join(dir, 'harness.ps1')
        call_log = File.join(dir, 'calls.log')
        File.write(harness, "#{PRELUDE}\n#{script}\n")
        File.write(call_log, '')
        environment = env.merge('FOG_TEST_CALLLOG' => call_log)
        stdout, stderr, status = Timeout.timeout(60) do
          Open3.capture3(environment, @pwsh, '-NoProfile', '-File', harness)
        end
        return Result.new(stdout, stderr, status, File.read(call_log).lines.map(&:chomp))
      end
    end
  end
end
