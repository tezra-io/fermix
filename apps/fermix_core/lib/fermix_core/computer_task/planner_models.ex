defmodule FermixCore.ComputerTask.PlannerModels do
  @moduledoc """
  The planner model list (M119 section 08): the hosted models that may read a
  window command in the matcher's place, held as constants in code, shaped as
  the decision models for Cues are (`Providers.DecisionModel`). Nothing is
  fetched to build it, there is no Automatic entry and no fallback.

  ## Candidates and the offered list

  `candidates/0` is the thirteen entries the benchmark screen measures: five
  models, each on its maker's own API where Fermix has that provider, on
  OpenRouter and on the Vercel AI Gateway. A gateway route is an entry of its
  own, so each entry is one provider and one model, and a trace names the
  entry by that pair.

  `offered/0` is what an owner may choose: an entry joins only once the
  benchmark screen has measured it on its own route, by the owner's choice in a
  reviewed change that cites the run, and leaves the same way.

  ## Ready and the route

  An entry is ready (`ready?/2`) when its provider is set up with an API key
  that loaded: configured (`Selection.configured?/2`), the key not a secret's
  sentinel (`@keyring`, `@file`), the test `DecisionModel.ready?/2` applies.
  Anthropic serves the planner on its API key only; a Claude sign-in is not a
  route, because the sign-in's billing and limits are the chat's.

  `route/2` is the one route a ready entry has: its provider's adapter
  (`Adapter.for_route/1`) with that entry's model, the block's key and base
  URL (the provider's default base URL otherwise), and no reasoning or speed
  setting, so each model's own default stands and a chat setting cannot change
  how long the planner takes.
  """

  alias FermixCore.Config
  alias FermixCore.Providers.Adapter
  alias FermixCore.Providers.Descriptor
  alias FermixCore.Providers.RouteResolver
  alias FermixCore.Providers.Selection
  alias FermixCore.Setup.SecretWriter

  # The model list of section 08, in its order: the provider each entry runs
  # on, the model ID on that provider, and its label in a choice row.
  @candidates [
    anthropic_haiku_5_5: %{
      provider: :anthropic,
      model: "claude-haiku-5-5",
      label: "Anthropic · Claude Haiku 5.5"
    },
    openrouter_haiku_5_5: %{
      provider: :openrouter,
      model: "anthropic/claude-haiku-5.5",
      label: "OpenRouter · Claude Haiku 5.5"
    },
    vercel_haiku_5_5: %{
      provider: :vercel,
      model: "anthropic/claude-haiku-5.5",
      label: "Vercel · Claude Haiku 5.5"
    },
    openai_terra_6_1: %{
      provider: :openai,
      model: "gpt-6.1-terra",
      label: "OpenAI · GPT-6.1 Terra"
    },
    openrouter_terra_6_1: %{
      provider: :openrouter,
      model: "openai/gpt-6.1-terra",
      label: "OpenRouter · GPT-6.1 Terra"
    },
    vercel_terra_6_1: %{
      provider: :vercel,
      model: "openai/gpt-6.1-terra",
      label: "Vercel · GPT-6.1 Terra"
    },
    openrouter_gemini_4_hydrogen: %{
      provider: :openrouter,
      model: "google/gemini-4-hydrogen",
      label: "OpenRouter · Gemini 4 Hydrogen"
    },
    vercel_gemini_4_hydrogen: %{
      provider: :vercel,
      model: "google/gemini-4-hydrogen",
      label: "Vercel · Gemini 4 Hydrogen"
    },
    openrouter_qwen_4_35b: %{
      provider: :openrouter,
      model: "qwen/qwen4-35b-a3b",
      label: "OpenRouter · Qwen 4 35B"
    },
    vercel_qwen_4_35b: %{
      provider: :vercel,
      model: "alibaba/qwen4-35b-a3b",
      label: "Vercel · Qwen 4 35B"
    },
    mistral_5_flash: %{
      provider: :mistral,
      model: "mistral-5-flash",
      label: "Mistral · Mistral 5 Flash"
    },
    openrouter_mistral_5_flash: %{
      provider: :openrouter,
      model: "mistralai/mistral-5-flash",
      label: "OpenRouter · Mistral 5 Flash"
    },
    vercel_mistral_5_flash: %{
      provider: :vercel,
      model: "mistral/mistral-5-flash",
      label: "Vercel · Mistral 5 Flash"
    }
  ]
  @entries Keyword.keys(@candidates)
  @providers @candidates |> Keyword.values() |> Enum.map(& &1.provider) |> Enum.uniq()

  # An entry joins only once the benchmark screen has measured it on its own
  # route, by the owner's choice in a reviewed change that cites the run. The
  # owner chose these five on 29 December from run 20261228T015308Z (engine
  # e1fd2a7d6, which reached dev as b44db5e45; request wording 307442087e4e and
  # manifest planner_screen v4 a2d7f5c6a922, both unchanged since). Right of
  # 1,020 answers (51 commands, 20 times each): Haiku 974 on Anthropic and 958
  # on OpenRouter (2 and 1 wrong plans, all on one must-stop command), Terra 982
  # on OpenAI and 994 on OpenRouter, Qwen 935, Terra and Qwen with no wrong
  # plan. On the 37 commands with a plan to make, only Terra's routes reach the
  # 98% section 10 proposes (99.3% and 100%; Haiku 97.0% and 95.5%, Qwen 95.0%),
  # and its end-to-end run on GPT Live and Grok is still owed. Mistral 5 Flash
  # made 21 and 26 wrong plans, OpenRouter refused Gemini 4 Hydrogen, and no
  # Vercel route was run.
  @offered [
    :anthropic_haiku_5_5,
    :openrouter_haiku_5_5,
    :openai_terra_6_1,
    :openrouter_terra_6_1,
    :openrouter_qwen_4_35b
  ]

  @type entry ::
          :anthropic_haiku_5_5
          | :openrouter_haiku_5_5
          | :vercel_haiku_5_5
          | :openai_terra_6_1
          | :openrouter_terra_6_1
          | :vercel_terra_6_1
          | :openrouter_gemini_4_hydrogen
          | :vercel_gemini_4_hydrogen
          | :openrouter_qwen_4_35b
          | :vercel_qwen_4_35b
          | :mistral_5_flash
          | :openrouter_mistral_5_flash
          | :vercel_mistral_5_flash
  @type provider :: :anthropic | :openai | :openrouter | :vercel | :mistral
  @type route :: %{
          entry: entry(),
          provider: provider(),
          model: String.t(),
          adapter: module(),
          opts: keyword()
        }

  @doc "Every entry the benchmark screen measures, in the model list's order."
  @spec candidates() :: [entry()]
  def candidates, do: @entries

  @doc "The entries an owner may choose: those that passed the benchmark screen."
  @spec offered() :: [entry()]
  def offered, do: @offered

  @doc "Whether `entry` is on the offered list."
  @spec offered?(entry()) :: boolean()
  def offered?(entry) when entry in @entries, do: Enum.member?(@offered, entry)

  @doc "How a choice row names `entry`."
  @spec label(entry()) :: String.t()
  def label(entry) when entry in @entries, do: Keyword.fetch!(@candidates, entry).label

  @doc "Every provider an entry runs on, each once."
  @spec providers() :: [provider()]
  def providers, do: @providers

  @doc "The provider `entry` runs on."
  @spec provider(entry()) :: provider()
  def provider(entry) when entry in @entries, do: Keyword.fetch!(@candidates, entry).provider

  @doc "The model ID `entry` asks its provider for."
  @spec model(entry()) :: String.t()
  def model(entry) when entry in @entries, do: Keyword.fetch!(@candidates, entry).model

  @doc """
  Whether `block`, the settings of `entry`'s provider as application env holds
  them (live, or a snapshot read from it), can carry a planner call: API-key
  auth, configured, with a key that loaded rather than a secret's sentinel.
  """
  @spec ready?(entry(), keyword()) :: boolean()
  def ready?(entry, block) when entry in @entries and is_list(block) do
    provider = provider(entry)

    api_key_auth?(block) and Selection.configured?(provider, block) and
      not SecretWriter.sentinel?(Keyword.get(block, :api_key))
  end

  defp api_key_auth?(block), do: Keyword.get(block, :auth_mode) in [nil, :api_key, "api_key"]

  @doc "The route of `entry`, read from application env (`route/2`)."
  @spec route(entry()) :: {:ok, route()} | {:error, {:not_set_up, provider()}}
  def route(entry) when entry in @entries do
    route(entry, env_block(provider(entry)))
  end

  @doc """
  The one route of `entry` over `block`, its provider's settings: its
  provider's adapter, its model, the block's key and base URL, and no
  reasoning or speed setting. `{:not_set_up, provider}` when `ready?/2` says
  the block cannot carry the call, never another entry or provider.
  """
  @spec route(entry(), keyword()) :: {:ok, route()} | {:error, {:not_set_up, provider()}}
  def route(entry, block) when entry in @entries and is_list(block) do
    if ready?(entry, block),
      do: {:ok, build_route(entry, block)},
      else: {:error, {:not_set_up, provider(entry)}}
  end

  @doc """
  The candidate a saved choice names, or nil when no candidate has that ID
  (one a release removed). Compared as strings, so a saved ID never becomes
  an atom.
  """
  @spec entry(String.t()) :: entry() | nil
  def entry(id) when is_binary(id), do: Enum.find(@entries, &(Atom.to_string(&1) == id))

  @doc """
  Where the saved choice `id` stands, the one test the settings row and a
  window task both apply (section 08): `:none` for None; `{:unavailable,
  :dropped}` when `offered` does not carry it, before any route is read;
  otherwise what `route_fun` says of the entry, its route or why it cannot
  run. Never another entry: Fermix does not switch entries by itself.
  """
  @spec chosen(String.t() | nil, [entry()], (entry() -> {:ok, term()} | {:error, term()})) ::
          :none | {:ok, term()} | {:unavailable, :dropped | {:not_set_up, provider()}}
  def chosen(nil, offered, route_fun) when is_list(offered) and is_function(route_fun, 1),
    do: :none

  def chosen(id, offered, route_fun)
      when is_binary(id) and is_list(offered) and is_function(route_fun, 1) do
    case Enum.find(offered, &(Atom.to_string(&1) == id)) do
      nil -> {:unavailable, :dropped}
      entry -> admit(route_fun.(entry))
    end
  end

  defp admit({:ok, route}), do: {:ok, route}
  defp admit({:error, {:not_set_up, provider}}), do: {:unavailable, {:not_set_up, provider}}

  defp env_block(provider) when provider in @providers do
    case Config.provider(provider) do
      {:ok, block} -> block
      {:error, :not_configured} -> []
    end
  end

  # Only a block `ready?/2` passed gets here, so its key is there. An explicit
  # nil reasoning effort keeps the resolver from reading the chat's setting;
  # the resolver's speed (the chat's fast mode) is dropped for the same reason.
  defp build_route(entry, block) do
    %{provider: provider, model: model} = Keyword.fetch!(@candidates, entry)

    {route_key, opts} =
      RouteResolver.resolve!(
        provider: provider,
        model: model,
        api_key: Keyword.fetch!(block, :api_key),
        auth_mode: :api_key,
        base_url: base_url(provider, block),
        reasoning_effort: nil
      )

    %{
      entry: entry,
      provider: provider,
      model: model,
      adapter: Adapter.for_route(route_key),
      opts: Keyword.delete(opts, :speed)
    }
  end

  defp base_url(provider, block) do
    case Keyword.get(block, :base_url) do
      base when is_binary(base) and base != "" -> base
      _default -> Descriptor.fetch!(provider).default_base_url
    end
  end
end
