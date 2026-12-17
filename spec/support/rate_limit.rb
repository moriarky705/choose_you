# frozen_string_literal: true

RSpec.configure do |config|
  config.before(:each) do
    RoomsController::RATE_LIMIT_STORE.clear
  end
end
