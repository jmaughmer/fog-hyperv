# frozen_string_literal: true

require 'test_helper'

# endpoint_domain answers the domain suffix a configured endpoint carries —
# its own comment has always said "nil for IP or unqualified", but the code
# took the part after the first dot for ANY dotted host: an IPv4 endpoint
# answered "51.100.10", and host_matches? then matched node names against
# that fragment ("198" matched 198.51.100.10). An IP carries no domain and
# answers for no one's short name.
class UnitEndpointDomainTest < Minitest::Test
  # Real connects on initialize; connect is stubbed so the endpoint option
  # rides without a machine.
  class EndpointClient < Fog::Hyperv::Compute::Real
    def connect(_endpoint = nil)
      @connection = Struct.new(:logger).new(Struct.new(:level).new(nil))
    end
  end

  def client_for(endpoint)
    EndpointClient.new(hyperv_endpoint: endpoint, hyperv_username: 'u', hyperv_password: 'p')
  end

  # The resolution names these two methods as the test targets; they are
  # Real internals (private), so the probe reaches them by name.
  def endpoint_domain(client)
    client.send(:endpoint_domain)
  end

  def host_matches(client, wanted, registered_host)
    client.send(:host_matches?, wanted, registered_host)
  end

  def test_an_ipv4_endpoint_carries_no_domain
    assert_nil endpoint_domain(client_for('http://198.51.100.10:5985/wsman'))
  end

  def test_a_bracketed_ipv6_endpoint_carries_no_domain
    assert_nil endpoint_domain(client_for('http://[2001:db8::1]:5985/wsman'))
  end

  def test_a_host_qualified_endpoint_carries_its_suffix
    assert_equal 'example.com', endpoint_domain(client_for('http://hv01.example.com:5985/wsman'))
  end

  def test_an_unqualified_endpoint_carries_no_domain
    assert_nil endpoint_domain(client_for('http://hv01:5985/wsman'))
  end

  def test_an_ip_address_matches_no_short_name
    client = client_for('http://198.51.100.10:5985/wsman')

    refute host_matches(client, '198', '198.51.100.10'),
           "a dotted-quad is no one's short name"
    assert host_matches(client, 'hv01', 'hv01.example.com'),
           'the dotless name still addresses a registered host'
    refute host_matches(client, 'com', 'hv01.example.com')
  end
end
