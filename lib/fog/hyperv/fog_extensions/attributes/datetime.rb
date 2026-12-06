# frozen_string_literal: true

module Fog::Attributes
  # Fog attribute type for handling DateTime values from PowerShell
  class Hypervdatetime < Fog::Attributes::Default
    # The wire forms a host answers a DateTime in, dispatched by explicit type
    # and shape — never by respond_to?(:to_i), which Ruby 3.4+ answers true
    # for every String (String#to_i is core there) and misrouted the long
    # form into the epoch branch:
    #
    #   nil                 -> nil
    #   Numeric             -> epoch milliseconds
    #   /Date(-?123)/       -> epoch milliseconds, signed (the PS 5.1
    #                          JavaScriptSerializer form)
    #   Hash                -> a PS DateTime object that survived as a Hash,
    #                          uncamelized to :date_time or :value; parse
    #                          what it carries, nil if it carries neither
    #   other String        -> ISO-8601 and friends (PS 7), via Fog::Time.parse
    #
    # The type checks are fully qualified: inside Fog::Attributes a bare
    # String/Hash/Numeric resolves to the attribute TYPE of that name, not
    # the Ruby class.
    def self.parse(value)
      return nil if value.nil?
      return Fog::Time.at(value / 1000.0) if value.is_a?(::Numeric)
      return parse(value[:date_time] || value[:value]) if value.is_a?(::Hash)

      if value.is_a?(::String)
        epoch = value[/Date\((-?\d+)\)/, 1]
        return epoch ? Fog::Time.at(epoch.to_i / 1000.0) : Fog::Time.parse(value)
      end

      Fog::Time.parse(value.to_s)
    end

    private

    # rubocop:disable Style/DocumentDynamicEvalDefinition

    def create_setter
      model.class_eval <<-SETTER, __FILE__, __LINE__ + 1
        def #{name}=(new_#{name})
          attributes[:#{name}] = Fog::Attributes::Hypervdatetime.parse(new_#{name})
        end
      SETTER
    end
    # rubocop:enable Style/DocumentDynamicEvalDefinition
  end
end
