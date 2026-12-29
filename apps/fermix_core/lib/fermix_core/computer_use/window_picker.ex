defmodule FermixCore.ComputerUse.WindowPicker do
  @moduledoc """
  The helper's half of window control in a call (M119 sections 04 and 06):
  the open windows the owner may pick from, and the bind of the one they
  picked on the scope's own session.

  **The list** (`list/1`) is a fresh read per ask from a helper spawned for
  it and stopped again, the way `Capabilities.read/1` and `Probe` read: its
  `probe` first, because a helper without Screen Recording cannot read window
  titles, then its semantic `windows` (compux protocol 13), the listing a
  semantic binding binds from: every display's windows, read from the window
  server alone, nothing captured. Only read-only requests are sent. It holds the
  windows of the apps this build's surface policy admits
  (`SurfacePolicy.for_target/1`, the app decision 3), Fermix's own windows
  left out, front to back as the helper lists them, and at most 40, the
  helper's own cap.

  **The bind** (`bind/1`) is `SessionManager.ensure_scope/3` (its prechecks,
  a fresh listing, the window chosen by id) and then the surface policy on
  the app the helper says it bound, never on the list's word for it. A
  window whose app the policy does not admit is let go at once. A window
  whose controls do not answer (the helper's `ax_binding_unavailable`) is
  `:helper_unavailable`, the wire having no word of its own for it, and its
  code alone is logged, never the helper's words, which name the window. A
  helper without Accessibility, the usual cause, is logged as the list reads
  its `probe`.

  Each failure is one closed reason (`reasons/0`), the words the call's
  `Realtime.WindowControl` answers with. Window titles are returned to the
  caller and kept nowhere here: no log line names one.
  """

  require Logger

  alias FermixCore.ComputerTask.SurfacePolicy
  alias FermixCore.ComputerUse
  alias FermixCore.ComputerUse.Config
  alias FermixCore.ComputerUse.Session
  alias FermixCore.ComputerUse.SessionManager

  # The most windows a list holds: the helper's own cap (compux `windows`).
  @max_windows 40
  # Each request of the list's own helper waits at most this long. The read
  # is its start and two requests, so these alone could outlast the app's 5 s
  # wait: the call's window control bounds the whole read (its own deadline,
  # `Realtime.WindowControl`), and gives it up first.
  @request_ms 3_000
  # The app names Fermix's own windows carry: the Mac app and the helper.
  @own_apps ["Fermix", "Fermix Computer Use"]
  # The listing a semantic binding binds from: no display named, none read.
  @listing %{"action" => "windows", "mode" => "semantic"}
  # The helper's codes that say the chosen window is not there to bind.
  @gone_codes ["target_unavailable", "target_minimized"]

  @typedoc "One window of a list: the helper's id for it, its app and title."
  @type window :: %{helper_id: integer(), app: String.t(), title: String.t()}

  @typedoc "What the helper bound, as it said: the app and the window's title."
  @type target :: %{app: String.t(), title: String.t()}

  @typedoc "Why a list or a bind did not happen."
  @type reason ::
          :screen_recording_missing
          | :helper_unavailable
          | :window_gone
          | :app_not_approved
          | :computer_use_off
          | :stopped

  @reasons [
    :screen_recording_missing,
    :helper_unavailable,
    :window_gone,
    :app_not_approved,
    :computer_use_off,
    :stopped
  ]

  @doc "Every reason a list or a bind fails with."
  @spec reasons() :: [reason()]
  def reasons, do: @reasons

  @doc "The most windows a list holds."
  @spec max_windows() :: pos_integer()
  def max_windows, do: @max_windows

  @doc """
  The windows the owner may pick from, read now. `:driver` is a test's
  helper double (`{module, opts}`), the installed helper otherwise;
  `:policy` the surface policy (a test's probe).
  """
  @spec list(keyword()) :: {:ok, [window()]} | {:error, reason()}
  def list(opts) when is_list(opts) do
    policy = Keyword.get(opts, :policy, SurfacePolicy)

    with {:ok, {driver, driver_opts}} <- driver(opts),
         {:ok, handle} <- start(driver, driver_opts) do
      try do
        read(driver, handle, policy)
      after
        driver.stop(handle)
      end
    end
  end

  @doc """
  Bind helper window `:window_id` on the scope `:scope`'s own session, owned
  by `:owner`, under the opening turn `:turn` of call `:call_id`, with
  Computer Use's `:config`. The session and what the helper bound, or the
  reason it did not bind; a session that bound a window the policy does not
  admit is ended first.
  """
  @spec bind(keyword()) :: {:ok, %{session: pid(), target: target()}} | {:error, reason()}
  def bind(opts) when is_list(opts) do
    scope = Keyword.fetch!(opts, :scope)
    policy = Keyword.get(opts, :policy, SurfacePolicy)

    with {:ok, %{session: session}} <- ensure_scope(opts),
         {:ok, selected} <- selected(session),
         :ok <- admitted(selected, policy, scope) do
      {:ok, %{session: session, target: target(selected)}}
    else
      {:error, reason} -> {:error, bind_reason(reason)}
    end
  end

  @doc "End the scope's session, if it has one: control ends, or the call does."
  @spec release(term()) :: :ok
  def release(scope), do: SessionManager.end_scope(scope)

  @doc "Whether a window is one of Fermix's own, which a list never holds."
  @spec own?(%{app: String.t()}) :: boolean()
  def own?(%{app: app}), do: app in @own_apps

  # --- the list ---------------------------------------------------------------------

  defp driver(opts) do
    case Keyword.get(opts, :driver) do
      nil ->
        installed_driver()

      {module, driver_opts} when is_atom(module) and is_list(driver_opts) ->
        {:ok, {module, driver_opts}}
    end
  end

  defp installed_driver do
    case ComputerUse.driver_spec() do
      {:ok, spec} ->
        {:ok, spec}

      {:error, reason} ->
        Logger.warning("voice: no helper to list windows with: #{describe(reason)}")
        {:error, :helper_unavailable}
    end
  end

  defp start(driver, driver_opts) do
    case driver.start(Keyword.put(driver_opts, :timeout, @request_ms)) do
      {:ok, handle} ->
        {:ok, handle}

      {:error, reason} ->
        Logger.warning("voice: the helper did not start to list windows: #{describe(reason)}")
        {:error, :helper_unavailable}
    end
  end

  defp read(driver, handle, policy) do
    probe = driver.execute(handle, %{"action" => "probe"})
    :ok = note_accessibility(probe)

    with :ok <- screen_recording(probe),
         {:ok, rows} <- windows(driver.execute(handle, @listing)) do
      {:ok, pickable(rows, policy)}
    end
  end

  # A helper without Accessibility still lists windows, but reaches no window's
  # controls, so a pick from this list is refused at the bind: said once per
  # list, naming no window.
  defp note_accessibility({:ok, %{"input_control" => false}}) do
    Logger.warning("voice: the helper has no Accessibility, so no window's controls answer")
  end

  defp note_accessibility(_probe), do: :ok

  defp screen_recording({:ok, %{"screen_capture" => true}}), do: :ok

  defp screen_recording({:ok, %{"screen_capture" => false}}),
    do: {:error, :screen_recording_missing}

  defp screen_recording(other) do
    Logger.warning("voice: the helper's probe did not say: #{describe(other)}")
    {:error, :helper_unavailable}
  end

  defp windows({:ok, %{"windows" => rows}}) when is_list(rows), do: {:ok, rows}

  defp windows(other) do
    Logger.warning("voice: the helper did not list its windows: #{describe(other)}")
    {:error, :helper_unavailable}
  end

  defp pickable(rows, policy) do
    rows
    |> Enum.filter(&admitted?(&1, policy))
    |> Enum.flat_map(&window/1)
    |> Enum.reject(&own?/1)
    |> Enum.take(@max_windows)
  end

  # The policy reads the helper's own row (its app and the identity its
  # process proved), as the bind reads the helper's own reply.
  defp admitted?(row, policy), do: is_map(row) and policy.for_target(row) != :none

  # A row the helper sent in its own shape; anything else is no window.
  defp window(%{"id" => id, "app" => app} = row) when is_integer(id) and is_binary(app),
    do: [%{helper_id: id, app: app, title: title(row["title"])}]

  defp window(_row), do: []

  defp title(title) when is_binary(title), do: title
  defp title(_untitled), do: ""

  # --- the bind ---------------------------------------------------------------------

  defp ensure_scope(opts) do
    %Config{} = config = Keyword.fetch!(opts, :config)
    turn = Keyword.fetch!(opts, :turn)

    context = %{
      computer_use_origin: :voice,
      session_id: turn,
      voice_call_id: Keyword.fetch!(opts, :call_id),
      agent_name: "voice"
    }

    SessionManager.ensure_scope(config, context,
      scope: Keyword.fetch!(opts, :scope),
      owner: Keyword.fetch!(opts, :owner),
      window_id: Keyword.fetch!(opts, :window_id),
      parent_session: Keyword.fetch!(opts, :call_id),
      driver: Keyword.get(opts, :driver)
    )
  end

  defp selected(session) do
    case Session.scope_status(session) do
      {:ok, %{target: %{selected: %{} = selected}}} -> {:ok, selected}
      {:ok, _no_window} -> {:error, :target_not_bound}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, {reason, {GenServer, :call, _args}} -> {:error, {:helper_fault, reason}}
  end

  # The policy reads the helper's own reply, never a label made from it.
  defp admitted(selected, policy, scope) do
    case policy.for_target(selected) do
      {:ok, _policy} ->
        :ok

      :none ->
        :ok = release(scope)
        {:error, :app_not_approved}
    end
  end

  defp target(selected),
    do: %{app: to_string(selected["app"] || ""), title: title(selected["title"])}

  defp bind_reason(:window_not_listed), do: :window_gone
  defp bind_reason(:app_not_approved), do: :app_not_approved
  defp bind_reason(:not_enabled), do: :computer_use_off
  defp bind_reason(:no_surface), do: :app_not_approved
  defp bind_reason(:operator_stopped), do: :stopped
  defp bind_reason({:action_failed, %{code: code}}) when code in @gone_codes, do: :window_gone

  defp bind_reason({:action_failed, %{code: "screen_recording_not_granted"}}),
    do: :screen_recording_missing

  defp bind_reason(other) do
    Logger.warning("voice: a window could not be bound: #{describe(other)}")
    :helper_unavailable
  end

  # What a log line may say of a failure: its word, never a reply's text,
  # which can name a window.
  defp describe(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp describe({:action_failed, %{code: code}}) when is_binary(code), do: code
  defp describe({:action_failed, %{"error" => code}}) when is_binary(code), do: code
  defp describe({:error, reason}), do: describe(reason)
  defp describe({tag, _detail}) when is_atom(tag), do: Atom.to_string(tag)
  defp describe({tag, _detail, _more}) when is_atom(tag), do: Atom.to_string(tag)
  defp describe(_other), do: "an unexpected answer"
end
