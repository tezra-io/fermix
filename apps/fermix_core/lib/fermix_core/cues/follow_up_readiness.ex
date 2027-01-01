defmodule FermixCore.Cues.FollowUpReadiness do
  @moduledoc """
  Whether a watcher's follow-up can run now (M60_WATCHER_CODING_RUNS.md §3.2):
  the one check `manage_watcher` runs when a follow-up is set up and
  `Cues.FollowUps.held/2` runs at every trigger. Every tool the follow-up names
  must be one this computer offers, and a family with its own readiness says
  what is missing in its own words, with where to fix it:

    * **A coding run** (`Tools.CodingRun`): coding harnesses on and allowed
      (`[fermix_core.harness] enabled`, `approved`), and one of those a run can start
      (`Harness.Vendors`) ready: its program on `PATH`, and signed in
      (`Vendors.auth_state/2`). A sign-in Fermix never reads, such as one in the Mac
      keychain, is `:unverified` and counts as signed in, unless the harness's last
      run here failed to sign in (`Harness.SignIn`'s mark, M98 D10). Which one a run
      starts is the run's own answer: when that one cannot, the run fails and says so.
    * **Plugins**: a tool no capability carries is looked up in the plugins'
      manifests, and the plugin that declares it is named with its state
      (`Plugins.Status`).
    * **Channels**: the channel the follow-up reports to is turned on and set
      up (`Readiness.channel_enabled?/1`, `Readiness.channel_configured?/1`).
    * **Folders**: every absolute path its instructions name (`~/`, the
      sandbox's home folder, or `/` and a folder at the top of this computer,
      so a URL, a relative path, an API route or a slash command is none; at
      most 10) is inside the sandbox's roots as the follow-up's run meets
      them: unattended, so with no request folder (`Sandbox.Mode.effective_roots/1`)
      and nobody to approve a folder. `Sandbox.PathPolicy.allowed_path?/4` is
      the gate every file tool's read and write ends in; a path that does not
      exist yet (a report folder the run makes) is judged where it would be
      made. One outside the roots names the grant that opens it, one the
      sandbox blocks names the setting.

  A tool no capability carries and no plugin declares is named as not set up.

  `unoffered/2` is the setup's stricter half: `manage_watcher` writes no
  follow-up that names a tool this computer does not offer at all (no
  capability carries it), since a tool loaded later was never checked against
  the turn that set the follow-up up. A tool it offers that is not ready yet
  (a coding harness signed out, a plugin not connected) is written, held.
  `unopenable/2` is its half for the folders: no grant opens a path the
  sandbox protects, and Fermix checks at most 10, so instructions naming
  either are not written, while a folder a grant would open is written, held.
  At a trigger (instructions changed another way) either holds it, in the same
  words.

  Cheap reads only, since the scheduler asks at every trigger: the
  application's config, `PATH` lookups, a harness's sign-in file, this
  machine's sign-in marks (a read-only connection to its coding store), the plugin
  manifests and the auth file, and for instructions that name a path, the
  sandbox's roots and the folders on each path's way. Never a subprocess, the
  network or the keychain, so a plugin whose host runtime is a program on this
  computer is named not ready without its runtime's rung, whose check runs
  that program.

  Seams (opts): `:capability_registry`, `:harness_config` (the
  `[fermix_core.harness]` keyword), `:vendor_opts` (`Harness.Vendors`'
  `:find_executable`, `:codex_home` and `:claude_config_dir`), `:sign_in`
  (`Harness.SignIn`'s `:path`, `:stat` and `:machine`), `:plugins` (a
  0-arity function answering `{:ok, [Plugin.t()]}`), `:plugin_status` (a
  1-arity function of a plugin answering its status), `:channel_ready?` (a
  1-arity function of a channel's config key) and `:sandbox_config` (the
  sandbox, default the live one).
  """

  require Logger

  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Harness.Config, as: HarnessConfig
  alias FermixCore.Harness.SignIn
  alias FermixCore.Harness.Vendors
  alias FermixCore.Plugins.Registry, as: PluginRegistry
  alias FermixCore.Plugins.Status, as: PluginStatus
  alias FermixCore.Readiness
  alias FermixCore.Sandbox.Config, as: SandboxConfig
  alias FermixCore.Sandbox.Mode
  alias FermixCore.Sandbox.PathPolicy
  alias FermixCore.Tools.CodingRun

  @seams [
    :harness_config,
    :vendor_opts,
    :sign_in,
    :plugins,
    :plugin_status,
    :channel_ready?,
    :sandbox_config
  ]

  # The report platforms whose channel has a switch and credentials to set up;
  # the phone and the Mac app are reached through a paired device instead.
  @channel_keys %{
    "telegram" => :telegram,
    "slack" => :slack,
    "discord" => :discord,
    "whatsapp" => :whatsapp
  }
  @channel_names %{
    telegram: "Telegram",
    slack: "Slack",
    discord: "Discord",
    whatsapp: "WhatsApp"
  }

  @agents_off "Coding harnesses are turned off: turn them on in the coding harnesses settings."
  @agents_not_allowed "Coding harnesses are not allowed on this computer yet: allow them in " <>
                        "the coding harnesses settings."

  # The most paths the instructions may name; past it the follow-up is refused
  # at setup and held at a trigger, never checked in part.
  @max_paths 10
  # A path as the instructions write it: `~/` or `/`, never after a letter, a
  # dot, a colon or a slash (a URL, `./bin`, `origin/dev`), running to a space,
  # a quote or a bracket and never ending on a sentence's punctuation.
  @path ~r/(?<![\w.~\/:])~?\/[^\s`"'<>()\[\]{},;|]*[^\s`"'<>()\[\]{},;|.:!?]/u

  @doc "The opts this check reads beyond `:capability_registry`, for a caller to pass on."
  @spec seams() :: [atom()]
  def seams, do: @seams

  @doc """
  Whether follow-up `job` (its `allowed_tools`, the folders its `task_prompt`
  names and its delivery) can run now: `:ready`, or Fermix's sentence naming
  what is missing and where to fix it.
  """
  @spec check(map(), keyword()) :: :ready | {:not_ready, String.t()}
  def check(%{allowed_tools: tools} = job, opts) when is_list(tools) and is_list(opts) do
    {coding, others} = Enum.split_with(tools, &(&1 == CodingRun.name()))

    sentences =
      if(coding == [], do: [], else: coding_gaps(opts)) ++
        plugin_gaps(Enum.reject(others, &registered?(&1, opts)), opts) ++
        folder_gaps(job, opts) ++ delivery_gap(job, opts)

    case Enum.uniq(sentences) do
      [] -> :ready
      sentences -> {:not_ready, Enum.join(sentences, " ")}
    end
  end

  @doc """
  Fermix's sentence naming what is missing for the tools of `tools` this
  computer does not offer (no capability carries them: a program not found, a
  plugin not installed), in each family's words, or nil when it offers them
  all. A follow-up naming one is not written (§3.2).
  """
  @spec unoffered([String.t()], keyword()) :: String.t() | nil
  def unoffered(tools, opts) when is_list(tools) and is_list(opts) do
    case Enum.reject(tools, &registered?(&1, opts)) do
      [] ->
        nil

      missing ->
        {:not_ready, sentence} = check(%{allowed_tools: missing}, opts)
        sentence
    end
  end

  @doc """
  Fermix's sentence for what no grant fixes in the paths `instructions` names
  (a path the sandbox protects, or more than #{@max_paths} paths), or nil. A
  follow-up whose instructions say one is not written (§3.2).
  """
  @spec unopenable(String.t(), keyword()) :: String.t() | nil
  def unopenable(instructions, opts) when is_binary(instructions) and is_list(opts) do
    case instructions |> denials(opts) |> Enum.filter(&for_good?/1) do
      [] -> nil
      denials -> denials |> Enum.map(&folder_words/1) |> Enum.uniq() |> Enum.join(" ")
    end
  end

  # --- a coding run -----------------------------------------------------------------

  # Coding harnesses on and allowed, the tool loaded (it is when Fermix starts, once one of
  # them is installed), then one of those installed that can run.
  defp coding_gaps(opts) do
    config = harness_config(opts)

    cond do
      not HarnessConfig.enabled?(config) -> [@agents_off]
      not HarnessConfig.approved?(config) -> [@agents_not_allowed]
      not registered?(CodingRun.name(), opts) -> [not_loaded(opts)]
      true -> opts |> vendor_opts() |> Vendors.found() |> run_gaps(opts)
    end
  end

  # Which of them the run starts is its own answer, and it says so itself when that one
  # cannot. So nothing is read out of the instructions here, and nothing waits while one can.
  defp run_gaps([], opts), do: [none_installed(opts)]

  defp run_gaps(found, opts) do
    gaps = Enum.map(found, &agent_gap(&1, opts))
    if nil in gaps, do: [], else: gaps
  end

  defp agent_gap(vendor, opts) do
    cond do
      Vendors.auth_state(vendor, vendor_opts(opts)) == :absent -> signed_out(vendor)
      marked?(vendor, opts) -> SignIn.marked_sentence(vendor, machine(opts))
      true -> nil
    end
  end

  # Marks that cannot be read hold nothing; the reason is logged, and doctor's
  # coding harness row says the marks are unreadable.
  defp marked?(vendor, opts) do
    case SignIn.marks(sign_in_opts(opts)) do
      {:ok, marks} ->
        Map.has_key?(marks, vendor)

      {:error, reason} ->
        Logger.warning("follow-up readiness: sign-in marks could not be read: #{inspect(reason)}")
        false
    end
  end

  defp machine(opts), do: SignIn.machine_word(sign_in_opts(opts))

  defp sign_in_opts(opts) do
    Keyword.merge([vendor_opts: vendor_opts(opts)], Keyword.get(opts, :sign_in, []))
  end

  defp vendor_opts(opts), do: Keyword.get(opts, :vendor_opts, [])

  defp not_loaded(opts) do
    case Vendors.found(vendor_opts(opts)) do
      [] ->
        none_installed(opts)

      found ->
        "#{labels(found, " and ")} came to this computer after Fermix started: restart Fermix " <>
          "to use coding harnesses."
    end
  end

  defp none_installed(opts) do
    "No coding harness is installed on this computer: install " <>
      "#{labels(Vendors.vendors(vendor_opts(opts)), " or ")}, then restart Fermix."
  end

  defp signed_out(vendor) do
    "#{Harnesses.label(vendor)} is not signed in on this computer: run " <>
      "`#{Harnesses.fetch!(vendor).login_command()}` in a terminal there and sign in."
  end

  defp labels(vendors, joined_by), do: Enum.map_join(vendors, joined_by, &Harnesses.label/1)

  defp registered?(tool, opts) do
    registry = Keyword.get(opts, :capability_registry, CapabilityRegistry)
    match?({:ok, _capability}, CapabilityRegistry.find(registry, tool))
  end

  # --- plugins ----------------------------------------------------------------------

  defp plugin_gaps([], _opts), do: []

  defp plugin_gaps(tools, opts) do
    plugins = plugins(opts)

    {owned, unknown} =
      tools
      |> Enum.map(&{&1, Enum.find(plugins, fn plugin -> declares?(plugin, &1) end)})
      |> Enum.split_with(fn {_tool, plugin} -> plugin end)

    Enum.map(owned, fn {tool, plugin} -> plugin_gap(plugin, tool, opts) end) ++
      not_set_up(Enum.map(unknown, &elem(&1, 0)))
  end

  # The plugins are read only to name one; unreadable, the tool is named alone.
  defp plugins(opts) do
    case Keyword.get(opts, :plugins, &PluginRegistry.list/0).() do
      {:ok, plugins} when is_list(plugins) ->
        plugins

      {:error, reason} ->
        Logger.warning("Follow-up readiness could not read the plugins: #{inspect(reason)}")
        []
    end
  end

  defp declares?(plugin, tool), do: Enum.any?(plugin.tools, &(Map.get(&1, "name") == tool))

  defp plugin_gap(plugin, tool, opts) do
    title = plugin.display_name || plugin.name

    if runtime_program?(plugin),
      do: "#{title} is not ready, so #{tool} is not offered: check it under Plugins in settings.",
      else: plugin_words(plugin_status(plugin, opts), title, tool)
  end

  defp runtime_program?(%{runtime: %{"kind" => "remote_mcp"}}), do: false
  defp runtime_program?(%{runtime: runtime}), do: is_map(runtime)

  defp plugin_status(plugin, opts),
    do: Keyword.get(opts, :plugin_status, &PluginStatus.status/1).(plugin)

  defp plugin_words(:not_configured, title, _tool),
    do: "#{title} is turned off: turn it on under Plugins in settings."

  defp plugin_words(status, title, _tool)
       when status in [
              :needs_auth,
              :reauthorization_required,
              :wrong_region,
              :needs_client_config
            ],
       do: "#{title} is not connected: connect it under Plugins in settings."

  defp plugin_words(:needs_secret, title, _tool),
    do: "#{title} is waiting for its token: add it under Plugins in settings."

  defp plugin_words(status, title, _tool)
       when status in [:needs_config, :needs_workspace, :invalid_remote_config],
       do: "#{title} is waiting for a setting: finish it under Plugins in settings."

  defp plugin_words(status, title, _tool) when status in [:not_installed, :incompatible],
    do: "#{title} is not installed on this build of Fermix: install it under Plugins in settings."

  defp plugin_words(:ready, title, tool),
    do: "#{title} does not offer #{tool} now: check its settings under Plugins in settings."

  defp plugin_words(_status, title, tool),
    do: "#{title} is not ready, so #{tool} is not offered: check it under Plugins in settings."

  defp not_set_up([]), do: []

  defp not_set_up([tool]),
    do: [
      "#{tool} is not set up on this computer (its program was not found or its plugin is " <>
        "not installed)."
    ]

  defp not_set_up(tools),
    do: [
      "#{Enum.join(tools, ", ")} are not set up on this computer (a program was not found " <>
        "or a plugin is not installed)."
    ]

  # --- folders ----------------------------------------------------------------------

  defp folder_gaps(%{task_prompt: instructions}, opts) when is_binary(instructions),
    do: instructions |> denials(opts) |> Enum.map(&folder_words/1)

  defp folder_gaps(_job, _opts), do: []

  # What the sandbox says of each path the instructions name, as the follow-up's
  # run meets it: unattended, so with no request folder. More paths than the
  # bound are one denial.
  defp denials(instructions, opts) do
    case paths(instructions) do
      [] -> []
      paths when length(paths) > @max_paths -> [:too_many]
      paths -> sandbox_denials(paths, sandbox_config(opts))
    end
  end

  defp sandbox_denials(paths, config) do
    protected = PathPolicy.protected_paths(config)
    roots = Mode.effective_roots(config)

    for path <- paths,
        {:error, denial} <- [
          PathPolicy.allowed_path?(in_home(path, config), config, protected, roots)
        ],
        do: denial
  end

  # The distinct paths on this computer, at most one past the bound: `~/`
  # always, and `/` when its top folder is here.
  defp paths(instructions) do
    @path
    |> Regex.scan(instructions)
    |> Stream.map(&hd/1)
    |> Stream.filter(&local?/1)
    |> Stream.uniq()
    |> Enum.take(@max_paths + 1)
  end

  defp local?("~/" <> _rest), do: true
  defp local?("/" <> rest), do: File.dir?("/" <> hd(String.split(rest, "/", parts: 2)))

  # `~/` is the sandbox's home folder, the one its protected paths sit in.
  defp in_home("~/" <> rest, config), do: Path.join(config.os_home, rest)
  defp in_home(path, _config), do: path

  defp for_good?(:too_many), do: true
  defp for_good?({:protected_path, _path}), do: true
  defp for_good?(_grant_fixes_it), do: false

  defp folder_words({:outside_root, path}) do
    "Fermix can't open `#{path}` yet: grant it with `/grant path #{path}` in chat, or " <>
      "`fermix grant path #{path}` in a terminal on Linux."
  end

  defp folder_words({:blocked_root, path}) do
    "Fermix can't open `#{path}`: the sandbox blocks it, and no grant reaches inside a " <>
      "blocked folder: take it out of `[sandbox] blocked_roots` in the settings file, then " <>
      "restart Fermix."
  end

  defp folder_words({:protected_path, path}) do
    "Fermix never opens `#{path}`: the sandbox protects it in every mode, even with a " <>
      "grant, so leave it out of the follow-up's instructions."
  end

  defp folder_words(:too_many) do
    "The follow-up's instructions name more than #{@max_paths} folders, more than Fermix " <>
      "checks before a run: name at most #{@max_paths}."
  end

  defp sandbox_config(opts),
    do: SandboxConfig.normalize(Keyword.get_lazy(opts, :sandbox_config, &SandboxConfig.current/0))

  # --- channels ---------------------------------------------------------------------

  defp delivery_gap(%{delivery_target: target}, opts) when is_map(target) do
    platform = Map.get(target, "platform") || Map.get(target, :platform)

    with {:ok, key} <- Map.fetch(@channel_keys, to_string(platform)),
         false <- channel_ready?(key, opts) do
      [
        "#{Map.fetch!(@channel_names, key)}, where the follow-up reports, is not set up: " <>
          "set it up under Channels in settings."
      ]
    else
      _ready_or_no_channel -> []
    end
  end

  defp delivery_gap(_job, _opts), do: []

  defp channel_ready?(key, opts) do
    ready? =
      Keyword.get(opts, :channel_ready?, fn channel ->
        Readiness.channel_enabled?(channel) and Readiness.channel_configured?(channel)
      end)

    ready?.(key)
  end

  defp harness_config(opts),
    do:
      Keyword.get_lazy(opts, :harness_config, fn ->
        Application.get_env(:fermix_core, :harness, [])
      end)
end
