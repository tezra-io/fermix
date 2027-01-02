# capture_log: passing tests stay silent (failure-path tests log error/warning
# lines that CI renders as a wall of red); a failing test still prints its log.
#
# assert_receive_timeout: see apps/fermix_core/test/test_helper.exs for why the
# 100 ms default is not this repo's bound for a message-arrival assertion.
#
# Shared fakes of this app's own seams live under test/support/ as `*_helper.exs`
# (which `mix test` neither loads as tests nor warns about) and are loaded
# here, before any test module that names them is compiled.
Code.require_file("support/imessage_fake_helper.exs", __DIR__)
Code.require_file("support/attestation_chain_helper.exs", __DIR__)
Code.require_file("support/app_attest_helper.exs", __DIR__)
Code.require_file("support/session_driver_helper.exs", __DIR__)
Code.require_file("support/desktop_rail_helper.exs", __DIR__)
Code.require_file("support/home_move_helper.exs", __DIR__)
Code.require_file("support/desktop_family_host_helper.exs", __DIR__)
Code.require_file("support/two_engines_helper.exs", __DIR__)
Code.require_file("support/accessory_transport_helper.exs", __DIR__)
Code.require_file("support/accessory_sim_helper.exs", __DIR__)
Code.require_file("support/accessory_case_helper.exs", __DIR__)
Code.require_file("support/accessory_engine_helper.exs", __DIR__)
Code.require_file("support/accessory_pty_helper.exs", __DIR__)
Code.require_file("support/web_push_decrypt_helper.exs", __DIR__)
Code.require_file("support/album_buffer_helper.exs", __DIR__)
Code.require_file("support/phones_served_helper.exs", __DIR__)

# `iroh_end_to_end` runs the real fermix-iroh helper and needs it built: opt in
# with `--only iroh_end_to_end` (see `Mobile.Iroh.EndToEndTest`).
# SlowTests: see fermix_core's test_helper.exs.
ExUnit.start(
  capture_log: true,
  assert_receive_timeout: 2_000,
  exclude: [:iroh_end_to_end],
  formatters: [ExUnit.CLIFormatter, FermixTestSupport.SlowTests]
)

# Every database a test opens on a new path starts as a copy of one migrated
# template: see FermixTestSupport.StoreTemplates.
FermixTestSupport.StoreTemplates.install!()
