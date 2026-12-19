# frozen_string_literal: true

module Fog::Attributes
  # Turns one PowerShell enum answer, a number or a name, into its symbol.
  module HypervenumCast
    def self.cast(values, value)
      return from_number(values, value) if value.is_a?(::Numeric)

      names = values.is_a?(::Hash) ? values.keys : values
      symbol = value.to_s.to_sym
      return symbol if names.include?(symbol)

      raise Fog::Hyperv::Errors::ServiceError, "#{symbol.inspect} is not one of #{names}"
    end

    def self.from_number(values, number)
      if values.is_a?(::Array)
        return values[number] if number >= 0 && number < values.length

        raise Fog::Hyperv::Errors::ServiceError, "#{number} is not in the range (0..#{values.length - 1})"
      end
      return values.key(number) if values.value?(number)

      raise Fog::Hyperv::Errors::ServiceError, "#{number} is not one of #{values.values}"
    end
    private_class_method :from_number
  end
end
