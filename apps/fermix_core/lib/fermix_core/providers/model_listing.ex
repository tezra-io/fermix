defmodule FermixCore.Providers.ModelListing do
  @moduledoc """
  Live model discovery for setup surfaces (M12 follow-up).

  Five providers can answer "which models can I actually use right now?"
  better than the static catalog: Ollama (only the locally installed
  models matter), OpenRouter (the upstream catalog moves weekly), Venice
  (a moving catalog whose per-model privacy tier is what the person picks
  by — M49 §3.3), Vercel AI Gateway (a moving catalog of many makers —
  M105 §3.3) and OpenAI Codex (it signs in with ChatGPT, the account's
  plan decides, and nothing is shipped for it — M57 §6.2). The static `ModelCatalog` stays
  authoritative for wizard defaults and
  context-window budgeting; this module only feeds setup-time pickers and
  the Ollama server-detection banner. One signal only: the configured URL
  either serves a model list or it doesn't — no host binary sniffing (a
  remote server has no local binary). Setup-time reads with tight
  timeouts — never on the turn path.

  Three more are vendor-listed (`vendor_listed?/1`): OpenAI, Anthropic and
  SpaceXAI's own lists, read with the person's API key (`vendor_models/2`),
  replace their shipped lists in the pickers once `ListedModels` has read
  them in the background; the facts of each model stay the catalog's.
  """

  alias FermixCore.Auth.ChatGPT
  alias FermixCore.Auth.Store
  alias FermixCore.Auth.TokenSupervisor
  alias FermixCore.Config
  alias FermixCore.Net.Egress
  alias FermixCore.Providers.Descriptor
  alias FermixCore.Providers.ModelCatalog
  alias FermixCore.Providers.Telemetry, as: ProviderTelemetry
  alias FermixCore.Providers.VendorModels
  alias FermixCore.Setup.SecretWriter

  @receive_timeout_ms 2_000
  # The DevKit's bound on a listed model's display name (M57 protocol §5.3).
  @max_display_name_length 200
  # The providers whose own model list replaces their shipped one in the
  # pickers (`ListedModels`), read with the person's API key.
  @vendor_listed [:openai, :anthropic, :xai]
  # The API version `Anthropic.Messages` sends.
  @anthropic_version "2023-06-01"

  @type live_model :: %{
          id: String.t(),
          label: String.t(),
          context_window: pos_integer() | nil
        }

  @doc "Whether the provider has a live model-listing source."
  @spec live?(atom()) :: boolean()
  def live?(:ollama), do: true
  def live?(:openrouter), do: true
  def live?(:venice), do: true
  def live?(:vercel), do: true
  def live?(:openai_codex), do: true
  def live?(provider) when is_atom(provider), do: false

  @doc """
  Live models for a provider. Ollama lists the models actually installed
  on the configured server (`GET <root>/api/tags`); OpenRouter lists the
  public upstream catalog (`GET <base>/models`), tool-capable models only,
  newest first; Venice lists its text catalog
  (`GET <base>/models?type=text`, public), tool-capable models only, by
  family then newest; Vercel AI Gateway lists its public catalog
  (`GET <base>/models`), tool-capable language models only, by maker then
  newest. OpenAI Codex lists the signed-in account's catalog
  (`GET <base>/models` with its bearer), `visibility == "list"` entries in
  the server's order, and refuses while the sign-in cannot carry a turn.
  `base_url:`/`req_options:` are injectable; defaults come from the
  provider's config block, then its descriptor.
  """
  @spec live_models(atom(), keyword()) :: {:ok, [live_model()]} | {:error, String.t()}
  def live_models(:ollama, opts) do
    base_url = resolved_base_url(:ollama, opts)
    url = String.trim_trailing(base_url, "/v1") <> "/api/tags"

    case get_json(url, opts) do
      {:ok, %{"models" => models}} when is_list(models) -> {:ok, ollama_entries(models)}
      {:ok, _body} -> {:error, "unexpected response from #{url}"}
      {:error, reason} -> {:error, reason}
    end
  end

  def live_models(:openrouter, opts) do
    url = resolved_base_url(:openrouter, opts) <> "/models"

    case get_json(url, opts) do
      {:ok, %{"data" => models}} when is_list(models) -> {:ok, openrouter_entries(models)}
      {:ok, _body} -> {:error, "unexpected response from #{url}"}
      {:error, reason} -> {:error, reason}
    end
  end

  def live_models(:venice, opts) do
    url = resolved_base_url(:venice, opts) <> "/models?type=text"

    case get_json(url, opts) do
      {:ok, %{"data" => models}} when is_list(models) -> {:ok, venice_entries(models)}
      {:ok, _body} -> {:error, "unexpected response from #{url}"}
      {:error, reason} -> {:error, reason}
    end
  end

  # With a key (`:api_key`, else the configured one) the gateway answers for the
  # key's team: `?include_availability=true` marks each model `eligible`,
  # `ineligible` or `unknown` against the team's settings (Zero Data Retention,
  # allow lists, plan), and an ineligible one is left out (M105 §11.9). Without a
  # key there is no team to ask, and the public listing is read. A key the
  # gateway refuses is that error, never the public listing.
  def live_models(:vercel, opts) do
    url = resolved_base_url(:vercel, opts) <> "/models"
    key = Keyword.get(opts, :api_key) || Keyword.get(provider_config(:vercel), :api_key)

    case presence(key) do
      nil -> vercel_listing(url, opts)
      bearer -> vercel_team_listing(url <> "?include_availability=true", bearer, opts)
    end
  end

  # OpenAI Codex on a ChatGPT plan (M57 §6.2): the signed-in account's own catalog, read
  # with its bearer. Not the standard list shape: `{"models": [{slug,
  # display_name, visibility}]}`. Only `visibility == "list"` entries are for
  # display, in the server's order. A listed entry without a usable slug or
  # name fails the whole listing (the DevKit's `invalid_model_catalog`): a
  # picker that silently drops rows would hide a changed contract.
  def live_models(:openai_codex, opts) do
    url = resolved_base_url(:openai_codex, opts) <> "/models"
    started = System.monotonic_time(:millisecond)

    result =
      with {:ok, bearer} <- chatgpt_bearer(opts),
           {:ok, body} <- get_json(url, [{:bearer, bearer} | opts]) do
        chatgpt_entries(body, url)
      end

    emit_listing_call(:openai_codex, result, System.monotonic_time(:millisecond) - started)
    result
  end

  def live_models(provider, _opts) when is_atom(provider) do
    raise ArgumentError,
          "no live model listing for #{inspect(provider)}; check live?/1 before calling"
  end

  @doc """
  Whether the provider's own current model list, read with the person's API
  key (`vendor_models/2`), replaces its shipped list in the pickers
  (`ListedModels`): OpenAI, Anthropic and SpaceXAI. None of them is `live?/1`.
  """
  @spec vendor_listed?(atom()) :: boolean()
  def vendor_listed?(provider) when is_atom(provider), do: provider in @vendor_listed

  @doc """
  The model ids a vendor-listed provider offers today, newest first: OpenAI's
  `GET <base>/models`, Anthropic's `GET <base>/models?limit=1000` and xAI's
  `GET <base>/language-models`, kept by `VendorModels.read/3`. Read with
  `:api_key`, else the configured one, and only while the provider runs on an
  API key: a provider on a sign-in, or with no key that loaded, is
  `{:not_asked, sentence}` with no request, since the stored key must never
  ride an OAuth route (`RouteResolver`). `{:error, sentence}` is a request that
  was made and failed. A read is a provider call on that key. `base_url:`,
  `receive_timeout_ms:` and `req_options:` are injectable.
  """
  @spec vendor_models(atom(), keyword()) ::
          {:ok, [String.t()]} | {:not_asked, String.t()} | {:error, String.t()}
  def vendor_models(provider, opts) when provider in @vendor_listed and is_list(opts) do
    with {:ok, key} <- vendor_key(provider, opts) do
      url = resolved_base_url(provider, opts) <> vendor_path(provider)
      started = System.monotonic_time(:millisecond)

      result =
        with {:ok, body} <- get_json(url, [{:headers, vendor_headers(provider, key)} | opts]) do
          VendorModels.read(provider, body, url)
        end

      emit_listing_call(provider, result, System.monotonic_time(:millisecond) - started)
      result
    end
  end

  defp vendor_key(provider, opts) do
    config = provider_config(provider)
    label = Descriptor.fetch!(provider).label

    case Keyword.get(config, :auth_mode, :api_key) do
      mode when mode in [:api_key, "api_key"] ->
        loaded_key(Keyword.get(opts, :api_key) || Keyword.get(config, :api_key), label)

      _sign_in ->
        {:not_asked,
         "#{label} runs on a sign-in, not an API key, so its own model list is not read"}
    end
  end

  defp loaded_key(key, label) do
    if is_binary(key) and key != "" and not SecretWriter.sentinel?(key),
      do: {:ok, key},
      else: {:not_asked, "#{label} has no API key that loaded, so its own model list is not read"}
  end

  defp vendor_path(:anthropic), do: "/models?limit=1000"
  defp vendor_path(:openai), do: "/models"
  defp vendor_path(:xai), do: "/language-models"

  defp vendor_headers(:anthropic, key),
    do: [
      {"x-api-key", key},
      {"anthropic-version", @anthropic_version},
      {"accept", "application/json"}
    ]

  defp vendor_headers(_bearer_provider, key), do: bearer_headers(key)

  @doc """
  The family a Venice model's own `name` belongs to: its first run of ASCII
  letters, downcased. "Kimi K3" and "Kimi K2.6" are both `kimi`, "GPT-6 Astra"
  is `gpt`, "MiMo-V2.5" is `mimo`. The live listing groups by it (M49 §3.3), so
  the newest model of every family heads its group. A name with no letters has
  no family and sorts first under the empty string.
  """
  @spec model_family(String.t()) :: String.t()
  def model_family(name) when is_binary(name) do
    case Regex.run(~r/[A-Za-z]+/, name) do
      [match] -> String.downcase(match)
      nil -> ""
    end
  end

  defp resolved_base_url(provider, opts) do
    Keyword.get(opts, :base_url) ||
      Keyword.get(provider_config(provider), :base_url) ||
      Descriptor.fetch!(provider).default_base_url
  end

  defp provider_config(provider) do
    case Config.provider(provider) do
      {:ok, config} -> config
      {:error, :not_configured} -> []
    end
  end

  # `:chatgpt_route_status` and `:token_server` replace the auth facade and the
  # token supervisor (tests); `:access_token` skips the token server entirely.
  defp chatgpt_bearer(opts) do
    route_status = Keyword.get(opts, :chatgpt_route_status, &ChatGPT.route_status/1)

    case route_status.([]) do
      :ok -> chatgpt_token(opts)
      {:error, reason} -> {:error, ChatGPT.failure_sentence(reason)}
    end
  end

  defp chatgpt_token(opts) do
    case Keyword.get(opts, :access_token) do
      token when is_binary(token) and token != "" ->
        {:ok, token}

      _absent ->
        server = Keyword.get(opts, :token_server, TokenSupervisor)

        case server.get_token(Store.profile(:openai_codex)) do
          {:ok, token} when is_binary(token) and token != "" -> {:ok, token}
          other -> {:error, "no ChatGPT access token is available (#{inspect(other)})"}
        end
    end
  end

  defp chatgpt_entries(%{"models" => models}, url) when is_list(models) do
    models
    |> Enum.filter(&match?(%{"visibility" => "list"}, &1))
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {model, index}, {:ok, acc} ->
      case chatgpt_entry(model) do
        {:ok, entry} ->
          {:cont, {:ok, [entry | acc]}}

        :error ->
          {:halt, {:error, "listed model #{index} from #{url} has no usable slug or name"}}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp chatgpt_entries(_body, url), do: {:error, "unexpected response from #{url}"}

  defp chatgpt_entry(%{"slug" => slug, "display_name" => name})
       when is_binary(slug) and slug != "" and is_binary(name) and name != "" do
    if String.length(name) <= @max_display_name_length do
      {:ok, %{id: slug, label: name, context_window: catalog_window(:openai_codex, slug)}}
    else
      :error
    end
  end

  defp chatgpt_entry(_model), do: :error

  # A listing read with the person's own credential (the ChatGPT sign-in, a
  # Vercel AI Gateway key) is a call on it, so it rides the provider-call stream
  # like the turns do (M57 §9). It has no run, so it carries no session id.
  defp emit_listing_call(provider, result, duration_ms) do
    metadata =
      case result do
        {:ok, models} -> %{status: :ok, models_count: length(models)}
        {:error, reason} -> %{status: :error, error: reason}
      end

    metadata
    |> Map.merge(%{provider: provider, adapter: :model_listing, agent: "model_listing"})
    |> ProviderTelemetry.emit_call(max(duration_ms, 0))
  end

  defp ollama_entries(models) do
    for %{"name" => name} = model <- models do
      %{
        id: name,
        label: ollama_label(name, model),
        context_window: catalog_window(:ollama, name)
      }
    end
  end

  defp ollama_label(name, model) do
    case get_in(model, ["details", "parameter_size"]) do
      size when is_binary(size) and size != "" -> "#{name} (#{size})"
      _absent -> name
    end
  end

  # Tool-capable only (the agent loop is tool-driven); permissive when the
  # field is absent. Sorted by id so same-vendor models cluster together
  # (anthropic/*, openai/*, x-ai/*, …) — that ordering makes the long upstream
  # catalog navigable in the setup picker, where the user filters by typing.
  defp openrouter_entries(models) do
    models
    |> Enum.filter(&openrouter_tool_capable?/1)
    |> Enum.flat_map(fn
      %{"id" => id} = model when is_binary(id) -> [openrouter_entry(id, model)]
      _malformed -> []
    end)
    |> Enum.sort_by(& &1.id)
  end

  defp openrouter_tool_capable?(%{"supported_parameters" => parameters})
       when is_list(parameters) do
    "tools" in parameters
  end

  defp openrouter_tool_capable?(_model), do: true

  defp openrouter_entry(id, model) do
    %{
      id: id,
      label: presence(Map.get(model, "name")) || id,
      context_window: positive_integer(Map.get(model, "context_length"))
    }
  end

  # Tool-capable only, for the reason openrouter_entries/1 filters: Fermix sends
  # `tools` on every request, so a model that cannot call them cannot run the
  # loop at all. Ordered by family ascending then `created` descending (M49
  # §3.3), with the id breaking a same-day tie so the order is deterministic —
  # that grouping is what makes a 100-plus-entry picker navigable, and both
  # setup doors render it as-is.
  defp venice_entries(models) do
    models
    |> Enum.flat_map(&venice_sortable/1)
    |> Enum.sort_by(fn {family, created, id, _entry} -> {family, -created, id} end)
    |> Enum.map(fn {_family, _created, _id, entry} -> entry end)
  end

  defp venice_sortable(%{"id" => id, "model_spec" => %{"name" => name} = spec} = model)
       when is_binary(id) and is_binary(name) do
    capabilities = Map.get(spec, "capabilities", %{})

    venice_entry(
      id,
      name,
      model,
      venice_tier(spec, capabilities),
      Map.get(capabilities, "supportsFunctionCalling") == true
    )
  end

  defp venice_sortable(_malformed), do: []

  defp venice_entry(_id, _name, _model, _tier, false), do: []

  # A tier that cannot be read is a model that cannot be labelled truthfully,
  # and the label is the only place the wire carries privacy. Offered without a
  # suffix beside its labelled neighbours it would read as the private default,
  # so it is dropped — the same answer openrouter_entries/1 gives a malformed
  # entry.
  defp venice_entry(_id, _name, _model, :unknown, true), do: []

  defp venice_entry(id, name, model, tier, true) do
    entry = %{
      id: id,
      label: name <> tier,
      context_window: positive_integer(Map.get(model, "context_length"))
    }

    [{model_family(name), venice_created(model), id, entry}]
  end

  # The two words Venice publishes in `model_spec.privacy`, plus the enclave
  # marker: "(TEE)" and never "E2EE", because an `e2ee-*` id called by a plain
  # client runs in the enclave while Venice's own edge still sees plaintext.
  defp venice_tier(%{"privacy" => "private"}, %{"supportsTeeAttestation" => true}),
    do: " · Private (TEE)"

  defp venice_tier(%{"privacy" => "private"}, _capabilities), do: " · Private"
  defp venice_tier(%{"privacy" => "anonymized"}, _capabilities), do: " · Anonymized"
  defp venice_tier(_spec, _capabilities), do: :unknown

  # A model with no publication date sorts last inside its family rather than
  # reordering the ones that have one.
  defp venice_created(%{"created" => created}) when is_integer(created), do: created
  defp venice_created(_model), do: 0

  defp vercel_team_listing(url, bearer, opts) do
    started = System.monotonic_time(:millisecond)
    result = vercel_listing(url, [{:bearer, bearer} | opts])
    emit_listing_call(:vercel, result, System.monotonic_time(:millisecond) - started)
    result
  end

  defp vercel_listing(url, opts) do
    case get_json(url, opts) do
      {:ok, %{"data" => models}} when is_list(models) -> {:ok, vercel_entries(models)}
      {:ok, _body} -> {:error, "unexpected response from #{url}"}
      {:error, reason} -> {:error, reason}
    end
  end

  # Chat models that can call tools only, for the reason openrouter_entries/1
  # filters: Fermix sends `tools` on every request. The listing also carries
  # embedding, image, video, speech and other models, and one of another type
  # can carry the `tool-use` tag, so the type is checked as well. An id ending
  # in `-batch` is dropped too: Vercel names its batch-capable models by that
  # suffix and does not accept one on a synchronous request, which is the only
  # kind Fermix makes. Ordered by maker (`owned_by`) ascending, then `released`
  # descending, with the id breaking a same-day tie (M105 §3.3), so the newest
  # model of each maker heads its group. An entry without an integer `released`
  # is kept and sorts after its maker's dated ones, as Venice's undated models
  # do; one missing any other field the order or the label needs is dropped,
  # as the other listings drop a malformed one.
  defp vercel_entries(models) do
    models
    |> Enum.reject(&match?(%{"model_eligibility" => %{"status" => "ineligible"}}, &1))
    |> Enum.flat_map(&vercel_sortable/1)
    |> Enum.sort_by(fn {maker, released, id, _entry} -> {maker, -released, id} end)
    |> Enum.map(fn {_maker, _released, _id, entry} -> entry end)
  end

  defp vercel_sortable(
         %{
           "id" => id,
           "name" => name,
           "owned_by" => maker,
           "type" => "language",
           "tags" => tags
         } = model
       )
       when is_binary(id) and id != "" and is_binary(name) and name != "" and is_binary(maker) and
              is_list(tags) do
    if "tool-use" in tags and not String.ends_with?(id, "-batch") do
      entry = %{
        id: id,
        label: name,
        context_window: positive_integer(Map.get(model, "context_window"))
      }

      [{maker, vercel_released(model), id, entry}]
    else
      []
    end
  end

  defp vercel_sortable(_other), do: []

  defp vercel_released(%{"released" => released}) when is_integer(released), do: released
  defp vercel_released(_model), do: 0

  # Quiet catalog lookup — context_window_for/2 emits unknown_model
  # telemetry, which a setup-page render must not spam.
  defp catalog_window(provider, id) do
    ModelCatalog.models_for(provider)
    |> Enum.find_value(fn entry -> if entry.id == id, do: entry.context_window end)
  end

  defp get_json(url, opts) do
    request =
      Req.new(
        url: url,
        method: :get,
        retry: false,
        headers: bearer_headers(Keyword.get(opts, :bearer)) ++ Keyword.get(opts, :headers, []),
        receive_timeout: Keyword.get(opts, :receive_timeout_ms, @receive_timeout_ms)
      )
      |> Req.merge(Keyword.get(opts, :req_options, []))
      |> Egress.attach(:direct)

    case Req.request(request) do
      {:ok, %Req.Response{status: 200, body: body}} when is_map(body) ->
        {:ok, body}

      {:ok, %Req.Response{status: 200}} ->
        {:error, "unexpected response from #{url}"}

      {:ok, %Req.Response{status: status}} ->
        {:error, "HTTP #{status} from #{url}"}

      {:error, %Req.TransportError{reason: :econnrefused}} ->
        {:error, "connection refused at #{url}"}

      {:error, %Req.TransportError{reason: :timeout}} ->
        {:error, "timed out reaching #{url}"}

      # Mint's refusal carries the whole header value, which for authorization
      # is the person's key; the sentence names the header only.
      {:error, %Req.HTTPError{reason: {:invalid_header_value, name, _value}}} ->
        {:error, "request to #{url} failed: its #{name} header holds a character HTTP refuses"}

      {:error, reason} ->
        {:error, "request to #{url} failed: #{inspect(reason)}"}
    end
  end

  defp bearer_headers(nil), do: []

  defp bearer_headers(bearer) when is_binary(bearer),
    do: [{"authorization", "Bearer " <> bearer}, {"accept", "application/json"}]

  defp presence(value) when is_binary(value) and value != "", do: value
  defp presence(_value), do: nil

  defp positive_integer(value) when is_integer(value) and value > 0, do: value
  defp positive_integer(_value), do: nil
end
