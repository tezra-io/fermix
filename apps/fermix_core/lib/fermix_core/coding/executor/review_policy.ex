defmodule FermixCore.Coding.Executor.ReviewPolicy do
  @moduledoc """
  The review process only sees an owner-confirmed evidence packet over
  stdin. It has an empty working directory, no inherited session, and a
  provider-specific launch that removes filesystem and automation tools.
  A profile we cannot isolate is unavailable for review.
  """
  require Logger
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.Identity
  alias FermixCore.Sandbox.PathPolicy

  @codex ~w(hooks plugins shell_tool view_image image_generation browser_use in_app_browser shell_snapshot goals memories)
  @settings [
    "agents.enabled=false",
    "web_search=\"disabled\"",
    "project_doc_max_bytes=0",
    "memories.use_memories=false"
  ]
  @denied {:error, :review_unavailable}

  @spec settings(String.t(), keyword()) :: {:ok, map()} | {:error, atom()}
  def settings("claude", opts) when is_list(opts) do
    flags = [
      "--no-session-persistence",
      "--tools",
      "",
      "--strict-mcp-config",
      "--mcp-config",
      Jason.encode!(%{mcpServers: %{}}),
      "--disable-slash-commands",
      "--setting-sources",
      "",
      "--settings",
      Jason.encode!(%{disableAllHooks: true}),
      "--no-chrome"
    ]

    {:ok,
     %{flags: flags, permissions: %{"mode" => "plan"}, digest: Protocol.digest(%{flags: flags})}}
  end

  def settings("codex", opts) when is_list(opts) do
    profile = Identity.profile_dir("codex", opts)

    with true <- clear?(profile),
         {:ok, config} <- config(profile),
         true <- compatible?(config),
         {:ok, keys} <- server_names(config) do
      overrides = @settings ++ Enum.map(keys, &"mcp_servers.#{&1}.enabled=false")
      flags = Enum.flat_map(@codex, &["--disable", &1]) ++ Enum.flat_map(overrides, &["-c", &1])
      permissions = %{"approval" => "on-request", "reviewer" => "user", "sandbox" => "read-only"}

      {:ok,
       %{
         flags: flags,
         permissions: permissions,
         digest: Protocol.digest(%{config: config, flags: flags})
       }}
    else
      _ -> @denied
    end
  end

  defp clear?(profile) do
    Enum.all?(~w(AGENTS.md AGENTS.override.md managed_config.toml), fn name ->
      File.lstat(Path.join(profile, name)) == {:error, :enoent}
    end)
  end

  defp config(root) do
    path = Path.join(root, "config.toml")

    case File.lstat(path) do
      {:ok, %{type: :regular, size: n}} when n <= 524_288 ->
        with {:ok, bytes} <- File.read(path), do: TomlElixir.decode(bytes)

      {:error, :enoent} ->
        {:ok, %{}}

      _ ->
        @denied
    end
  end

  defp compatible?(config) when is_map(config) do
    blocked = ~w(notify profile developer_instructions model_instructions_file instructions
       experimental_instructions_file experimental_compact_prompt_file)
    Enum.all?(blocked, &(not Map.has_key?(config, &1)))
  end

  defp server_names(config) do
    case Map.get(config, "mcp_servers", %{}) do
      servers when is_map(servers) and map_size(servers) <= 64 ->
        keys = Map.keys(servers)

        if Enum.all?(keys, &Regex.match?(~r/\A[A-Za-z0-9_-]{1,100}\z/, &1)),
          do: {:ok, Enum.sort(keys)},
          else: @denied

      _ ->
        @denied
    end
  end

  @spec isolated(map(), keyword(), function()) :: term()
  def isolated(policy, opts, fun) when is_map(policy) and is_list(opts) and is_function(fun, 1) do
    with {:ok, dir} <- scratch() do
      try do
        fun.(Keyword.merge(opts, review: policy, probe_dir: dir))
      after
        release(dir)
      end
    end
  end

  @spec flags(keyword()) :: [String.t()]
  def flags(opts) when is_list(opts) do
    case Keyword.fetch(opts, :review) do
      {:ok, %{flags: flags}} -> flags
      :error -> []
    end
  end

  @doc """
  The flags `policy`'s review launches with. Claude Code takes one
  `--settings`, so where it offers its Ultracode switch (`ultracode` is what
  the CLI reports, nil where it offers none) the policy's own carries it off.
  """
  @spec launch_flags(map(), boolean() | nil) :: [String.t()]
  def launch_flags(%{flags: flags}, nil) when is_list(flags), do: flags

  def launch_flags(%{flags: flags}, ultracode) when is_list(flags) and is_boolean(ultracode) do
    {before, ["--settings", settings | rest]} = Enum.split_while(flags, &(&1 != "--settings"))
    off = settings |> Jason.decode!() |> Map.put("ultracode", false) |> Jason.encode!()
    before ++ ["--settings", off | rest]
  end

  @spec scratch() :: {:ok, String.t()} | {:error, term()}
  def scratch do
    with {:ok, tmp} <- PathPolicy.resolve_links(System.tmp_dir!()),
         dir = Path.join(tmp, "fermix-review-" <> Protocol.id()),
         :ok <- File.mkdir(dir) do
      case File.chmod(dir, 0o700) do
        :ok ->
          {:ok, dir}

        {:error, why} ->
          clear(dir)
          {:error, why}
      end
    end
  end

  @spec release(String.t() | nil) :: :ok
  def release(nil), do: :ok

  def release(dir) when is_binary(dir) do
    case clear(dir) do
      :ok ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Logger.error("Cannot discard the empty review folder: #{inspect(reason)}")
    end
  end

  @spec clear(String.t()) :: :ok | {:error, term()}
  def clear(dir) when is_binary(dir) do
    if Regex.match?(~r/\Afermix-review-[0-9a-f]{32}\z/, Path.basename(dir)),
      do: File.rmdir(dir),
      else: @denied
  end
end
