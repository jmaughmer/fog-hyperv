# frozen_string_literal: true

require 'open3'
require 'timeout'
require 'tmpdir'

module TestSupport
  # Stands in for a WinRM connection: every script the client sends runs under pwsh behind a
  # prelude of stand-in cmdlets. Only the wire is replaced, so run_cmdlist composes, judges
  # and decodes as it does against a host. Each script gets a fresh process.
  class PwshTransport
    TIMEOUT = 120

    attr_reader :scripts, :last_stdout
    attr_accessor :env

    def self.pwsh
      ENV['PWSH'] || (system('command -v pwsh > /dev/null 2>&1') ? 'pwsh' : nil)
    end

    def initialize(prelude, env = {})
      @prelude = prelude
      @env = env
      @scripts = []
    end

    def shell(_kind)
      self
    end

    def close; end

    def run(script)
      @scripts << script
      Dir.mktmpdir('pwsh-transport') do |dir|
        file = File.join(dir, 'harness.ps1')
        File.write(file, "#{@prelude}\n#{script}\n")
        stdout, stderr, status = Timeout.timeout(TIMEOUT) do
          Open3.capture3(@env, self.class.pwsh, '-NoProfile', '-File', file)
        end
        @last_stdout = stdout
        Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(stdout, stderr, status.exitstatus)
      end
    end
  end

  # A real client whose every connection is the given transport.
  class PwshClient < Fog::Hyperv::Compute::Real
    def initialize(transport)
      @transport = transport
      super(hyperv_endpoint: 'http://recorded.invalid:5985/wsman', hyperv_username: 'test', hyperv_password: 'test')
      # The version read by the first call with arguments; Windows PowerShell is what hosts run.
      @ps_version = { major: 5 }
    end

    private

    def connect(_endpoint = nil)
      @connection = @transport
    end
  end
end
