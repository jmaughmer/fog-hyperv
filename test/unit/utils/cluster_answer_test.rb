# frozen_string_literal: true

require 'test_helper'

# Four requests read their answer here, so one gap would be four.
class UnitClusterAnswerTest < Minitest::Test
  Answer = Fog::Hyperv::Utils::ClusterAnswer
  Errors = Fog::Hyperv::Errors

  def test_an_answer_that_names_its_cluster_is_decoded
    assert_equal 'cluster-1', Answer.decode!('{"clusterName": "cluster-1"}', 'the read')[:cluster_name]
  end

  def test_every_unreadable_answer_names_the_request_and_raises_its_error
    ['', " \r\n", 'WARNING: no module', '[]', '"text"', '{}', '{"clusterName": " "}'].each do |stdout|
      error = assert_raises(Errors::RoleReadUninterpretable, stdout.inspect) { Answer.decode!(stdout, 'the read') }
      assert_includes error.message, 'the read'
      assert_raises(Errors::ClusterCapacityUninterpretable, stdout.inspect) do
        Answer.decode!(stdout, 'the read', Errors::ClusterCapacityUninterpretable)
      end
    end
  end

  # Every script that changes a role must check all four facts before its change.
  def test_the_three_writes_check_the_role_before_they_change_it
    id = '416e49fd-28dd-413c-9743-aa3e69e4807d'
    utils = Fog::Hyperv::Utils
    { utils::ClusterRoleFailback.build_failback_script(id: id, enabled: true) => '$group.AutoFailbackType =',
      utils::ClusterRoleOwners.build_owner_nodes_script(id: id, owner_nodes: ['node1']) => 'Set-ClusterOwnerNode',
      utils::ClusterRole.build_role_removal_body(id) => 'Remove-ClusterGroup' }.each do |script, change|
      ['$groups.Count -ne 1', "GroupType -ne 'VirtualMachine'", "$resolvedId -eq ''", '$resolvedId -ine '].each do |check|
        assert_operator script.index(check), :<, script.index(change), "#{check} before #{change}"
      end
    end
  end
end
