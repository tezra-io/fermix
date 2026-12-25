defmodule FermixCore.Management.Settings.Tools do
  @moduledoc """
  The `computer_use`, `computer_history`, `harness`, `web_search`,
  `generate_image` and `sandbox` sections (M34 native setup §5.5, §5.7).

  Search and images publish the key row of the backend in force rather than
  every backend's slot: asking an operator to store six keys to use one is how
  the browser door's search tab reads today. The search section also carries
  place search's backend (M72 §14.1), offered as this build can run it (a Mac
  of the home and Brave where the build carries no Apple Maps helper, M89
  D13), its value the one in force, and the Brave key row stands whenever web
  or place search uses Brave.

  `harness` is the home's coding settings, the preferred tool; whether coding
  agents may run is each machine's own (M98 D5, `Settings.CodingMachine`).

  `computer_history` is this machine's part of the history settings (M97 §4,
  a machine section in `Management.Placement`): whether it records, which
  apps (on a Linux recorder, the row's info says an entry is the app's name
  on the accessibility bus, matched exactly; `opts`' `:history_system` names
  the recorder's system in a test), and how its own sittings are summarized
  (read-only). The home's route
  and grants are in the home's `config.toml` and have no row, so a write here
  never reaches them. The switch's footer is the history promise
  (`ComputerHistory.Promise`), true on this machine: with or without a server.
  An Always On server publishes neither `computer_use` nor `computer_history`:
  nobody sits at it (M97 §19.2).

  `computer_use` also carries the planner model a window task asks when the
  matcher cannot read a command (M119 section 08): None first, the default,
  then each entry the offered list carries whose provider is set up with a key
  that loaded, and a saved entry that can no longer run stays its value,
  disabled with the reason. The ready test is the one a window task applies
  before its call (`PlannerModels.chosen/3`), so the row never offers what the
  task would refuse. `planner_offered:` hands the offered list in for a test.
  """

  alias FermixCore.ComputerHistory
  alias FermixCore.ComputerHistory.Config, as: ComputerHistoryConfig
  alias FermixCore.ComputerHistory.Promise
  alias FermixCore.ComputerTask.PlannerModels
  alias FermixCore.Harness.Vendors
  alias FermixCore.Home.AlwaysOn
  alias FermixCore.Management.Secrets
  alias FermixCore.Management.Settings.Row
  alias FermixCore.Management.Settings.Source
  alias FermixCore.Providers.Descriptor
  alias FermixCore.Sandbox.Config, as: SandboxConfig
  alias FermixCore.Sandbox.ExternalEnv
  alias FermixCore.Tools.Media.Registry, as: MediaRegistry
  alias FermixCore.Tools.PlaceSearch.Backend, as: PlaceBackend
  alias FermixCore.Tools.PlaceSearch.Config, as: PlaceConfig
  alias FermixCore.Tools.WebSearch

  @sections [
    %{id: "computer_use", pane: "computer", title: "Computer use"},
    %{id: "computer_history", pane: "computer", title: "Computer history"},
    %{id: "harness", pane: "coding", title: "Coding harnesses"},
    %{id: "web_search", pane: "search", title: "Web search"},
    %{id: "generate_image", pane: "images", title: "Images"},
    %{id: "sandbox", pane: "sandbox", title: "Sandbox"}
  ]

  # Keyed by the wire spelling, not by an atom: the configured value is read
  # from the snapshot, and converting it would raise on a name this build does
  # not know, turning a hand-edited file into an unreadable pane rather than a
  # row showing the value in force.
  @search_labels %{
    "duckduckgo" => "DuckDuckGo",
    "tavily" => "Tavily",
    "exa" => "Exa",
    "parallel" => "Parallel",
    "brave" => "Brave",
    "perplexity" => "Perplexity",
    "firecrawl" => "Firecrawl"
  }

  # The key slot each search backend reads. DuckDuckGo needs none, which is why
  # it is the keyless default rather than an unconfigured one.
  @search_secrets %{
    "tavily" => :tavily_api_key,
    "exa" => :exa_api_key,
    "parallel" => :parallel_api_key,
    "brave" => :brave_api_key,
    "perplexity" => :perplexity_api_key,
    "firecrawl" => :firecrawl_api_key
  }

  @place_labels %{
    "apple_maps" => "Apple Maps",
    "computer" => "Apple Maps on your Mac",
    "brave" => "Brave"
  }

  @image_labels %{
    "openai" => "OpenAI",
    "xai" => "SpaceXAI",
    "google" => "Google"
  }

  @image_secrets %{
    "openai" => :openai_api_key,
    "xai" => :xai_api_key,
    "google" => :google_api_key
  }

  @vendor_labels %{"codex" => "Codex", "claude" => "Claude Code"}

  @sandbox_mode_hints %{
    strict: "Reads only what you name",
    standard: "Reads your Fermix home and what you name",
    open: "Reads anything you can read"
  }

  # One footer per sandbox name state that needs one (M45 §4.4). A stored and
  # allowed name needs none: the row's presence already says it all.
  @env_parked_footer "Stored, but commands do not get it until the name is allowed again."
  @env_unstored_footer "Not stored. Commands get it only if Fermix was started with it."
  @env_helper_footer "Read by a command set in the settings file."
  @env_alias_footer "Read from another variable in the environment Fermix was started with."
  @env_unstorable_footer "Fermix cannot store a value under this name. " <>
                           "Commands get it from the environment Fermix was started with."

  # The planner model row's words (M119 section 08), provisional until the
  # owner words them: the disclosure shown before a choice is saved, None's
  # hint, and why a saved entry cannot run (`planner_unavailable/1`).
  @planner_disclosure "A tested model reads your spoken command for the selected window. " <>
                        "It receives your current instruction and the window's control names. " <>
                        "Screenshots stay on this computer. Your provider may charge per request."
  @planner_none_hint "Fermix reads the command itself."
  @planner_dropped_hint "Fermix no longer offers this model. Choose another one."

  # Nobody sits at an Always On server, so it publishes neither its screen's
  # nor its history's (M97 §19.2).
  @screen_sections ~w(computer_use computer_history)

  @doc """
  Every section this module owns here, in publication order: on an Always On
  server (`Home.AlwaysOn.here?/1`), none of the screen's (`server_primary?:`
  says which for a test, or `:always_on` hands that rule its facts).
  """
  @spec sections(keyword()) :: [%{id: String.t(), pane: String.t(), title: String.t()}]
  def sections(opts \\ []) when is_list(opts) do
    if server_primary?(opts),
      do: Enum.reject(@sections, &(&1.id in @screen_sections)),
      else: @sections
  end

  @doc "Whether this module owns the named section here (`sections/1`'s options)."
  @spec owns?(String.t(), keyword()) :: boolean()
  def owns?(section, opts \\ []) when is_binary(section) and is_list(opts),
    do: Enum.any?(sections(opts), &(&1.id == section))

  @doc """
  The rows of one owned section. `host:` (`BootProfile.host/0`'s shape) names
  the build for a test, and `computers_opts:` the home's computers
  (`PlaceSearch.Backend.resolve/2`'s `records:` and `version:`); the search
  section's place search options are the ones this build can run, its value
  the backend in force. `promise:` holds `ComputerHistory.Promise.facts/2`'s
  seams for the history switch's footer.
  """
  @spec rows(String.t(), Source.snapshot(), keyword()) :: [Row.t()]
  def rows(section, snapshot, opts \\ [])

  def rows("computer_use", snapshot, opts) do
    block = Source.core(snapshot, :computer_use)
    restart = Row.restart?(:computer_use)

    [
      Row.new("computer_use_enabled", :toggle, "Computer use",
        footer: "Runs as Fermix Computer Use, a separate signed helper.",
        value: Source.boolean(block, :enabled, false),
        restart: restart
      ),
      Row.new("computer_use_background", :toggle, "Work inside one window",
        footer:
          "Experimental. Fermix picks one window and works in it, and a small panel on " <>
            "screen shows which one, with pause and stop.",
        value: Source.boolean(block, :background, false),
        restart: restart
      ),
      planner_row(
        snapshot,
        block,
        Keyword.get_lazy(opts, :planner_offered, &PlannerModels.offered/0)
      )
    ]
  end

  def rows("computer_history", snapshot, opts) do
    block = Source.core(snapshot, :computer_history)
    restart = Row.restart?(:computer_history)
    # As this engine holds it: a computer holds none of the home's keys.
    here = ComputerHistoryConfig.normalize(block)

    [
      Row.new("computer_history_enabled", :toggle, "Computer history",
        footer: Promise.sentence(:footer, Promise.facts(here, Keyword.get(opts, :promise, []))),
        value: Source.boolean(block, :enabled, false),
        restart: restart
      ),
      Row.new("computer_history_apps", :list, "Apps",
        footer: "Only these apps are watched.",
        info: apps_info(Keyword.get_lazy(opts, :history_system, &ComputerHistory.system/0)),
        value: Source.strings(block, :apps),
        restart: restart
      ),
      summarizer_row(here, restart)
    ]
  end

  def rows("harness", snapshot, opts) do
    block = Source.core(snapshot, :harness)
    code? = opts[:coding_v] == 1
    label = if code?, do: "Default coding harness", else: "Preferred tool"
    hint = if code?, do: "This choice also affects which coding tools appear in chat."

    [
      Row.new("harness_default_vendor", :choice, label,
        footer: hint,
        value: Source.string(block, :default_vendor),
        options: [Row.option("", "No preference") | vendor_options()],
        restart: Row.restart?(:harness)
      )
    ]
  end

  def rows("web_search", snapshot, opts) do
    block = Source.tool(snapshot, :web_search)
    backend = Source.string(block, :backend, "duckduckgo")
    host = PlaceBackend.host(opts)
    place = place_backend(snapshot, [host: host] ++ Keyword.get(opts, :computers_opts, []))
    restart = Row.restart?(:tools)

    [
      Row.new("web_search_backend", :choice, "Web search",
        value: backend,
        options: search_options(),
        restart: restart
      ),
      Row.new("place_search_backend", :choice, "Place search",
        value: place,
        options: Enum.map(PlaceBackend.available(host), &place_option/1),
        restart: restart
      )
    ] ++ search_key_rows(snapshot, backend, place, restart)
  end

  def rows("generate_image", snapshot, _opts) do
    block = Source.tool(snapshot, :generate_image)
    backend = Source.string(block, :backend)
    restart = Row.restart?(:tools)

    [
      Row.new("image_backend", :choice, "Images",
        value: backend,
        options: Enum.map(MediaRegistry.providers(:image), &Row.option(&1, image_label(&1))),
        restart: restart
      ),
      Row.new("image_model", :choice, "Model",
        value: Source.string(block, :model),
        options: image_model_options(backend),
        suggestions: true,
        restart: restart
      )
    ] ++ image_key_row(snapshot, backend, restart)
  end

  def rows("sandbox", snapshot, _opts) do
    config = SandboxConfig.normalize(Map.get(snapshot, :sandbox))
    restart = Row.restart?(:sandbox)
    env_restart = Row.restart?([:sandbox, :env])

    [
      Row.new("sandbox_mode", :choice, "Sandbox",
        value: config.mode,
        options: Enum.map(SandboxConfig.modes(), &mode_option/1),
        restart: restart
      ),
      Row.new("sandbox_profile", :choice, "Command profile",
        value: Map.get(config.commands, :profile),
        options: Enum.map(SandboxConfig.command_profiles(), &Row.option(word(&1), title(&1))),
        restart: restart
      ),
      Row.new("sandbox_env_allow", :list, "Allowed environment variables",
        footer: "These are names only. Values are never shown here.",
        value: Map.get(config.env, :allow, []),
        restart: env_restart
      )
    ] ++ Enum.map(env_row_names(config.env), &env_row(config.env, &1, env_restart))
  end

  # None, then every offered entry that can run, then the saved entry when it
  # cannot, so the value in force is always an option the row shows.
  defp planner_row(snapshot, block, offered) when is_list(offered) do
    saved = Source.string(block, :window_planner)
    route = &PlannerModels.route(&1, Source.provider(snapshot, PlannerModels.provider(&1)))
    ready = for entry <- offered, match?({:ok, _route}, route.(entry)), do: entry

    Row.new("computer_use_window_planner", :choice, "Planner model",
      footer: @planner_disclosure,
      value: saved,
      options:
        [Row.option("", "None", hint: @planner_none_hint)] ++
          Enum.map(ready, &Row.option(Atom.to_string(&1), PlannerModels.label(&1))) ++
          unavailable_option(saved, offered, route),
      restart: Row.restart?([:computer_use, :window_planner])
    )
  end

  defp unavailable_option("", _offered, _route), do: []

  defp unavailable_option(saved, offered, route) do
    case PlannerModels.chosen(saved, offered, route) do
      {:ok, _route} -> []
      {:unavailable, why} -> [planner_unavailable(saved, why)]
    end
  end

  defp planner_unavailable(saved, why) do
    Row.option(saved, planner_label(PlannerModels.entry(saved), saved),
      hint: planner_hint(why),
      disabled: true
    )
  end

  # An ID no candidate has any more is the file's own word, so it is shown as
  # the literal it is.
  defp planner_label(nil, saved), do: "`#{saved}`"
  defp planner_label(entry, _saved), do: PlannerModels.label(entry)

  defp planner_hint(:dropped), do: @planner_dropped_hint

  defp planner_hint({:not_set_up, provider}),
    do: "Set up #{Descriptor.fetch!(provider).label} first."

  # Allowed names in allow-list order, then names still stored but no longer
  # allowed, sorted: removing a name from the list keeps its stored value, and
  # its row is how the operator reaches Remove.
  defp env_row_names(env) do
    allowed = Enum.uniq(env.allow)
    allowed ++ Enum.reject(ExternalEnv.managed_names(env), &(&1 in allowed))
  end

  # Presence comes from the settings file alone, never from a keychain read,
  # which is the contract every other secret row already keeps.
  defp env_row(env, name, restart) do
    key = Secrets.env_prefix() <> name

    case {ExternalEnv.source_kind(env, name), name in env.allow} do
      {:managed, true} ->
        Row.new(key, :secret, name, present: true, restart: restart)

      {:managed, false} ->
        env_secret_row(key, name, true, @env_parked_footer, restart)

      {:engine_env, _allowed} ->
        engine_env_row(key, name, restart)

      {:alias, _allowed} ->
        env_text_row(key, name, env.sources[name].name, @env_alias_footer, restart)

      {:helper, _allowed} ->
        env_text_row(key, name, nil, @env_helper_footer, restart)
    end
  end

  # Offering Add on a name every store refuses would be a control whose save
  # always fails, so a name Fermix cannot store says what is in force instead.
  defp engine_env_row(key, name, restart) do
    case ExternalEnv.validate_name(name) do
      :ok -> env_secret_row(key, name, false, @env_unstored_footer, restart)
      {:error, _reason} -> env_text_row(key, name, nil, @env_unstorable_footer, restart)
    end
  end

  defp env_secret_row(key, name, present, footer, restart),
    do: Row.new(key, :secret, name, present: present, footer: footer, restart: restart)

  defp env_text_row(key, name, value, footer, restart) do
    Row.new(key, :text, name, value: value, footer: footer, read_only: true, restart: restart)
  end

  # Read-only until the summarizer has an answer key of its own: a control whose
  # save always refuses is worse than a row that says what is in force. What
  # is in force for this machine's own sittings (`ComputerHistoryConfig.summarizer/1`):
  # `local` where it makes its own notes, else the home's route, a pinned
  # provider by its id.
  # Where this machine's local summarizer decides over a different one in
  # config.toml, the footer says so (`ComputerHistoryConfig.shadowed_route/1`).
  defp summarizer_row(here, restart) do
    value =
      case ComputerHistoryConfig.summarizer(here) do
        {:provider, provider} -> Atom.to_string(provider)
        summarizer -> Atom.to_string(summarizer)
      end

    footer =
      if ComputerHistoryConfig.shadowed_route(here),
        do: ComputerHistoryConfig.shadowed_footer()

    Row.new("computer_history_summarizer", :choice, "Summarize with",
      value: value,
      footer: footer,
      options: [
        Row.option("default_provider", "The primary provider"),
        Row.option("local", "On this Mac")
      ],
      read_only: true,
      restart: restart
    )
  end

  # A vendor that is not installed is still offered and still disabled, so the
  # pane says why rather than hiding the choice. Detection is `setup.detect`'s
  # job; a descriptor read never shells out.
  defp vendor_options do
    Enum.map(Vendors.vendors(), &Row.option(&1, Map.fetch!(@vendor_labels, &1)))
  end

  defp search_options do
    Enum.map(WebSearch.backend_names(), fn name ->
      word = Atom.to_string(name)
      Row.option(word, Map.fetch!(@search_labels, word), hint: search_hint(word))
    end)
  end

  defp search_hint("duckduckgo"), do: "Needs no key"
  defp search_hint(_name), do: nil

  # The value in force, from the one resolver: the configured backend, or the
  # home's default when none is set.
  defp place_backend(snapshot, resolve_opts) do
    snapshot
    |> Source.tool(:place_search)
    |> PlaceConfig.normalize()
    |> PlaceBackend.resolve(resolve_opts)
    |> Map.fetch!(:name)
    |> Atom.to_string()
  end

  defp place_option(backend) do
    word = Atom.to_string(backend)
    Row.option(word, Map.fetch!(@place_labels, word), hint: place_hint(backend))
  end

  defp place_hint(:apple_maps), do: "Needs no key"
  defp place_hint(:computer), do: "Needs a Mac with the Fermix app"
  defp place_hint(:brave), do: nil

  # The selected web backend's key, plus Brave's while place search runs on
  # Brave: one key serves both, so the row stands whenever either uses it.
  defp search_key_rows(snapshot, backend, place, restart) do
    place_key = if place == "brave", do: :brave_api_key
    keys = Enum.uniq(Enum.reject([Map.get(@search_secrets, backend), place_key], &is_nil/1))

    Enum.map(keys, fn key ->
      Row.new(Atom.to_string(key), :secret, search_key_label(key),
        footer: search_key_footer(key, backend, place),
        present: Source.secret_present?(snapshot, key),
        restart: restart
      )
    end)
  end

  defp search_key_label(key) do
    name = key |> Atom.to_string() |> String.replace_suffix("_api_key", "")
    "#{Map.fetch!(@search_labels, name)} key"
  end

  defp search_key_footer(:brave_api_key, "brave", "brave"), do: "Also powers place search."
  defp search_key_footer(:brave_api_key, _web, "brave"), do: "Powers place search."
  defp search_key_footer(_key, _web, _place), do: nil

  defp image_key_row(snapshot, backend, restart) do
    case Map.fetch(@image_secrets, backend) do
      {:ok, key} ->
        [
          Row.new(Atom.to_string(key), :secret, "#{image_label(backend)} key",
            present: Source.secret_present?(snapshot, key),
            restart: restart
          )
        ]

      :error ->
        []
    end
  end

  defp image_model_options(backend) do
    case MediaRegistry.supported_models(:image, backend) do
      {:ok, models} -> Enum.map(models, &Row.option(&1, &1))
      {:error, _reason} -> []
    end
  end

  defp image_label(backend), do: Map.get(@image_labels, backend, backend)

  # On Linux an entry is the app's name on the accessibility bus, matched
  # exactly (M97 stage 4, D1), which an app need not show anywhere; a Mac's
  # entries are its bundle ids, which its app picks for the owner.
  defp apps_info(:linux),
    do:
      "Each entry is an app's name on the accessibility bus, matched exactly, which can " <>
        "differ from the name the app shows. /history status names the listed apps that " <>
        "recorded nothing."

  defp apps_info(system) when system in [:macos, :other], do: nil

  defp mode_option(mode),
    do: Row.option(word(mode), title(mode), hint: Map.fetch!(@sandbox_mode_hints, mode))

  # An Always On server, by the rule computer history's recorder and Google
  # Meet ask (`Home.AlwaysOn.here?/1`, `opts`' `:always_on` its seams), so a
  # Linux computer that took the home back keeps its screen and history.
  defp server_primary?(opts) do
    Keyword.get_lazy(opts, :server_primary?, fn ->
      AlwaysOn.here?(Keyword.get(opts, :always_on, []))
    end)
  end

  defp word(value) when is_atom(value), do: Atom.to_string(value)
  defp title(value) when is_atom(value), do: value |> Atom.to_string() |> String.capitalize()
end
