defmodule FermixCore.ComputerTask.PlannerModelsTest do
  @moduledoc """
  The planner model list as code (M119 section 08, "The model list"): the
  thirteen candidates the benchmark measures, the offered list that starts
  empty, when an entry is ready, and the one route each entry has.
  """

  # One test reads the providers' settings from application env, which every
  # app in the umbrella's one VM shares, so this module establishes and restores
  # its own.
  use ExUnit.Case, async: false

  alias FermixCore.ComputerTask.PlannerModels
  alias FermixCore.Providers.Anthropic.Messages
  alias FermixCore.Providers.OpenAI.ChatCompletions
  alias FermixCore.Providers.OpenAI.Responses

  @table [
    {:anthropic_haiku_5_5, :anthropic, "claude-haiku-5-5", "Anthropic · Claude Haiku 5.5"},
    {:openrouter_haiku_5_5, :openrouter, "anthropic/claude-haiku-5.5",
     "OpenRouter · Claude Haiku 5.5"},
    {:vercel_haiku_5_5, :vercel, "anthropic/claude-haiku-5.5", "Vercel · Claude Haiku 5.5"},
    {:openai_terra_6_1, :openai, "gpt-6.1-terra", "OpenAI · GPT-6.1 Terra"},
    {:openrouter_terra_6_1, :openrouter, "openai/gpt-6.1-terra", "OpenRouter · GPT-6.1 Terra"},
    {:vercel_terra_6_1, :vercel, "openai/gpt-6.1-terra", "Vercel · GPT-6.1 Terra"},
    {:openrouter_gemini_4_hydrogen, :openrouter, "google/gemini-4-hydrogen",
     "OpenRouter · Gemini 4 Hydrogen"},
    {:vercel_gemini_4_hydrogen, :vercel, "google/gemini-4-hydrogen",
     "Vercel · Gemini 4 Hydrogen"},
    {:openrouter_qwen_4_35b, :openrouter, "qwen/qwen4-35b-a3b", "OpenRouter · Qwen 4 35B"},
    {:vercel_qwen_4_35b, :vercel, "alibaba/qwen4-35b-a3b", "Vercel · Qwen 4 35B"},
    {:mistral_5_flash, :mistral, "mistral-5-flash", "Mistral · Mistral 5 Flash"},
    {:openrouter_mistral_5_flash, :openrouter, "mistralai/mistral-5-flash",
     "OpenRouter · Mistral 5 Flash"},
    {:vercel_mistral_5_flash, :vercel, "mistral/mistral-5-flash", "Vercel · Mistral 5 Flash"}
  ]

  setup do
    prior = Application.fetch_env(:fermix_core, :providers)

    on_exit(fn ->
      case prior do
        {:ok, providers} -> Application.put_env(:fermix_core, :providers, providers)
        :error -> Application.delete_env(:fermix_core, :providers)
      end
    end)
  end

  describe "the candidates" do
    test "are the model list's thirteen entries, in its order" do
      assert PlannerModels.candidates() == Enum.map(@table, &elem(&1, 0))

      for {entry, provider, model, label} <- @table do
        assert PlannerModels.provider(entry) == provider
        assert PlannerModels.model(entry) == model
        assert PlannerModels.label(entry) == label
      end
    end

    test "each has a provider and model of its own, so a trace names the entry" do
      pairs =
        Enum.map(
          PlannerModels.candidates(),
          &{PlannerModels.provider(&1), PlannerModels.model(&1)}
        )

      assert length(Enum.uniq(pairs)) == length(pairs)
    end

    test "the offered list is the five screened routes the owner chose, and no other" do
      passed = [
        :anthropic_haiku_5_5,
        :openrouter_haiku_5_5,
        :openai_terra_6_1,
        :openrouter_terra_6_1,
        :openrouter_qwen_4_35b
      ]

      assert PlannerModels.offered() == passed
      assert Enum.filter(PlannerModels.candidates(), &PlannerModels.offered?/1) == passed
    end
  end

  describe "ready" do
    test "a candidate whose provider is not set up is not ready and has no route" do
      refute PlannerModels.ready?(:mistral_5_flash, [])
      assert PlannerModels.route(:mistral_5_flash, []) == {:error, {:not_set_up, :mistral}}
    end

    test "a key that never resolved is no key" do
      for sentinel <- ["@keyring", "@file"] do
        refute PlannerModels.ready?(:openrouter_qwen_4_35b, api_key: sentinel)
      end

      assert PlannerModels.ready?(:openrouter_qwen_4_35b, api_key: "sk-or-test")
    end

    test "Anthropic serves the planner on its API key only, never a Claude sign-in" do
      assert PlannerModels.ready?(:anthropic_haiku_5_5, api_key: "sk-ant-test")
      refute PlannerModels.ready?(:anthropic_haiku_5_5, auth_mode: :oauth, api_key: "sk-ant-test")
    end
  end

  describe "the route" do
    test "each ready entry runs on its own provider's adapter, with its own model and key" do
      for {entry, adapter} <- [
            anthropic_haiku_5_5: Messages,
            openai_terra_6_1: Responses,
            openrouter_terra_6_1: ChatCompletions,
            vercel_mistral_5_flash: ChatCompletions,
            mistral_5_flash: ChatCompletions
          ] do
        assert {:ok, route} = PlannerModels.route(entry, api_key: "sk-test")
        assert route.entry == entry
        assert route.adapter == adapter
        assert route.provider == PlannerModels.provider(entry)
        assert route.model == PlannerModels.model(entry)
        assert route.opts[:model] == PlannerModels.model(entry)
        assert route.opts[:api_key] == "sk-test"
      end
    end

    test "a base URL the owner set is kept" do
      assert {:ok, route} =
               PlannerModels.route(:openrouter_qwen_4_35b,
                 api_key: "sk-test",
                 base_url: "https://gateway.example/api/v1"
               )

      assert route.opts[:base_url] == "https://gateway.example/api/v1"
    end

    test "the chat's reasoning and speed settings never reach the planner's route" do
      Application.put_env(:fermix_core, :providers,
        anthropic: [api_key: "sk-ant-test", reasoning_effort: :high, fast: true],
        openai: [api_key: "sk-test", reasoning_effort: :high, fast: true],
        mistral: [api_key: "sk-test", reasoning_effort: :high]
      )

      for entry <- [:anthropic_haiku_5_5, :openai_terra_6_1, :mistral_5_flash] do
        assert {:ok, route} = PlannerModels.route(entry)
        refute Keyword.has_key?(route.opts, :reasoning_effort), inspect(entry)
        refute Keyword.has_key?(route.opts, :speed), inspect(entry)
      end

      assert PlannerModels.route(:vercel_qwen_4_35b) == {:error, {:not_set_up, :vercel}}
    end
  end

  # M119 S6b: the saved choice is a string ID. The settings row and a window
  # task both read it through `chosen/3`, so the row can never offer what the
  # task would refuse, nor refuse what it would run.
  describe "the saved choice" do
    test "names its candidate by ID, and an ID no candidate has names none" do
      assert PlannerModels.entry("vercel_qwen_4_35b") == :vercel_qwen_4_35b
      assert PlannerModels.entry("retired_entry_9") == nil
    end

    test "None is none, and asks nothing" do
      assert PlannerModels.chosen(nil, [:mistral_5_flash], &untouched/1) == :none
    end

    test "an ID the offered list does not carry is dropped, and asks nothing" do
      assert PlannerModels.chosen("mistral_5_flash", [], &untouched/1) ==
               {:unavailable, :dropped}

      assert PlannerModels.chosen("retired_entry_9", [:mistral_5_flash], &untouched/1) ==
               {:unavailable, :dropped}
    end

    test "an offered entry is what its route says" do
      ready = fn :mistral_5_flash -> {:ok, :a_route} end
      not_set_up = fn :mistral_5_flash -> {:error, {:not_set_up, :mistral}} end

      assert PlannerModels.chosen("mistral_5_flash", [:mistral_5_flash], ready) ==
               {:ok, :a_route}

      assert PlannerModels.chosen("mistral_5_flash", [:mistral_5_flash], not_set_up) ==
               {:unavailable, {:not_set_up, :mistral}}
    end
  end

  defp untouched(entry), do: flunk("no route may be read here, asked for #{inspect(entry)}")
end
