defmodule FermixCore.Harness.Env do
  @moduledoc """
  Builds the full replacement environment, separately from executable and
  arguments. Only explicit CLI identity and approved names reach the child.
  Secret values must never appear in OS process listings or command logs.

  `HOME`, `PATH`, `TERM`, `USER` are reserved and supplied by the caller through
  the `:home`/`:path`/`:user` options (never from the `allowed_env` map). This
  module takes an already-resolved `allowed_env` map and enforces reservation +
  shape only — resolving permitted names through `Sandbox.Env` is the P1 adapter's
  job. No secret logic lives here.

  `USER` is process identity, not a secret: it names *who the child runs as*, the
  same way `HOME` names where its state lives. It is required because a vendor CLI
  can key its credential lookup on the account name — Claude Code on macOS reads
  its OAuth token from the Keychain item whose account is `$USER`, and with `USER`
  wiped it looks up the literal account `"unknown"`, finds nothing, and exits with
  "Not logged in · Please run /login". Passing it costs nothing (a uid already
  fixes the real privilege, and `HOME=/Users/<name>` already reveals the name) and
  omitting it silently un-authenticates every keychain-backed vendor.

  Every child also carries the mark (`mark/0`), whose name is reserved too: it
  says that Fermix started this CLI. What the owner installs in a CLI for the
  sessions they run by hand reads the mark and stays out of the ones Fermix runs.
  """

  # Neither KEY, SECRET nor TOKEN is in the name: Codex drops a variable whose
  # name holds one of them from the commands it runs.
  @mark "FERMIX_STARTED_CLI"
  @reserved ["HOME", "PATH", "TERM", "USER", @mark]
  @term "xterm-256color"
  @env_name_regex ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/

  @type reason ::
          :relative_binary
          | {:reserved_env, String.t()}
          | {:invalid_env_name, String.t()}
          | {:missing_opt, :home | :path | :user}
          | :invalid_env_value

  @type built :: %{executable: String.t(), args: [String.t()], env: %{String.t() => String.t()}}

  @type opt :: {:home, String.t()} | {:path, String.t()} | {:user, String.t()}

  @doc """
  What says that Fermix started a coding CLI. `build/4` adds it; an environment
  built elsewhere for a program that is or may be one (`Coding.Executor.Preset`,
  `Capabilities.MCP.StdioTransport`) merges it last.
  """
  @spec mark() :: %{String.t() => String.t()}
  def mark, do: %{@mark => "1"}

  @doc "The mark's name, for a script outside the engine that looks for it."
  @spec mark_name() :: String.t()
  def mark_name, do: @mark

  @doc "Separate the executable, its literal arguments and a complete replacement environment."
  @spec build(String.t(), [String.t()], %{optional(String.t()) => String.t()}, [opt()]) ::
          {:ok, built()} | {:error, reason()}
  def build(vendor_binary, argv, allowed_env, opts \\ [])
      when is_binary(vendor_binary) and is_list(argv) and is_map(allowed_env) and is_list(opts) do
    with :ok <- ensure_absolute(vendor_binary),
         :ok <- ensure_valid_names(allowed_env),
         :ok <- ensure_no_reserved(allowed_env),
         {:ok, home} <- fetch_opt(opts, :home),
         {:ok, path} <- fetch_opt(opts, :path),
         {:ok, user} <- fetch_opt(opts, :user) do
      identity = %{"HOME" => home, "PATH" => path, "TERM" => @term, "USER" => user}
      env = allowed_env |> Map.merge(identity) |> Map.merge(mark())

      if Enum.all?(env, &valid_value?/1),
        do: {:ok, %{executable: vendor_binary, args: argv, env: env}},
        else: {:error, :invalid_env_value}
    end
  end

  defp valid_value?({_, value}), do: is_binary(value) and not String.contains?(value, <<0>>)

  defp ensure_absolute("/" <> _rest), do: :ok
  defp ensure_absolute(_relative), do: {:error, :relative_binary}

  # A forged name containing "=" must never shadow a reserved identity field.
  defp ensure_valid_names(allowed_env) do
    case Enum.find(Map.keys(allowed_env), fn name -> not valid_name?(name) end) do
      nil -> :ok
      name -> {:error, {:invalid_env_name, name}}
    end
  end

  defp valid_name?(name) when is_binary(name), do: Regex.match?(@env_name_regex, name)
  defp valid_name?(_name), do: false

  defp ensure_no_reserved(allowed_env) do
    case Enum.find(@reserved, fn name -> Map.has_key?(allowed_env, name) end) do
      nil -> :ok
      name -> {:error, {:reserved_env, name}}
    end
  end

  defp fetch_opt(opts, key) do
    case Keyword.get(opts, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _absent_or_invalid -> {:error, {:missing_opt, key}}
    end
  end
end
