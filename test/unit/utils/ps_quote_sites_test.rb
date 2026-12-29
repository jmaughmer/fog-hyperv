# frozen_string_literal: true

require 'test_helper'

require 'fog/json'
require 'json'
require 'open3'

require 'fog/hyperv/utils/boot_order'
require 'fog/hyperv/utils/boot_order_attach'
require 'fog/hyperv/utils/cluster_role'
require 'fog/hyperv/utils/destructive_path'
require 'fog/hyperv/utils/file_pull'

# Every site that embeds text into a PowerShell single-quoted literal, tested
# through the entry point that embeds it — not against the escape primitive
# (ps_quote_test.rb covers that). The attack is one shape repeated at each
# site: a typographic quote (U+2019, the one copy-paste and friendly filenames
# actually carry) followed by code, exactly the review's scenario:
#
#   http://x/a’; Remove-Item C:\VMs -Recurse; ’
#
# Rendered unescaped, U+2019 closes the literal and Remove-Item runs under the
# WinRM account. These tests hand-build their expected bytes instead of
# calling the primitive, so each one states the wire shape the site must
# produce on its own terms.
class UnitPsQuoteSitesTest < Minitest::Test
  CURLY = "\u2019"

  # Records the exact strings that would go down the wire; the shape copied
  # from the stdout-hygiene harness, so a real run_cmd renders through the
  # real build_pscall with nothing dialled.
  class RecordingShell
    attr_reader :runs

    def initialize
      @runs = []
    end

    def run(script)
      @runs << script
      return Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('True', '', 0) if script == '$?'

      Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('{"Name":"NODE1"}', '', 0)
    end
  end

  class RecordingConnection
    def initialize(endpoint, shell)
      @shell = shell
      @connection_opts = { endpoint: endpoint }
    end

    # Persistent runspace reuse: the connection hands out one shell object
    # and the client keeps it — the block-less shape is the real API.
    def shell(_kind)
      @shell
    end
  end

  class OfflineClient < Fog::Hyperv::Compute::Real
    attr_reader :recording_shell

    def initialize(options)
      @recording_shell = RecordingShell.new
      super
    end

    def ps_version
      { major: 5, minor: 1 }
    end

    private

    def connect(endpoint = nil)
      endpoint ||= @hyperv_endpoint
      conn = RecordingConnection.new(endpoint, @recording_shell)
      @connections[URI.parse(endpoint).host] = conn
      if endpoint == @hyperv_endpoint
        @connection = conn
        @connections['.'] = conn
        @connections['localhost'] = conn
      end
      conn
    end

    def discover_host_names(_fqdn)
      [nil, nil]
    end
  end

  def setup
    @client = OfflineClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
    @shell = @client.recording_shell
  end

  # Hand-built expected bytes: each of the five quote characters doubles, and
  # nothing else moves. Written as a loop so the four Unicode quotes cannot be
  # silently dropped from a hand-typed literal.
  def doubled(text)
    ["'", "\u2018", "\u2019", "\u201A", "\u201B"].each { |q| text = text.gsub(q, q + q) }
    text
  end

  # --- every request --------------------------------------------------------

  PWSH = %w[pwsh pwsh-preview].find { |c| system("which #{c} >/dev/null 2>&1") }
  ID = '416e49fd-28dd-413c-9743-aa3e69e4807d'
  # A value that a request checks before it is sent needs a valid form to get past the check.
  VALID = { path: 'C:\\VMs\\a.vhdx', root: 'C:\\VMs', url: 'http://192.0.2.1/a.iso', sha256: 'ab' * 32, size: 7,
            targets: [{ path: 'C:\\VMs\\a.vhdx', root: 'C:\\VMs' }], owner_nodes: ['node1'], name: 'web1' }.freeze
  HOSTILE = ["a'; Invoke-Injected; '", "a\u2019; Invoke-Injected; \u2019", 'a$(Invoke-Injected)',
             'a"; Invoke-Injected; "', "a\nInvoke-Injected"].freeze
  # Reads the scripts as data and names each request whose script runs the injected command.
  INJECTED = <<~'PS'
    $rows = Get-Content -Raw $env:SWEEP_FILE | ConvertFrom-Json
    foreach ($row in $rows) {
      $tokens = $null; $errors = $null
      $ast = [System.Management.Automation.Language.Parser]::ParseInput($row.script, [ref]$tokens, [ref]$errors)
      $calls = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.Extent.Text -like '*Invoke-Injected*' }, $true)
      $runs = @($calls | Where-Object { $_.GetCommandName() -eq 'Invoke-Injected' })
      if ($errors.Count -gt 0 -or $runs.Count -gt 0) { $row.name }
    }
  PS

  # Every keyword of every request gets a value that ends its own quotes. A request may refuse
  # it; one that sends it must send it as text.
  def test_no_request_runs_a_value_as_code
    require_pwsh!(PWSH)
    rows = %i[direct scvmm].flat_map { |mode| hostile_scripts(mode) }.uniq

    assert_operator rows.map { |row| row[:name][/\w+/] }.uniq.size, :>, 20, 'too few requests were reached'
    require 'tempfile'
    Tempfile.create(['sweep', '.json']) do |file|
      file.write(JSON.generate(rows))
      file.flush
      out, status = Open3.capture2e({ 'SWEEP_FILE' => file.path }, PWSH, '-NoProfile', '-Command', INJECTED)

      assert_predicate status, :success?, out
      assert_empty out.split("\n").uniq, 'these requests send a value as code'
    end
  end

  def hostile_scripts(mode)
    client = OfflineClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman', hyperv_management_mode: mode)
    Fog::Hyperv::Compute.requests.flat_map do |entry|
      request = Array(entry).last
      parameters = client.method(request).parameters
      names = parameters.filter_map { |kind, name| name if %i[key keyreq].include?(kind) }
      names |= %i[id name path notes] if parameters.any? { |kind, _| kind == :keyrest }
      required = parameters.filter_map { |kind, name| name if kind == :keyreq }.to_h { |name| [name, VALID.fetch(name, ID)] }
      names.product(HOSTILE).flat_map do |name, text|
        [text, [text]].flat_map { |value| sent_by(client, request, required.merge(name => value), "#{request} #{name}") }
      end
    end
  end

  def sent_by(client, request, arguments, name)
    runs = client.recording_shell.runs
    runs.clear
    begin
      client.public_send(request, **arguments)
    rescue StandardError
      nil # a refusal, or an answer the fake shell does not give
    end
    runs.select { |script| script.include?('Invoke-Injected') }.map { |script| { name: name, script: script } }
  end

  # --- the pull script (fetch_url_to_path) ---------------------------------

  def test_the_pull_script_doubles_typographic_quotes_in_the_url
    url = "http://x/a#{CURLY}; Remove-Item C:\\VMs -Recurse; #{CURLY}"
    script = Fog::Hyperv::Utils::FilePull.build_script(
      url: url, path: 'C:\bootdisk\x.iso', sha256: 'AB12', size: 7, deadline: 60
    )

    assert_includes script, "::Create('#{doubled(url)}')"
  end

  def test_the_pull_script_doubles_typographic_quotes_in_the_path
    # The request gate (ContainedPath) also refuses this path — ALLOWED_CHARS
    # excludes the typographic quotes — so this pins the builder's own
    # contract for callers that hand it a string directly, not a hole in
    # fetch_url_to_path (the url test above is the live F7 surface).
    path = "C:\\VMs\\web#{CURLY}1\\x.iso"
    script = Fog::Hyperv::Utils::FilePull.build_script(
      url: 'http://x/a.iso', path: path, sha256: 'AB12', size: 7, deadline: 60
    )

    assert_includes script, "$fogPart = '#{doubled(path)}.' + $fogNonce + '.part'"
    assert_includes script, "-Destination '#{doubled(path)}'"
  end

  def test_the_pull_script_still_doubles_the_ascii_apostrophe
    script = Fog::Hyperv::Utils::FilePull.build_script(
      url: "http://x/O'Brien.iso", path: "C:\\a\\O'Brien.iso", sha256: 'AB12', size: 7, deadline: 60
    )

    assert_includes script, "::Create('http://x/O''Brien.iso')"
  end

  # --- the attach compound (path and template literals) ----------------------

  def test_the_attach_media_path_escapes_quotes
    path = "C:\\VMs\\it#{CURLY}s.iso"
    script = Fog::Hyperv::Utils::BootOrder.build_attach_script(path: path)

    assert_includes script, "$DVD | Set-VMDvdDrive -Path '#{doubled(path)}'"
  end

  def test_the_attach_secure_boot_template_escapes_quotes
    template = "Custom#{CURLY}Template"
    script = Fog::Hyperv::Utils::BootOrder.build_attach_script(path: 'C:\\VMs\\x.iso',
                                                               secure_boot_template: template)

    assert_includes script, "Set-VMFirmware -SecureBootTemplate '#{doubled(template)}'"
  end

  # --- the cmdlet option map (every run_cmd call rides this) ----------------

  def test_the_option_map_json_escapes_quotes_on_the_ps5_path
    lines = Fog::Hyperv::Utils::Powershell.build_call('Get-VM', { name: "web#{CURLY}1" }, _ps_version: 5)
    carrier = lines.find { |l| l.include?('$FogJsonObject = ') }

    refute_nil carrier, 'the PS 5 branch carries the option map as a JSON literal'
    json = Fog::JSON.encode('Name' => "web#{CURLY}1")

    assert_includes carrier, "$FogJsonObject = '#{doubled(json)}'"
  end

  def test_the_option_map_json_escapes_quotes_on_the_ps6_path
    lines = Fog::Hyperv::Utils::Powershell.build_call('Get-VM', { name: "O'Brien" }, _ps_version: 6)
    carrier = lines.find { |l| l.include?('ConvertFrom-Json -AsHashtable') }

    json = Fog::JSON.encode('Name' => "O'Brien")

    assert_includes carrier, "ConvertFrom-Json -AsHashtable '#{doubled(json)}'"
  end

  def test_the_option_map_of_quote_free_arguments_is_byte_for_byte_what_it_was
    # The escape must be invisible except where a quote actually appears —
    # this is what makes the change safe under every existing caller.
    lines = Fog::Hyperv::Utils::Powershell.build_call('Get-VM', { path: 'C:\VMs' }, _ps_version: 5)
    carrier = lines.find { |l| l.include?('$FogJsonObject = ') }

    json = Fog::JSON.encode('Path' => 'C:\VMs')

    assert_includes carrier, "$FogJsonObject = '#{json}'"
  end

  # --- the _by_id pipeline filter --------------------------------------------

  def test_the_by_id_filter_doubles_quotes_before_embedding
    @client.run_cmd('Get-VMHardDiskDrive', vmid: 'x', _by_id: "a#{CURLY}b'O")

    # the shell's opening (the settings run) is the one extra run W1 adds;
    # the command itself still costs exactly one
    script_runs = @shell.runs.reject { |run| run == Fog::Hyperv::Utils::WinrmExecution::SHELL_SETTINGS }

    assert_equal 1, script_runs.size
    assert_includes script_runs.first, "Where-Object {$_.id -eq 'a#{CURLY}#{CURLY}b''O'}"
  end

  # --- the cluster-role name gate and filter ---------------------------------

  def test_role_names_carrying_typographic_quotes_are_refused
    ["web#{CURLY}1", "left\u2018", "low\u201A", "rev\u201B"].each do |bad|
      assert_raises(Fog::Hyperv::Errors::InvalidRoleIdentifier, "expected #{bad.inspect} to be refused") do
        Fog::Hyperv::Utils::ClusterRole.validate_role_name!(bad, 'req')
      end
    end
  end

  def test_the_role_read_script_refuses_a_name_the_gate_now_bans
    assert_raises(Fog::Hyperv::Errors::InvalidRoleIdentifier) do
      Fog::Hyperv::Utils::ClusterRole.build_read_script(vm_id: nil, name: "Web#{CURLY}1")
    end
  end

  # The -Name literal the builder renders for a gate-legal name must be the
  # bytes it always was: the escape the site now rides is invisible except
  # where a quote actually appears, and the gate has always kept quotes out
  # of names entirely (the doubling inside the builder is defense-in-depth,
  # covered by the primitive's own tests).
  def test_the_role_filter_renders_gate_legal_names_byte_for_byte
    script = Fog::Hyperv::Utils::ClusterRole.build_read_script(vm_id: nil, name: 'Virtual Machine web 01')

    assert_includes script, "-Name 'Virtual Machine web 01'"
  end
end
