require File.expand_path('lib/juggalo_icp/version', __dir__)

Gem::Specification.new do |spec|
  spec.name                  = 'juggalo_icp'
  spec.version               = JuggaloIcp::VERSION
  spec.authors               = ['graial']
  spec.email                 = ['graial@paglalayag.net']
  spec.summary               = 'Run rack and roda on the ruby.wasm build for IC!'
  spec.description           = 'Use this gem to run rack and roda on the ruby.wasm build for Internet Computer.'
  spec.homepage              = 'https://github.com/graial/juggalo_icp'
  spec.license               = 'MIT'
  spec.platform              = Gem::Platform::RUBY
  spec.required_ruby_version = '>= 3.3.3'
  spec.files = Dir["lib/**/*.rb", "exe/*", "LICENSE", "README.md", "CONTEXT.md"]
  spec.bindir = 'exe'
  spec.executables = ['juggalo_icp']
end