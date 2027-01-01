# frozen_string_literal: true

require_relative 'lib/fog/hyperv/version'

Gem::Specification.new do |spec|
  spec.name          = 'fog-hyperv'
  spec.version       = Fog::Hyperv::VERSION
  spec.authors       = ['Alexander Olofsson']
  spec.email         = ['alexander.olofsson@liu.se']

  spec.summary       = 'Module for the `fog` gem to support Microsoft Hyper-V.'
  spec.description   = 'This library wraps Hyper-V in the `fog` concepts.'
  spec.homepage      = 'https://gitlab.liu.se/ITI/fog-hyperv'
  spec.license       = 'MIT'

  # The mock fixtures ship (the Mock reads them); the fixtures' own README is
  # repo documentation, not gem content.
  spec.files         = (Dir['lib/**/*'] -
                        Dir['lib/fog/hyperv/compute/requests/mock_files/README.md']) +
                       %w[LICENSE README.md]
  spec.require_paths = ['lib']

  spec.metadata['rubygems_mfa_required'] = 'true'
  spec.required_ruby_version = '>= 3.0'

  spec.add_dependency 'fog-core', '~> 2'
  # No tighter cap: Foreman's own bundle locks fog-json 1.5 (with json 2.x), and
  # Bundler 2.2 on Ruby 3.0 will not move a locked gem to add a plugin.
  spec.add_dependency 'fog-json', '~> 1'
  # fog-json up to 1.3 leaves json uncapped, and on Ruby < 3.2 the newest
  # installable multi_json (1.19) fails every decode on json 3.x. json 3 would
  # also conflict with rbvmomi2's `json ~> 2.3` in Foreman.
  spec.add_dependency 'json', '< 3'
  spec.add_dependency 'logging', '~> 2'
  spec.add_dependency 'winrm', '~> 2'

  spec.add_development_dependency 'minitest'
  spec.add_development_dependency 'minitest-mock'
  spec.add_development_dependency 'minitest-reporters', '>= 1.8.0'
  spec.add_development_dependency 'rake'
  # Pinned minor: the `# rubocop:disable-next` directives are statement-scoped
  # only on rubocop >= 1.90, and NewCops: enable makes the cop set version-sensitive.
  spec.add_development_dependency 'rubocop', '~> 1.93.0'
  spec.add_development_dependency 'rubocop-minitest', '~> 0.41.0'
  spec.add_development_dependency 'rubocop-rake', '~> 0.7.0'
end
