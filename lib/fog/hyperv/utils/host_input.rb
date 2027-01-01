# frozen_string_literal: true

require 'uri'

module Fog
  module Hyperv
    module Utils
      # The rule every HOST-shaped input is checked against, as pure functions with
      # no connection to consult: the rule has exactly one owner, shared by the
      # endpoint-composing option and the gate in front of the connection cache.
      # The shape is an allowlist, so nothing a shell or URI reads as special fits.
      module HostInput
        module_function

        MAX_HOST_LENGTH = 253

        # Letters, digits, dots, hyphens and underscores — IPv4 and bracketed IPv6 included.
        SAFE_HOST_SHAPE = /\A(?:\[[0-9A-Fa-f:]+\]|[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9])?)\z/

        def valid_host_input?(value)
          value.is_a?(String) &&
            !value.empty? &&
            value.length <= MAX_HOST_LENGTH &&
            SAFE_HOST_SHAPE.match?(value)
        end

        # An IP literal — dotted-quad IPv4, or a bracketed IPv6 the way a URI's
        # host carries it. Domain-suffix or short-name logic against an IP is a
        # category error: $env:COMPUTERNAME is never an IP, and "51.100.10" is
        # no one's domain.
        IP_LITERAL_SHAPE = /\A(?:\[[0-9A-Fa-f:]+\]|[0-9]{1,3}(?:\.[0-9]{1,3}){3})\z/

        def ip_literal?(value)
          value.is_a?(String) && IP_LITERAL_SHAPE.match?(value)
        end

        # The ONE parser for a host:port entry, IPv6-bracket-aware: a colon
        # inside a bracketed literal is part of the ADDRESS, not a separator.
        # Answers [host, port] — brackets kept as written, the port nil when
        # absent; nothing is validated here, the caller validates its pieces.
        def split_host_port(entry)
          value = entry.to_s.strip
          return [value, nil] if value.empty?

          if value.start_with?('[')
            closing = value.index(']')
            if closing
              host = value[0..closing]
              rest = value[(closing + 1)..].to_s
              return [host, rest.empty? ? nil : rest.delete_prefix(':')] if rest.empty? || rest.start_with?(':')
            end
          end

          host, port = value.split(':', 2)
          [host, port]
        end

        # One host name, returned as given; the value is quoted, never interpolated.
        def validate_host_input!(value, request)
          return value if valid_host_input?(value)

          raise Fog::Hyperv::Errors::InvalidHostInput,
                "#{request} takes one host name or address and got #{value.inspect}: letters, digits, " \
                'dots, hyphens and underscores (or a bracketed IPv6 literal), up to 253 characters, and nothing ' \
                'a shell or a URI reads as special'
        end

        # One WinRM endpoint, returned as given: http or https, a valid host, and a
        # host-qualified name on https unless ssl_verify: false.
        def validate_endpoint!(value, request, ssl_verify: true)
          unless value.is_a?(String)
            raise Fog::Hyperv::Errors::InvalidHostInput,
                  "#{request} takes one endpoint URL and got #{value.inspect}"
          end

          uri = begin
            URI.parse(value)
          rescue URI::Error
            raise Fog::Hyperv::Errors::InvalidHostInput,
                  "#{request} got #{value.inspect}, which is not a URL a WinRM endpoint can be"
          end

          unless uri.userinfo.nil?
            raise Fog::Hyperv::Errors::InvalidHostInput,
                  "#{request} got an endpoint with URL credentials; use hyperv_username and hyperv_password"
          end

          scheme = uri.scheme.to_s
          unless scheme.casecmp('http').zero? || scheme.casecmp('https').zero?
            raise Fog::Hyperv::Errors::InvalidHostInput,
                  "#{request} got #{value.inspect}: a WinRM listener answers on http or https, " \
                  'and the authentication transport is set by hyperv_transport, not by the scheme'
          end

          host = uri.host
          if host.nil? || host.empty?
            raise Fog::Hyperv::Errors::InvalidHostInput,
                  "#{request} got #{value.inspect}, which names no host to connect to"
          end
          validate_host_input!(host, "#{request} host (in #{value.inspect})")

          bracketed_ip = host.start_with?('[') && host.end_with?(']')
          if scheme.casecmp('https').zero? && !host.include?('.') && !bracketed_ip && ssl_verify
            raise Fog::Hyperv::Errors::InvalidHostInput,
                  "#{request} got #{value.inspect}: an unqualified host on https carries no certificate " \
                  'subject and no Kerberos service principal that means what it says — name the machine ' \
                  'the way it is named in its own certificate'
          end

          value
        end
      end
    end
  end
end
