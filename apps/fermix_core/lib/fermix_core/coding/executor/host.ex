defmodule FermixCore.Coding.Executor.Host do
  @moduledoc """
  Evidence from the executing account's unmodified CLI. Passive checks never
  start a program. An explicit owner check may make a bounded native status
  query through the worker. No token, raw response or credential path leaves
  this boundary. Code follows whatever account the CLI is signed in to; the
  account's opaque handle names which one, for sign-in alerts and for a kept
  session loaded under another.
  """
  require Logger

  alias FermixCore.Coding.Executor.CodexRPC
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Executor.Provider
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.Identity
  alias FermixCore.Harness.Vendors

  # What the CLI did during a check: it gave no release, an unreadable answer
  # or too much output, exited, refused or left a request unanswered, stopped
  # reading, or could not be started where it was found.
  @cli_faults ~w(unverified_cli unreadable_answer cli_exited rpc_timeout rpc_rejected
                 unexpected_request invalid_vendor_frame rpc_limit output_limit
                 cli_unavailable input_stalled port_closed)a

  @doc """
  A passive hint only. Credential contents never enter the observer or its
  database. The program is the one `opts` find (`Vendors.binary/2`).
  """
  @spec mark(map(), keyword()) :: tuple()
  def mark(%{vendor: v, dir: dir}, opts \\ [])
      when is_binary(dir) and is_list(opts) do
    _harness = Harnesses.fetch!(v)

    opts =
      if v == "codex",
        do: Keyword.put(opts, :codex_home, dir),
        else: Keyword.put(opts, :claude_config_dir, Path.dirname(dir))

    program =
      case Vendors.binary(v, opts) do
        {:ok, exe} -> stamp(exe)
        {:error, why} -> why
      end

    {program, stamp(Vendors.sign_in_file(v, opts)), profile_mark(v, dir)}
  end

  defp profile_mark("codex", _), do: :file

  # Claude rewrites .claude.json on ordinary session activity. It is
  # neither the credential store nor proof of an account switch. Its CLI
  # settings can change the configured login source. Keychain identity is
  # checked by the CLI on account verification and before a new turn.
  defp profile_mark("claude", dir), do: stamp(Path.join(Path.dirname(dir), "settings.json"))

  @doc "What a file's stat says of it, or why there is none: `:absent` for no file named."
  @spec stamp(Path.t() | nil) :: tuple() | atom()
  def stamp(nil), do: :absent

  def stamp(file) when is_binary(file) do
    case File.stat(file, time: :posix) do
      {:ok, s} -> {s.inode, s.mtime, s.ctime, s.size}
      {:error, why} -> why
    end
  end

  @doc """
  The CLI's version and the account it is signed in to. `opts[:version]` is the
  version already known of the program as it is now (`AccountCheck`), and then
  only the account is asked for; otherwise both are asked at once, each with its
  own bound.
  """
  @spec check(String.t(), keyword()) :: map()
  def check(vendor, opts \\ []) when is_list(opts) do
    _harness = Harnesses.fetch!(vendor)

    result =
      case {Keyword.get(opts, :deployment, :owner), Vendors.binary(vendor, opts)} do
        {:managed, _} -> unavailable(vendor, :not_permitted)
        {:owner, {:error, :cli_unavailable}} -> unavailable(vendor, :missing)
        {:owner, {:ok, program}} -> accessible(vendor, program, opts)
      end

    Map.put(result, :checked_at, System.system_time(:second))
  end

  @spec passive(String.t(), keyword()) :: map()
  def passive(vendor, opts \\ []) when is_list(opts) do
    _harness = Harnesses.fetch!(vendor)

    if Vendors.available?(vendor, opts) do
      case Vendors.auth_state(vendor, opts) do
        :authenticated -> unavailable(vendor, :login_found)
        :unverified -> unavailable(vendor, :unverified)
        :absent -> unavailable(vendor, :missing_login)
      end
    else
      unavailable(vendor, :missing)
    end
  end

  defp accessible(vendor, program, opts) do
    case File.stat(program) do
      {:ok, %{type: :regular, mode: mode}} when Bitwise.band(mode, 0o111) > 0 ->
        checked(vendor, program, opts)

      {:error, :enoent} ->
        unavailable(vendor, :missing)

      _ ->
        unavailable(vendor, :forbidden)
    end
  end

  defp checked(v, program, opts) do
    started = System.monotonic_time(:millisecond)

    case answers(v, program, opts) do
      {{:error, reason}, _account} -> failed(v, "version", reason, started)
      {{:ok, version}, %{} = found} -> Map.put(found, :version, version)
      {{:ok, version}, {step, why}} -> Map.put(failed(v, step, why, started), :version, version)
    end
  end

  # The version and the sign-in are two questions of the same program, and
  # neither needs the other's answer.
  defp answers(v, program, opts) do
    case Keyword.fetch(opts, :version) do
      {:ok, version} when is_binary(version) ->
        {{:ok, version}, verify(v, program, opts)}

      :error ->
        release = Task.async(fn -> Provider.release(v, program, opts) end)
        account = verify(v, program, opts)
        {Task.await(release, :infinity), account}
    end
  end

  # The account's record, or the step that failed and why.
  defp verify("claude", program, opts) do
    with {:ok, spec} <- Native.setup("claude", program, ["auth", "status", "--json"], opts),
         {:ok, %{exit: exit, stdout: data, truncated?: false}} when exit in [0, 1] <-
           Native.run(spec, opts),
         {:ok, %{} = info} <- Jason.decode(data) do
      claude(info, exit, opts)
    else
      # A decode error holds the CLI's output, which never reaches the log.
      {:error, %Jason.DecodeError{}} -> {"auth status", :unreadable_answer}
      {:error, reason} -> {"auth status", reason}
      _ -> {"auth status", :unreadable_answer}
    end
  end

  defp verify("codex", program, opts) do
    Native.with_manager(opts, fn worker ->
      # Its one call after initialize: account/read.
      session = Keyword.merge(opts, worker: worker, timeout_ms: CodexRPC.session_ms(0, 1))

      case CodexRPC.open(program, session) do
        {:ok, conn} -> read_account(conn, opts)
        {:error, reason} -> {"open", reason}
      end
    end)
  end

  # As at open, a failed exchange decides the check before its close does.
  defp read_account(conn, opts) do
    result = CodexRPC.call(conn, 2, "account/read", %{refreshToken: false})

    case {result, CodexRPC.close(conn)} do
      {{:ok, _, _}, :ok} -> codex(result, opts)
      {{:error, reason}, _closed} -> {"account read", reason}
      {_read, {:error, reason}} -> {"close", reason}
    end
  end

  # One line per failed check, at the step that failed. Reasons are Fermix's
  # own terms: no account data, token or CLI output is ever among them.
  defp failed(vendor, step, reason, started) do
    state = state_after(reason)
    ms = System.monotonic_time(:millisecond) - started

    Logger.warning(
      "Coding harness check for #{vendor} failed at #{step}: #{inspect(reason)} " <>
        "after #{ms} ms, so it reads #{state}"
    )

    unavailable(vendor, state)
  end

  defp state_after(reason), do: if(cli_fault?(reason), do: :unverified, else: :worker_unavailable)

  @doc """
  Whether a check or a settings probe failed by the CLI's own doing. Every
  other reason is the worker's or the engine's own: it could not be booted or
  prepared, is suspended or gone, was lost, missed its own bound or
  mismatched. A reason no clause names reads that way, and the log names it.
  """
  @spec cli_fault?(term()) :: boolean()
  def cli_fault?(reason) when reason in @cli_faults, do: true
  def cli_fault?({:timeout, _limit}), do: true
  def cli_fault?({:output_limit, _close}), do: true
  def cli_fault?({:cleanup_unconfirmed, :process_group}), do: true
  def cli_fault?(_worker_or_engine), do: false

  defp claude(%{"loggedIn" => false}, _, _), do: unavailable("claude", :signed_out)

  defp claude(%{"loggedIn" => true, "authMethod" => method} = info, 0, opts) do
    billing =
      case method do
        value when value in ["claude.ai", "oauth", "claudeAi", "subscription"] -> :subscription
        value when value in ["apiKey", "api_key", "apiKeyHelper", "console"] -> :api
        _ -> :unknown
      end

    identity = info["accountUuid"] || info["email"]

    binding =
      bind("claude", billing, identity, info["orgId"], opts)
      |> label(info["orgName"], info["email"])

    expiry(
      binding,
      info["loginExpiresAt"],
      Keyword.get_lazy(opts, :now, fn -> System.system_time(:second) end)
    )
  end

  defp claude(_, _, _), do: unavailable("claude", :unverified)

  defp expiry(%{ready: true} = record, value, now) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _} -> expiry(record, DateTime.to_unix(dt), now)
      {:error, _invalid} -> unavailable(record.vendor, :unverified)
    end
  end

  defp expiry(%{ready: true} = record, n, now) when is_integer(n) and n > 10_000_000_000,
    do: expiry(record, div(n, 1000), now)

  defp expiry(%{ready: true} = record, n, now) when is_integer(n) do
    cond do
      n <= now -> unavailable(record.vendor, :expired)
      n - now <= 7 * 86_400 -> Map.merge(record, %{state: :expiring, expires_at: n})
      true -> Map.put(record, :expires_at, n)
    end
  end

  defp expiry(record, _absent, _now), do: record

  @doc false
  @spec codex(term(), keyword()) :: map()
  def codex({:ok, %{"account" => nil}, _}, _), do: unavailable("codex", :signed_out)

  def codex({:ok, %{"account" => %{"type" => "chatgpt"} = account} = info, _}, opts) do
    bind(
      "codex",
      :subscription,
      info["userId"] || account["email"],
      account["workspaceName"],
      opts
    )
    |> label(account["workspaceName"], account["email"])
  end

  def codex({:ok, %{"account" => %{"type" => "apiKey"}}, _}, opts),
    do: bind("codex", :api, nil, nil, opts)

  def codex(_, _), do: unavailable("codex", :unverified)

  defp bind(vendor, :unknown, _, _, _), do: unavailable(vendor, :unverified)
  defp bind(vendor, :subscription, nil, _, _), do: unavailable(vendor, :unverified)

  defp bind(vendor, billing, user, org, opts) do
    profile = profile(vendor, opts)

    id =
      Protocol.digest(%{
        vendor: vendor,
        method: billing,
        profile: profile,
        account: user,
        workspace: org
      })

    %{
      vendor: vendor,
      state: :ready,
      ready: true,
      billing: billing,
      account_id: id,
      recovery: recovery(vendor)
    }
  end

  defp label(%{ready: true} = info, name, email) do
    case display_name(name) || masked_email(email) do
      nil -> info
      value -> Map.put(info, :account_label, value)
    end
  end

  defp label(info, _, _), do: info

  defp display_name(name) when is_binary(name) and byte_size(name) in 1..80 do
    if String.valid?(name) and Regex.match?(~r/\A[\p{L}\p{N}][\p{L}\p{N} ._&'()-]*\z/u, name),
      do: String.trim(name)
  end

  defp display_name(_), do: nil

  defp masked_email(email) when is_binary(email) and byte_size(email) <= 254 do
    case Regex.run(~r/\A([a-zA-Z0-9])[^@\s]*@([a-zA-Z0-9.-]{1,72})\z/, email) do
      [_, first, domain] -> first <> "…@" <> domain
      _ -> nil
    end
  end

  defp masked_email(_), do: nil

  defp profile(vendor, opts) do
    dir = Identity.vendor_config_dir(vendor, opts)
    {Keyword.get_lazy(opts, :home, &System.user_home!/0), dir}
  end

  defp unavailable(vendor, state) do
    action =
      cond do
        state in [:missing, :not_permitted] -> :host
        state in [:unverified, :worker_unavailable] -> nil
        true -> recovery(vendor)
      end

    %{vendor: vendor, state: state, ready: false, recovery: action}
  end

  defp recovery("codex"), do: :device_code
  defp recovery("claude"), do: :host
end
