defmodule Fermix.CLI.Doctor.ModelListCheckTest do
  # One informational Doctor row per vendor-listed provider: how many models
  # its own list held and when it was read, or why the pickers show the
  # built-in list, for a provider that is set up. Each case starts its own
  # named `ListedModels` with an injected fetch and timer and delivers the
  # first read by hand, and answers whether the provider is set up itself, so
  # no clock, network, app env, auth store or keychain is involved.
  use ExUnit.Case, async: true

  alias Fermix.CLI.Doctor.Checks
  alias FermixCore.Management.Doctor.Descriptor
  alias FermixCore.Providers.ListedModels

  @at ~U[2026-12-06 09:00:00Z]
  @primary %{role: :primary, primary: nil}
  @device %{role: :device, primary: "invented-server"}
  @day_ms 24 * 60 * 60 * 1000

  setup do
    %{tasks: start_supervised!({Task.Supervisor, name: nil}, id: :model_list_tasks)}
  end

  test "where no list process runs there is no row, and setup is not read" do
    name = unique_name()
    unread = fn provider -> flunk("read whether #{provider} is set up") end

    for provider <- [:openai, :anthropic, :xai] do
      assert Checks.model_list(provider, listed_models: name, configured?: unread) == nil
    end
  end

  test "a provider that is not set up has no row, though its list is held", ctx do
    {server, name} = start!(ctx, @primary, &listing/2)
    run_boot_cycle!(server)

    for provider <- [:openai, :anthropic, :xai] do
      assert row(provider, name, false) == nil
      assert %{status: :ok} = row(provider, name, true)
    end
  end

  test "before the first read the row says the built-in list is shown", ctx do
    {_server, name} = start!(ctx, @primary, fn _provider, _opts -> {:ok, []} end)

    assert row(:openai, name) ==
             %{name: "OpenAI models", status: :ok, detail: "the built-in list: not read yet"}
  end

  test "a read list is counted and dated", ctx do
    {server, name} = start!(ctx, @primary, &listing/2)
    run_boot_cycle!(server)

    assert row(:anthropic, name) ==
             %{
               name: "Anthropic models",
               status: :ok,
               detail: "Anthropic's own list: 2 models, read 2026-12-06 09:00 UTC"
             }
  end

  test "a failed read after a good one keeps the count and adds the failure", ctx do
    reads = :counters.new(1, [])

    fetch = fn provider, opts ->
      :counters.add(reads, 1, 1)

      if :counters.get(reads, 1) > 3,
        do: {:error, "the vendor answered 503"},
        else: listing(provider, opts)
    end

    {server, name} = start!(ctx, @primary, fetch)
    next = run_boot_cycle!(server)
    send(server, next)
    assert_receive {:armed, {:cycle, _token}, @day_ms}

    assert row(:xai, name) ==
             %{
               name: "SpaceXAI models",
               status: :ok,
               detail:
                 "SpaceXAI's own list: 1 model, read 2026-12-06 09:00 UTC; " <>
                   "the last read failed: the vendor answered 503"
             }
  end

  test "a read that failed with nothing held says why the built-in list is shown", ctx do
    fetch = fn _provider, _opts -> {:error, "the vendor answered 503"} end
    {server, name} = start!(ctx, @primary, fetch)
    run_boot_cycle!(server)

    assert row(:openai, name).detail == "the built-in list: the vendor answered 503"
  end

  # A provider on a sign-in is set up, so its row stays: it is not asked for
  # its own list, and the row says so.
  test "a provider on a sign-in keeps its row, which says why the built-in list shows", ctx do
    sign_in = "Anthropic runs on a sign-in, not an API key, so its own model list is not read"
    fetch = fn _provider, _opts -> {:not_asked, sign_in} end
    {server, name} = start!(ctx, @primary, fetch)
    run_boot_cycle!(server)

    assert row(:anthropic, name) ==
             %{name: "Anthropic models", status: :ok, detail: "the built-in list: " <> sign_in}
  end

  test "a device reads nothing and says so", ctx do
    {_server, name} = start!(ctx, @device, &listing/2)

    assert row(:openai, name).detail ==
             "the built-in list: This engine runs in the device role; the primary is " <>
               "invented-server."
  end

  test "the local catalog holds one informational row per vendor-listed provider set up" do
    specs = Enum.filter(Descriptor.catalog(:local), &String.starts_with?(&1.id, "model_list_"))

    assert Enum.map(specs, & &1.id) == [
             "model_list_openai",
             "model_list_anthropic",
             "model_list_xai"
           ]

    for spec <- specs do
      assert spec.category == :configuration
      assert spec.severity == :info
      assert spec.applicability == :configured
    end
  end

  # The management descriptor runs the same check: an absent row is a check
  # that declared itself inapplicable, so it finishes skipped with no action.
  test "the management descriptor finishes an absent row as skipped", ctx do
    {_server, running} = start!(ctx, @primary, &listing/2)
    spec = Enum.find(Descriptor.catalog(:local), &(&1.id == "model_list_openai"))

    for {name, configured?} <- [{running, false}, {unique_name(), true}] do
      absent = %{spec | run: fn -> row(:openai, name, configured?) end}
      result = Descriptor.run(absent)

      assert result["status"] == "skipped"
      assert result["remediation"] == nil
    end
  end

  defp row(provider, name, configured? \\ true),
    do:
      Checks.model_list(provider,
        listed_models: name,
        configured?: fn ^provider -> configured? end
      )

  defp start!(ctx, role, fetch) do
    name = unique_name()
    test = self()

    timer = fn _pid, message, delay ->
      send(test, {:armed, message, delay})
      make_ref()
    end

    opts = [
      name: name,
      role: role,
      fetch: fetch,
      timer: timer,
      now: fn -> @at end,
      task_supervisor: ctx.tasks
    ]

    {start_supervised!({ListedModels, opts}), name}
  end

  defp listing(:openai, _opts), do: {:ok, ["gpt-6.2-sol", "gpt-6-sol", "gpt-6-astra"]}
  defp listing(:anthropic, _opts), do: {:ok, ["claude-fable-5-2", "claude-opus-4-8"]}
  defp listing(:xai, _opts), do: {:ok, ["grok-4.7"]}

  # The read armed at start, delivered by hand; answers the next cycle, armed
  # only once every read of this one has settled and been published.
  defp run_boot_cycle!(server) do
    assert_receive {:armed, {:cycle, _token} = boot, _delay}
    send(server, boot)
    assert_receive {:armed, {:cycle, _token} = next, @day_ms}
    next
  end

  defp unique_name, do: :"doctor_model_list_#{System.unique_integer([:positive])}"
end
