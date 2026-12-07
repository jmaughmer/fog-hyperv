# frozen_string_literal: true

require 'test_helper'

# Every autoload registration in hyperv.rb must be able to fire: the constant
# the key names has to be the one the target file defines. The verb split
# registered boot_order_attach.rb behind a key no code ever referenced while
# the file reopened BootOrder under its own name — the autoload never fired,
# the attach half's methods were absent at runtime, and the suite stayed green
# only because a sibling test file required the file directly and load order
# masked the gap. This audits the table against the files on disk so a split
# cannot repeat that class of failure.
class UnitAutoloadSurfaceTest < Minitest::Test
  MAIN = File.expand_path('../../../lib/fog/hyperv.rb', __dir__).freeze

  # Files that define no constant of their own key are a decision, not an
  # accident: a reopening file must be reached through the module it reopens,
  # never through an autoload keyed to a name nothing references. With the
  # list empty, recording it HERE is what makes the audit a policy statement.
  KNOWN_EXEMPT = {}.freeze

  # [scope, key, path] triples. Scope is the module path the registration
  # sits in: autoload is scoped, and two modules may each register their own
  # Collection. Paths carry the .rb suffix or not, exactly as hyperv.rb
  # states them; the suffix is normalised away here.
  #
  # Scope tracking only follows module blocks — class ends always sit deeper
  # than the module enclosing them and so can never pop it, and one-line
  # module/class definitions never open a scope at all.
  def registrations
    scope_stack = []
    File.read(MAIN).each_line.filter_map do |line|
      column = line[/\A */].length
      if (m = line.match(/\A(\s*)module\s+([\w:]+)/))
        scope_stack.push([column, m[2]]) unless line =~ /;\s*end/
        next
      end
      if line =~ /\A\s*end\s*\z/
        scope_stack.pop while scope_stack.any? && scope_stack.last[0] > column
        scope_stack.pop if scope_stack.any? && scope_stack.last[0] == column
        next
      end
      if (m = line.match(/^\s*autoload\s+:(\w+),\s*File\.expand_path\('([^']+)'/))
        [scope_stack.map(&:last).join('::'), m[1].to_sym, m[2].sub(/\.rb\z/, '')]
      end
    end
  end

  # The constants a file declares itself, including the scoped
  # `module Fog::Hyperv::Utils::Name` form (last segment is the name).
  # scan with groups answers one array per match even for a single group.
  def constants_defined_by(path)
    File.read(path).scan(/^\s*(?:module|class)\s+([\w:]+)/)
          .map { |(name)| name.split('::').last }
          .uniq
  end

  def test_keys_are_unique_within_their_scope
    pairs = registrations.map { |scope, key, _path| [scope, key] }
    assert_equal pairs.length, pairs.uniq.length,
                 'hyperv.rb registers one constant twice inside one scope'
  end

  def test_every_key_names_a_constant_its_file_defines
    registrations.each do |scope, key, path|
      next if KNOWN_EXEMPT.key?([scope, key])

      file = File.expand_path("#{path}.rb", File.dirname(MAIN))
      assert File.exist?(file), "autoload #{scope}::#{key} points at a file that does not exist: #{path}"
      defined_names = constants_defined_by(file)
      assert_includes defined_names, key.to_s,
                      "autoload #{scope}::#{key} <- #{File.basename(file)} defines only #{defined_names.sort.join(', ')}"
    end
  end

  def test_the_exempt_list_stays_empty_unless_a_reopening_file_is_a_decision
    assert_empty KNOWN_EXEMPT,
                 'an exempt autoload key must be justified in a comment above, or the file should define its own constant'
  end
end
