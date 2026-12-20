# frozen_string_literal: true

module Fog::Attributes
  # Fog attribute type for handling DateTime values from PowerShell
  class Hypervdatetime < Fog::Attributes::Default
    # Parses PowerShell DateTime wire forms (Numeric ms, /Date(ms)/, Hash, ISO-8601).
    # Type checks are ::Numeric/::String/::Hash so Fog::Attributes types do not shadow them.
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
