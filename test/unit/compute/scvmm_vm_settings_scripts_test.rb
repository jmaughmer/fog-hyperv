# frozen_string_literal: true

require 'test_helper'
require 'support/recording_client'
%w[new_scvmm_vm set_scvmm_vm finish_scvmm_vm].each { |name| require "fog/hyperv/compute/requests/#{name}" }

# The exact settings create, set and finish send. The three differ on purpose:
# a create must turn dynamic memory on before it may name bounds, an edit that
# does not name the flag leaves it alone, and finish writes only what differs.
class UnitScvmmVmSettingsScriptsTest < Minitest::Test
  ID = '11111111-2222-3333-4444-555555555555'
  BOUNDS = { memory_minimum: '512', memory_maximum: 4096 }.freeze
  BOUND_ARGS = '-DynamicMemoryMinimumMB 512 -DynamicMemoryMaximumMB 4096'

  class Client < TestSupport::RecordingClient
    attr_reader :script

    def run_scvmm_script(body, **)
      @script = body
      { vm: {}, steps: [], completed: true }
    end
  end

  def setup
    @client = Client.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
  end

  # The arguments after the machine's own, without the asynchronous tail.
  def create(**settings)
    @client.new_scvmm_vm(name: 'vm1', vm_host: 'h1', path: 'C:\VMs', **settings)
    @client.script[/New-SCVirtualMachine -Name .*?-VMMServer \$script:FogVmmServer ?(.*?) ?-RunAsynchronously/, 1]
           .sub(/ ?-VMHost 'h1' -Path 'C:\\VMs'/, '')
  end

  def set(**settings)
    @client.set_scvmm_vm(id: ID, **settings)
    @client.script[/^\$fogSet = Set-SCVirtualMachine -VM \$fogVM (.*)$/, 1].to_s
  end

  def finish(**settings)
    @client.finish_scvmm_vm(id: ID, **settings)
    @client.script.scan(/^if \(.* -ne (.*)\) \{ \$fogSplat\['(\w+)'\] = \1 \}$/).map { |value, name| "-#{name} #{value}" }.join(' ')
  end

  def test_the_memory_bounds_follow_the_verb
    { true => ["-DynamicMemoryEnabled $true #{BOUND_ARGS}"] * 3,
      false => ['-DynamicMemoryEnabled $false'] * 3,
      nil => ['', BOUND_ARGS, BOUND_ARGS] }.each do |flag, expected|
      named = { dynamic_memory_enabled: flag, **BOUNDS }

      assert_equal expected, [create(**named), set(**named), finish(**named)], "dynamic memory #{flag.inspect}"
    end
  end

  def test_the_other_settings_keep_their_order_and_form
    assert_equal "-SecureBootTemplate 'MicrosoftWindows' -SecureBootEnabled $true -TPMEnabled $true -Description '' " \
                 '-MemoryMB 2048 -CPUCount 4 -Generation 2',
                 create(secure_boot_template: 'MicrosoftWindows', secure_boot_enabled: true, tpm_enabled: true,
                        description: '', memory: '2048', cpu_count: 4, generation: '2')
    assert_equal "-Name 'o''x' -Description '' -MemoryMB 2048 -CPUCount 4 -Cloud $fogCloud -SecureBootEnabled $false " \
                 '-TPMEnabled $false -HighlyAvailable $true -ClusterPreferredOwner $fogOwners',
                 set(name: "o'x", description: '', memory: '2048', cpu_count: 4, cloud: 'c', secure_boot_enabled: false,
                     tpm_enabled: false, highly_available: true, preferred_owners: ['n2', ' ', 'n1 '])
    assert_equal '-HighlyAvailable $false -TPMEnabled $true', finish(highly_available: false, tpm_enabled: true)
  end

  # Finish must stay repeatable: a finished machine runs, and nothing differs.
  def test_finish_checks_the_machine_only_inside_the_difference
    finish(tpm_enabled: true)
    step = @client.script[/Fog-Step 'post_create_settings'.*?^Fog-Step/m]

    assert_operator step.index('$fogSplat.Count -gt 0'), :<, step.index("-notmatch 'Off|Stopped'")
    assert_operator step.index("ContainsKey('TPMEnabled')"), :<, step.index("-notcontains 'TPMEnabled'")
  end

  def test_a_create_without_a_template_sends_no_tpm_it_does_not_want
    assert_equal '', create(tpm_enabled: false)
    refute_includes @client.script, 'TPM is not supported'
  end

  def test_a_value_that_is_not_what_it_says_is_refused_by_every_verb
    { dynamic_memory_enabled: 'true', tpm_enabled: '1', memory_minimum: '1.5' }.each do |name, value|
      %i[create set finish].each do |verb|
        error = assert_raises(ArgumentError, "#{verb} #{name}") { send(verb, name => value) }
        assert_includes error.message, name.to_s
      end
    end
  end
end
