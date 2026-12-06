# frozen_string_literal: true

module Fog::Attributes
  # Fog attribute type for handling enums from PowerShell,
  # where the value might be a number or string depending on the context
  class Hypervenum < Default
    attr_reader :values

    def initialize(model, name, options)
      @values = options.fetch(:values)

      raise Fog::Hyperv::Errors::ServiceError, "#{values} is not a valid array or hash" \
        unless %w[Array Hash].include?(values.class.to_s)

      super
    end

    private

    # rubocop:disable Style/DocumentDynamicEvalDefinition -- Reporting false positive

    def ensure_value_getter
      return if model.private_method_defined?(:"#{name}_values")

      # The frozen map is allocated once at definition time and captured by
      # the closure: every read of <name>_values answers the same object
      # instead of allocating and freezing a fresh copy on every call.
      values = @values.freeze
      model.define_method(:"#{name}_values") { values }
      model.send(:private, :"#{name}_values")
    end

    def create_setter
      ensure_value_getter

      model.class_eval <<-SETTER, __FILE__, __LINE__ + 1
        # def <name>=: numeric input indexes Array values or must be a Hash
        # value (stored as its key); nil clears; anything else must name one
        # of the enum's symbols and is stored as the symbol.
        def #{name}=(new_value)
          _values = #{name}_values
          if new_value.is_a?(Numeric)
            # TODO: Better way to do class comparison in generated code
            if _values.class.to_s == 'Array'
              raise Fog::Hyperv::Errors::ServiceError, "\#{new_value} is not in the range (0..\#{_values.length - 1})" \
                unless new_value >= 0 && new_value < _values.length
              attributes[:#{name}] = _values[new_value]
            elsif _values.class.to_s == 'Hash'
              raise Fog::Hyperv::Errors::ServiceError, "\#{new_value} is not one of \#{_values.values}" \
                unless _values.values.include? new_value
              attributes[:#{name}] = _values.key(new_value)
            end
          elsif new_value.nil?
            attributes[:#{name}] = nil
          else
            new_value = new_value.to_s.to_sym unless new_value.is_a? Symbol
            # Ensure values is the array of enum symbols
            _values = (_values.is_a?(Hash) ? _values.keys : _values)
            raise Fog::Hyperv::Errors::ServiceError, "\#{new_value.inspect} is not one of \#{_values}" \
              unless _values.include? new_value
            attributes[:#{name}] = new_value
          end
        end
      SETTER
    end

    def create_getter
      ensure_value_getter

      model.class_eval <<-GETTER_NUM, __FILE__, __LINE__ + 1
        # def <name>_num: the numeric value — a number passes through, a symbol
        # maps through the values (Hash lookup or Array index), nil answers nil.
        def #{name}_num
          _values = #{name}_values
          _value = attributes[:#{name}]

          return nil if _value.nil?
          if _value.is_a?(Numeric)
            _value
          else
            if _values.is_a?(Hash)
              _values.send(:[], _value)
            else
              _values.index(_value)
            end
          end
        end
      GETTER_NUM

      super
    end
    # rubocop:enable Style/DocumentDynamicEvalDefinition
  end
end
