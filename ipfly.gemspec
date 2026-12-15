# frozen_string_literal: true

Gem::Specification.new do |spec|
  spec.name = 'ipfly'
  spec.version = File.read(File.join(__dir__, 'ipfly_sdk.rb'))[/^  VERSION = '([^']+)'/, 1]
  spec.summary = 'IPFly IP geolocation client for Ruby and Rails'
  spec.description = 'Look up IPv4 and IPv6 addresses with IPFly. Includes caching, retries, bounded batch lookups and time zone, country and network data.'
  spec.authors = ['IPFly']
  spec.homepage = 'https://ipfly.world/sdk/ruby'
  spec.license = 'MIT'
  spec.required_ruby_version = '>= 2.7'
  spec.files = %w[lib/ipfly.rb ipfly_sdk.rb README.md LICENSE]
  spec.metadata = {
    'source_code_uri' => 'https://github.com/ipflyworld/geolocation-ruby',
    'documentation_uri' => spec.homepage,
    'bug_tracker_uri' => 'https://github.com/ipflyworld/geolocation-ruby/issues',
    'allowed_push_host' => 'https://rubygems.org',
    'rubygems_mfa_required' => 'true'
  }
end
