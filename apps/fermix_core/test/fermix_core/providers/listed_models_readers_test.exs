defmodule FermixCore.Providers.ListedModelsReadersTest do
  # The pickers that draw a provider's models read `ListedModels.offered/1`:
  # the settings Model row, `providers.models.list` and the Cues filter model.
  # Not async: the readers read the one published list every engine reads, so
  # this module starts the process under its own name, and stops it, which
  # takes the list away, before the next module runs.
  use ExUnit.Case, async: false

  alias FermixCore.Cues.FilterChoices
  alias FermixCore.Management.Providers
  alias FermixCore.Management.Settings.Providers, as: ProviderSettings
  alias FermixCore.Management.Settings.Row
  alias FermixCore.Providers.ListedModels
  alias FermixCore.Providers.ModelCatalog

  @openai ["gpt-6.2-sol", "gpt-6-sol", "gpt-6-astra"]

  setup do
    tasks = start_supervised!({Task.Supervisor, name: nil}, id: :listed_models_readers_tasks)
    %{tasks: tasks}
  end

  test "with no list read, every picker offers the shipped list" do
    assert ListedModels.status(:openai) == :not_running
    assert model_options("providers.openai") == options(ModelCatalog.models_for(:openai))
    assert catalog_page("openai") == pairs(ModelCatalog.models_for(:openai))
  end

  test "a list read replaces the shipped one in every picker, under the same labels", ctx do
    start_reading!(ctx)
    offered = ListedModels.offered(:openai)
    assert Enum.map(offered, & &1.id) == @openai

    assert model_options("providers.openai") == options(offered)
    assert catalog_page("openai") == pairs(offered)
    assert live_page("openai") == pairs(offered)
    assert FilterChoices.models("openai") == Enum.map(offered, &%{id: &1.id, label: &1.label})

    assert model_options("providers.anthropic") == options(ModelCatalog.models_for(:anthropic))
    assert model_options("providers.mistral") == options(ModelCatalog.models_for(:mistral))
  end

  test "once the process stops, the pickers offer the shipped list again", ctx do
    start_reading!(ctx)
    refute model_options("providers.openai") == options(ModelCatalog.models_for(:openai))

    stop_supervised!(ListedModels)

    assert model_options("providers.openai") == options(ModelCatalog.models_for(:openai))
    assert catalog_page("openai") == pairs(ModelCatalog.models_for(:openai))
  end

  # Under the default name, as the tree starts it, with its first cycle run by
  # hand: OpenAI's list is read, the other two read none.
  defp start_reading!(ctx) do
    test = self()

    fetch = fn
      :openai, _opts -> {:ok, @openai}
      _provider, _opts -> {:ok, []}
    end

    timer = fn _pid, message, delay ->
      send(test, {:armed, message, delay})
      make_ref()
    end

    server =
      start_supervised!(
        {ListedModels,
         fetch: fetch,
         timer: timer,
         role: %{role: :primary, primary: nil},
         task_supervisor: ctx.tasks,
         now: fn -> ~U[2026-12-06 09:00:00Z] end}
      )

    assert_receive {:armed, {:cycle, _token} = boot, _delay}
    send(server, boot)
    assert_receive {:armed, {:cycle, _token}, 86_400_000}
  end

  defp model_options(section) do
    section
    |> ProviderSettings.rows(%{})
    |> Enum.find(&(&1["key"] == "default_model"))
    |> Map.fetch!("options")
  end

  defp catalog_page(provider) do
    {:ok, %{"source" => "catalog", "models" => models}} =
      Providers.models(%{"provider" => provider, "live" => false, "limit" => 200})

    models
  end

  defp live_page(provider) do
    {:ok, %{"source" => "catalog", "models" => models}} =
      Providers.models(%{"provider" => provider, "live" => true, "limit" => 200})

    models
  end

  defp options(entries), do: Enum.map(entries, &Row.option(&1.id, &1.label))
  defp pairs(entries), do: Enum.map(entries, &%{"id" => &1.id, "label" => &1.label})
end
