# frozen_string_literal: true

require 'test_helper'

require_relative '../../support/recording_client'

require 'fog/hyperv/compute/requests/get_cluster'
require 'fog/hyperv/compute/requests/get_cluster_node'
require 'fog/hyperv/compute/requests/get_vm_host'
require 'fog/hyperv/compute/requests/get_vm_switch'
require 'fog/hyperv/compute/requests/get_vm_integration_service'
require 'fog/hyperv/compute/models/host'
require 'fog/hyperv/compute/models/switch'
require 'fog/hyperv/compute/models/integration_service'

# The parameter each read RIDES: a cmdlet parameter it has, a projection of
# the declared attributes, and an identifier folded into the one keyword the
# request renders — not splatted next to it to win or lose on Ruby's
# keyword-merge order.
class UnitRequestParameterPinsTest < Minitest::Test
  CLUSTER_ID = 'becc0c8a-6444-4df5-bcd8-585ebab46518'

  def client
    TestSupport::RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
                                     hyperv_username: 'test', hyperv_password: 'test')
  end

  # Get-VMHost accepts -ComputerName/-CimSession and nothing that selects a
  # NAME: the target machine IS the read (computer_name routes the shell, and
  # that machine answers about itself).
  def test_the_host_reload_names_no_machine_the_cmdlet_cannot_select
    rec = client
    rec.answer = {}
    host = Fog::Hyperv::Compute::Host.new(service: rec, name: 'hv01.example.com')

    host.reload

    _kind, cmd, options = rec.recorded_shells.first

    assert_equal 'Get-VMHost', cmd
    refute options.key?(:name), 'Get-VMHost has no -Name parameter: binding failed on every real host'
    assert_includes options[:_return_fields], :name, 'and the read projects the declared attributes'
  end

  # Clusters#get rides _by_id:, Cluster#reload rides id:. The request folds
  # both onto one keyword BEFORE the call, so neither shape can ride through
  # in options and collide with the explicit one — the winner of a duplicated
  # keyword was Ruby's merge order, not a contract.
  def test_the_cluster_lookup_folds_either_identifier_shape
    %i[id _by_id].each do |key|
      rec = client

      rec.get_cluster(key => CLUSTER_ID)

      _kind, cmd, options = rec.recorded_shells.first

      assert_equal 'Get-Cluster', cmd
      assert_equal CLUSTER_ID, options[:_by_id], "#{key}: the identifier rides the one filter keyword"
    end
  end

  def test_the_switch_and_service_reloads_project_their_declared_attributes
    rec = client
    rec.answer = {}
    sw = Fog::Hyperv::Compute::Switch.new(service: rec, id: 'sw-1', computer_name: 'hv01.example.com',
                                          name: 'vSwitch')

    sw.reload

    _kind, _cmd, options = rec.recorded_shells.first

    assert_includes options[:_return_fields], :name, 'a switch reload projects, like every sibling model'
  end

  def test_the_integration_service_reload_projects_too
    rec = client
    rec.answer = {}
    service = Fog::Hyperv::Compute::IntegrationService.new(service: rec, name: 'Guest Service Interface',
                                                           vm_id: 'VM-1', computer_name: 'hv01.example.com')

    service.reload

    _kind, commands, = rec.recorded_shells.first

    assert_includes commands.last.last[:_return_fields], :enabled
  end

  # Get-VMSwitch has a native -Id parameter set (alias SwitchId): a switch
  # lookup rides it instead of enumerating every switch on the host and
  # filtering after the cmdlet.
  def test_the_switch_lookup_rides_the_native_id_parameter
    rec = client

    rec.get_vm_switch(id: CLUSTER_ID)

    _kind, cmd, options = rec.recorded_shells.first

    assert_equal 'Get-VMSwitch', cmd
    assert_equal CLUSTER_ID, options[:id], 'the GUID rides the cmdlet parameter'
    refute options.key?(:_by_id), 'no post-cmdlet Where-Object decoration'
  end

  # Bare Get-ClusterNode queries the local cluster; the $Cluster = Get-Cluster
  # hop is only needed to filter by a cluster the caller already names.
  def test_the_cluster_node_listing_asks_the_local_cluster_directly
    rec = client

    rec.get_cluster_node(name: 'node-a')

    _kind, cmd, options = rec.recorded_shells.first

    assert_equal 'Get-ClusterNode', cmd, 'the bare listing is one cmdlet, not a pipe off Get-Cluster'
    assert_equal 'node-a', options[:name]
  end

  def test_a_cluster_named_node_lookup_still_filters_by_the_cluster
    rec = client

    rec.get_cluster_node(id: CLUSTER_ID, name: 'node-a')

    _kind, commands, = rec.recorded_shells.first

    assert_equal '$Cluster = Get-Cluster', commands.first.first
    assert_includes commands.first.last, :_by_id
  end
end
