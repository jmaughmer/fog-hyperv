# frozen_string_literal: true

require 'fog/json'
require 'fog/hyperv/utils/ps_quote'

module Fog::Hyperv::Utils::Powershell
  # Build a Powershell option map from a set of keyword arguments
  # @param _optmap_name [String] the name of the option map to generate
  # @param _ps_version [Integer] the major version of PowerShell to generate the option map for
  # @param options [Hash] the options to convert into a PowerShell option map
  def self.build_optmap(_optmap_name: 'FogArgs', _ps_version: 5, **_options)
    ps_opts = Fog::Hyperv.camelize(_options)
    # The payload is JSON, which escapes everything EXCEPT the quote characters
    # this embedding rides — PsQuote carries the escape rules.
    json = Fog::Hyperv::Utils::PsQuote.escape(Fog::JSON.encode(ps_opts))
    if _ps_version >= 6
      ["$#{_optmap_name} = ConvertFrom-Json -AsHashtable '#{json}'"]
    else
      [
        [
          "$FogJsonObject = '#{json}'",
          '$FogJsonParameters = ConvertFrom-Json -InputObject $FogJsonObject',
          "$#{_optmap_name} = @{}",
          "$FogJsonParameters.psobject.properties | Foreach { $#{_optmap_name}[$_.Name] = $_.Value }"
        ].join('; ')
      ]
    end
  end

  # Build a Powershell cmdlet call
  # @param cmdlet [String] the PowerShell cmdlet to call
  # @param args [Hash] the argument to call the cmdlet with
  # @param _ps_version [Integer] the major version of PowerShell the call is being made for
  #
  # @example Running a simple cmdlet
  #   build_call 'Get-VM', { name: 'example VM' }, _ps_version: 7
  #   => "$Fogwozmqayrgsyd = ConvertFrom-Json -AsHashtable '{"Name": "example VM"}\nGet-VM @Fogwozmqayrgsyd"
  def self.build_call(cmdlet, args = {}, _ps_version: 5)
    return [cmdlet.gsub('@Args', '')].flatten if args.empty?

    id = (cmdlet.hash ^ args.hash).abs.to_s(36)
    optmap = "Fog#{id}"

    commands = []
    commands += build_optmap(_optmap_name: optmap, _ps_version: _ps_version, **args)
    commands << if cmdlet.include? '@Args'
                  cmdlet.gsub('@Args', "@#{optmap}")
                else
                  "#{cmdlet} @#{optmap}"
                end
    commands
  end
end
