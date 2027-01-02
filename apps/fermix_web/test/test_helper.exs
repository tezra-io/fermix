# capture_log: passing tests stay silent (failure-path tests log error/warning
# lines that CI renders as a wall of red); a failing test still prints its log.
#
# assert_receive_timeout: see apps/fermix_core/test/test_helper.exs for why the
# 100 ms default is not this repo's bound for a message-arrival assertion.
# SlowTests: see fermix_core's test_helper.exs.
ExUnit.start(
  capture_log: true,
  assert_receive_timeout: 2_000,
  formatters: [ExUnit.CLIFormatter, FermixTestSupport.SlowTests]
)

# Every database a test opens on a new path starts as a copy of one migrated
# template: see FermixTestSupport.StoreTemplates.
FermixTestSupport.StoreTemplates.install!()
