# frozen_string_literal: true

require 'test_helper'

# Get-VM's parameter sets are Name and Id — there is no -VMId, and no alias
# that binds it. A Get-VM site that asks for one fails on the host, rides the
# script's own catch, and every caller then falls back to lazy per-attribute
# reads: the batch or shell it bought is wasted on a typo. The display summary
# shipped exactly that bug while its own test pinned the wrong shape, so the
# suite never caught it. This scan is the guard the pinned shape could not be:
# every PowerShell template in the gem — rendered or inline — may only ask
# Get-VM by parameters the cmdlet actually answers to. Other -VMId cmdlets
# (Update-ClusterVirtualMachineConfiguration, Get-ClusterGroup) are not Get-VM
# and are not this scan's business.
class UnitGetVmParameterSitesTest < Minitest::Test
  LIB = File.expand_path('../../../lib/fog/hyperv', __dir__)
  ALLOWED = %w[Id Name].freeze

  def test_every_get_vm_site_in_the_gem_uses_a_parameter_that_exists
    offenders = []
    sites = 0

    Dir.glob(File.join(LIB, '**', '*.rb')).each do |path|
      site = path.delete_prefix("#{LIB}#{File::SEPARATOR}")
      File.read(path).scan(/get-vm\s+-(\w+)/i).each do |(param)|
        sites += 1
        next if ALLOWED.any? { |allowed| allowed.casecmp?(param) }

        offenders << "#{site}: Get-VM -#{param}"
      end
    end

    assert_operator sites, :>, 0,
                    'the scan found no Get-VM sites at all — the pattern has rotted, not the code'
    assert_empty offenders,
                 'Get-VM answers only -Name and -Id; these sites name parameters it does not have'
  end
end
