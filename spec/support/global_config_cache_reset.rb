# Since upstream 4.21.0 (#16995) saving an InstallationConfig invalidates only its own
# GlobalConfig key, and only after the transaction commits. The test transaction rolls
# back without running that callback, so a value cached by one example (a blank
# BRAND_NAME, a disabled billing flag) stays in the MockRedis pool for the next ones,
# which then read a config their own setup never wrote. Before 4.21.0 any commit of any
# config cleared the whole cache, which hid this.
RSpec.configure do |config|
  config.before do
    GlobalConfig.clear_cache
  end
end
