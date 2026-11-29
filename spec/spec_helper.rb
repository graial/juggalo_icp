# frozen_string_literal: true

require_relative "../lib/ruby_wasm_ic_rack"

RSpec.configure do |config|
  config.disable_monkey_patching!
  config.expect_with(:rspec) { |c| c.syntax = :expect }
end
