defmodule Fermix.CLI.SettingsCommandPhoneCallsTest do
  @moduledoc """
  `fermix settings secret set` and `secret clear` of a credential a phone
  call reads (M94 §12), end to end through the management router and the
  writer that holds it: refused with the hold's sentence while a call is in
  progress, stored value untouched, and through once the call has ended. And
  `phone-calls recovery` and `phone-calls confirm-ended`, the owner's way out
  of a call whose end is unconfirmed, each call's session named by the engine
  it ran on; and `show` and `set` of the engine that calls (M108 §09).

  The daemon here is the router itself, in this process, against a temporary
  FERMIX_HOME, the stub keychain and a ledger of the case's own
  (`PhoneCallGoldens.world/1`). Every name, number and credential is invented.
  """

  # async: false: the writes go through the one restart state and the settings
  # file of the FERMIX_HOME this case sets.
  use ExUnit.Case, async: false

  alias Fermix.CLI.SettingsCommand
  alias FermixCore.Management.Protocol
  alias FermixCore.Management.Router
  alias FermixCore.Management.Secrets
  alias FermixCore.PhoneCalls.Config
  alias FermixCore.PhoneCalls.Ledger
  alias FermixCore.Setup.RestartState
  alias FermixTestSupport.PhoneCallGoldens
  alias FermixTestSupport.PipedTerminal
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.SecretWriterStub

  @apps [:fermix_core, :fermix_channels]
  @key "sk-invented-openai-key"
  @new_key "sk-another-invented-key"
  @held "fermix settings secret set: A phone call is in progress and uses this key. Ask " <>
          "Fermix to stop the call, or let it end, then change the key.\n"

  setup do
    envs = for app <- @apps, do: {app, Application.get_all_env(app)}
    fermix_home = System.get_env("FERMIX_HOME")
    home = SafeRm.make_tmp_dir!("settings_command_phone_calls")

    Application.put_env(:fermix_core, :secret_writer, SecretWriterStub)
    SecretWriterStub.reset()
    System.put_env("FERMIX_HOME", home)

    for key <- [:providers, :realtime, :phone_calls],
        do: Application.put_env(:fermix_core, key, [])

    :ok = RestartState.record_persisted_baseline()

    on_exit(fn ->
      Enum.each(envs, fn {app, env} -> restore_all(app, env) end)
      SecretWriterStub.reset()

      case fermix_home do
        nil -> System.delete_env("FERMIX_HOME")
        value -> System.put_env("FERMIX_HOME", value)
      end

      SafeRm.rm_rf!(home)
      :ok = RestartState.record_persisted_baseline()
    end)

    assert {:ok, %{"present" => true}} = Secrets.set("openai_api_key", @key)
    %{world: PhoneCallGoldens.world(:in_progress)}
  end

  test "secret set is refused with the hold's sentence during a call, and stores after it",
       %{world: world} do
    assert run(["secret", "set", "openai_api_key", "--stdin"], world, @new_key) ==
             {1, "", @held}

    assert SecretWriterStub.get(:openai_api_key) == {:ok, @key}

    end_call!(world)

    assert {0, "Stored openai_api_key.\n" <> _restart, ""} =
             run(["secret", "set", "openai_api_key", "--stdin"], world, @new_key)

    assert SecretWriterStub.get(:openai_api_key) == {:ok, @new_key}
  end

  test "secret clear is refused during a call, and the key stays stored", %{world: world} do
    held = String.replace(@held, "secret set", "secret clear")
    assert run(["secret", "clear", "openai_api_key"], world) == {1, "", held}
    assert SecretWriterStub.get(:openai_api_key) == {:ok, @key}

    end_call!(world)

    assert {0, "Cleared openai_api_key.\n" <> _restart, ""} =
             run(["secret", "clear", "openai_api_key"], world)
  end

  test "the SpaceXAI key is stored during a call: no phone call reads it", %{world: world} do
    assert {0, "Stored xai_api_key.\n" <> _restart, ""} =
             run(["secret", "set", "xai_api_key", "--stdin"], world, "xai-invented-voice-key")

    assert SecretWriterStub.get(:xai_api_key) == {:ok, "xai-invented-voice-key"}
  end

  describe "an unresolved call" do
    test "recovery shows what is known, the steps at Telnyx and how to confirm it ended" do
      world = PhoneCallGoldens.world(:lost)
      lost = PhoneCallGoldens.ids().lost

      assert {0, out, ""} = run(["phone-calls", "recovery"], world)

      assert out =~
               "Whether the call was placed is unknown, because OpenAI never said."

      assert out =~ "Call: #{lost}\nCalled: Calloway Bistro +12125550101\n"
      assert out =~ "- In the Telnyx portal, end any call still active on your connection"

      assert out =~
               "Once your Telnyx portal shows it ended: fermix settings phone-calls " <>
                 "confirm-ended #{lost}\n"
    end

    # The session id is the call's on its own engine, so its line is named by
    # the engine the daemon says the call ran on: a Grok call's is Fermix's
    # own bridge id, and nothing in its view says OpenAI.
    test "recovery names each call's session by the engine it ran on" do
      grok = PhoneCallGoldens.world({:grok, :history})
      assert {0, out, ""} = run(["phone-calls", "recovery"], grok)

      assert out =~
               "Grok session: grok_bH7pZ4eN9qJ2wC6vL0tRsg\n" <>
                 "Telnyx call: 9c4e2a7b-1f86-4d3a-8e5b-6a0f3c2d1e94\n"

      refute out =~ "OpenAI"

      assert {0, gpt_live, ""} =
               run(["phone-calls", "recovery"], PhoneCallGoldens.world(:history))

      assert gpt_live =~ "GPT-Live session: sess_golden_3\n"
      refute gpt_live =~ "Telnyx call:"
    end

    # A daemon from before a call named its engine sends no `engine_name`:
    # the line then names no engine.
    test "recovery from a daemon that names no engine says Session" do
      assert {:ok, %{"calls" => [call]}} =
               Router.route(
                 %{
                   request_id: "req-1",
                   protocol_version: 2,
                   method: "phone_calls.recovery.get",
                   params: %{}
                 },
                 operation_opts: [phone_calls: PhoneCallGoldens.world(:history)]
               )

      older = fn "phone_calls.recovery.get", _params, _opts ->
        {:ok, %{"calls" => [Map.delete(call, "engine_name")]}}
      end

      assert {0, out, ""} = run_with(["phone-calls", "recovery"], older)
      assert out =~ "\nSession: sess_golden_3\n"
      refute out =~ "GPT-Live session"
    end

    test "confirm-ended frees its slot, and the recovery view is then empty" do
      world = PhoneCallGoldens.world(:lost)
      lost = PhoneCallGoldens.ids().lost

      assert run(["phone-calls", "confirm-ended", lost], world) ==
               {0,
                "Fermix marked the call ended on your word, so a new call may be placed. The " <>
                  "outcome already recorded is unchanged.\n", ""}

      assert {:ok, %{slot_release_reason: "owner_confirmed"}} =
               Ledger.get(lost, server: world[:repo])

      assert run(["phone-calls", "recovery"], world) ==
               {0, "No phone call's termination is unconfirmed.\n", ""}
    end

    test "confirm-ended refuses a call in progress in the daemon's words", %{world: world} do
      id = PhoneCallGoldens.ids().in_progress

      assert run(["phone-calls", "confirm-ended", id], world) ==
               {1, "",
                "fermix settings phone-calls confirm-ended: That call is still in progress, so " <>
                  "only stopping it ends it.\n"}
    end
  end

  # M108 §09: the engine row is a choice like any other, so the command shows
  # its options and writes it with no code of its own, the daemon deriving
  # the voice and refusing an engine no profile is certified for.
  describe "the engine that calls" do
    test "show lists the certified engines, and set chooses one", %{world: world} do
      assert {0, shown, ""} = run(["show", "phone_calls"], world)

      assert shown =~ "Calls with: openai_live  [choice]\n"
      assert shown =~ "Talk to Fermix keeps its own engine.\n"
      assert shown =~ "- openai_live (GPT-Live · gpt-live-1)\n"
      assert shown =~ "- xai_realtime (Grok · grok-voice-3.0)\n"
      assert shown =~ "OpenAI key: stored"

      assert {0, saved, ""} =
               run(["set", "phone_calls", "phone_calls_engine=xai_realtime"], world)

      assert saved =~
               "Saved Phone calls (phone_calls): phone_calls_engine, phone_calls_voice\n"

      assert saved =~ "The voice changed to eve.\n"
      assert saved =~ "fermix settings show phone_calls"
      assert %Config{engine: "xai_realtime", voice: "eve"} = Config.get()

      assert {0, grok, ""} = run(["show", "phone_calls"], world)
      assert grok =~ "Calls with: xai_realtime  [choice]\n"
      assert grok =~ "SpaceXAI key: not set"
      refute grok =~ "OpenAI key"
    end

    test "set refuses an engine no profile is certified for, in the daemon's words",
         %{world: world} do
      assert run(["set", "phone_calls", "phone_calls_engine=openai_realtime"], world) ==
               {1, "",
                "fermix settings: phone_calls_engine: This setting takes one of its " <>
                  "published values.\n"}

      assert Config.get().engine == "openai_live"
    end
  end

  # The command with the management router as its daemon, the secret writers
  # handed the case's ledger, as `secret.set` and `secret.clear` reach them.
  defp run(argv, world, value \\ ""), do: run_with(argv, daemon(world), value)

  defp run_with(argv, client, value \\ "") do
    {:ok, stdout} = StringIO.open("")
    {:ok, stderr} = StringIO.open("")
    {:ok, device} = StringIO.open(value <> "\n")

    status =
      SettingsCommand.run(argv,
        client: client,
        stdout: stdout,
        stderr: stderr,
        app_managed?: fn -> false end,
        restart_route: fn -> {:service, :user} end,
        secret_input: [device: device, terminal: PipedTerminal]
      )

    {status, contents(stdout), contents(stderr)}
  end

  defp daemon(world) do
    fn method, params, _opts ->
      request = %{request_id: "req-1", protocol_version: 2, method: method, params: params}

      opts = [
        secret_writer: &Secrets.set(&1, &2, phone_calls: world),
        secret_clearer: &Secrets.clear(&1, phone_calls: world),
        operation_opts: [phone_calls: world]
      ]

      case Router.route(request, opts) do
        {:ok, result} -> {:ok, result}
        {:error, code, details} -> {:error, management_error(code, details)}
      end
    end
  end

  defp management_error(code, details),
    do:
      {:management_error, Atom.to_string(code), Map.fetch!(Protocol.error_messages(), code),
       details}

  defp end_call!(world) do
    id = PhoneCallGoldens.ids().in_progress
    fields = %{ended_at: PhoneCallGoldens.now()}
    {:ok, _row} = Ledger.terminalize(id, "ended", fields, server: world[:repo])
    :ok
  end

  defp contents(device) do
    {:ok, {_input, output}} = StringIO.close(device)
    output
  end

  defp restore_all(app, env) do
    for {key, _value} <- Application.get_all_env(app),
        not Keyword.has_key?(env, key),
        do: Application.delete_env(app, key)

    for {key, value} <- env, do: Application.put_env(app, key, value)
  end
end
