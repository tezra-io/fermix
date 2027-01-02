defmodule FermixCore.Coding.Executor.Options do
  @moduledoc """
  Owner-visible native choices. Each choice belongs to one host, approved
  folder and configuration revision, under whatever account the CLI is
  signed in to. A preference is a local setting. A draft override never
  writes provider or Fermix configuration.
  """
  import FermixCore.Coding.Protocol, only: [is_run: 1]

  alias FermixCore.Coding.AppWords
  alias FermixCore.Coding.Executor.AccountCheck
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.AgentFacts
  alias FermixCore.Coding.Executor.Commands
  alias FermixCore.Coding.Executor.ConfigReview
  alias FermixCore.Coding.Executor.ExtraFolders
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Executor.ObservedPolicy
  alias FermixCore.Coding.Executor.Permissions
  alias FermixCore.Coding.Executor.Provider
  alias FermixCore.Coding.Executor.SessionDoor
  alias FermixCore.Coding.Executor.UsageCheck
  alias FermixCore.Coding.Executor.Watcher
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.ModelLabels
  alias FermixCore.Coding.Usage
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig

  # An effort reads as the word Fermix's own model settings use for it
  # (`Management.Settings.Providers`); one Fermix has no word for reads as
  # the vendor's, its first letter a capital. The CLI is sent the vendor's.
  @effort_words %{
    "none" => "None",
    "minimal" => "Minimal",
    "low" => "Low",
    "medium" => "Medium",
    "high" => "High",
    "xhigh" => "Extra high",
    "max" => "Maximum"
  }

  # A linked computer stops a request at its deadline (`Computers.Invocation`,
  # 30 s unless the home names one). One that may ask the CLI covers a whole
  # Send with nothing kept and each wait at its limit: the account check
  # (45 s), its version asked beside it, and the settings probe with its model
  # list on one page, its modes and its skills (85 s), both twice when a kept
  # session must unload in between (30 s), then the store.
  @deadline_ms 330_000

  # What the handles of a run's choices rest on, which has no menu whose revision they could.
  @by_name "by name"

  @doc "The deadline a home gives a request that may ask the CLI on a linked computer."
  @spec deadline_ms() :: pos_integer()
  def deadline_ms, do: @deadline_ms

  @spec describe(map(), map()) :: {:ok, map()} | {:error, term()}
  def describe(s, req) when is_map(s) and is_map(req) do
    with {:ok, task} <- target(s, req),
         {:ok, info} <- look(s, task, &shown/2) do
      with {:ok, view} <- s |> used(task, info) |> told(s) |> ExtraFolders.put(s, task),
           do: page(view, req["cursor"])
    end
  end

  @doc """
  The commands and skills the harness's program lists in a folder, whole (`Commands`). They are
  read of the folder, never of a session Fermix keeps loaded, which was launched with those
  there were then. Nothing in them rests on a turn, so the list of a session is given while one
  runs.
  """
  @spec commands(map(), map()) :: {:ok, map()} | {:error, term()}
  def commands(s, %{"agent" => agent} = req) when is_map(s) do
    with true <- Commands.listed?(agent),
         {:ok, t} <- at(s, req, fn _task -> :ok end),
         {:ok, here} <- entered(s, t, &shown/2),
         {:ok, facts} <- asked(s, t, here, &AgentFacts.listed/3),
         {:ok, listed} <- Commands.shown(facts) do
      {:ok, %{commands: listed}}
    else
      false -> {:error, :unsupported_operation}
      {:error, reason} -> {:error, reason}
    end
  end

  # Fast mode is for an app that draws it. Any other is told of none, and its Send keeps the
  # position.
  defp told(view, s) do
    if AppWords.draws?(s, :fast),
      do: view,
      else: %{Map.delete(view, :fast) | models: Enum.map(view.models, &Map.delete(&1, :fast))}
  end

  # What is left of the plan is shown beside the choices, to an app that draws it, and is none
  # of them: the key of the choices does not rest on it, and what acts on them never asks for it.
  defp used(s, t, info) do
    key = {s.home, s.owner, t.agent}
    usage = if Usage.told_to?(s), do: UsageCheck.shown(key, info.login, vendor_opts(s), s)

    if usage,
      do: Map.put(info.view, :usage, Usage.told(usage, &rows(info, &1))),
      else: info.view
  end

  # The menu's own IDs of the rows that run any of these models.
  defp rows(%{view: view, host: host}, names) do
    for row <- host.models, runs?(row, names), do: view.policy_revision |> model(row) |> elem(0)
  end

  # Continue after an offered, policy-bound model handle. A different
  # inventory invalidates the page.
  defp page(%{models: models} = view, cursor) when is_list(models) do
    with {:ok, rest} <- start(models, cursor) do
      size = byte_size(Jason.encode!(%{view | models: []}))
      {rows, _} = Enum.reduce_while(Enum.take(rest, 50), {[], size}, &budget/2)
      finish_page(view, rest, rows)
    end
  end

  defp start(models, nil), do: {:ok, models}

  defp start(models, cursor) do
    case Enum.drop_while(models, &(&1.id != cursor)) do
      [_ | remaining] -> {:ok, remaining}
      [] -> {:error, :stale_page}
    end
  end

  defp budget(model, {prior, bytes} = state) do
    total = bytes + byte_size(Jason.encode!(model)) + 1
    if total > 28_000, do: {:halt, state}, else: {:cont, {[model | prior], total}}
  end

  defp finish_page(_, [_ | _], []), do: {:error, :model_limit}

  defp finish_page(view, rest, rows) do
    next = if length(rest) > length(rows), do: hd(rows).id
    {:ok, Map.merge(view, %{models: Enum.reverse(rows), next_cursor: next})}
  end

  @spec save(map(), map()) :: {:ok, map()} | {:error, term()}
  def save(s, req) when is_map(s) and is_map(req) do
    with {:ok, t} <- target(s, req),
         {:ok, info} <- look(s, t, &account/2),
         :ok <- fresh(info.view, req),
         {:ok, p} <- permission(info.view, req["permission_id"]) do
      catalog(s, {:save_preference, s, t.agent, req["expected_rev"], p})
    end
  end

  @doc """
  The launch plan of a Send, the host facts it was built from and the
  account the CLI was signed in to when they were read.
  """
  @spec prepare(map(), map(), map()) ::
          {:ok, map(), map(), String.t() | nil} | {:error, term()}
  def prepare(t, req, s) when is_map(t) and is_map(req) and is_map(s) do
    t = inherit(t, s)

    with {:ok, _found} <- resumable(s, t),
         {:ok, info} <- look(s, t, &account/2),
         :ok <- fresh(info.view, req),
         do: plan(t, info, req, s)
  end

  @doc """
  The launch plan of a turn no app chose anything for, which a message from
  another session starts: what session `t` itself runs with, read now, so no
  view of the choices can be out of date. A session Fermix has yet to run, or
  whose permissions are no longer offered, needs its owner's choice first: what
  another app ran it with is no choice made here.
  """
  @spec keep(map(), map()) :: {:ok, map(), map(), String.t() | nil} | {:error, term()}
  def keep(%{task_id: _} = t, s) when is_map(s) do
    with {:ok, _found} <- resumable(s, t),
         {:ok, info} <- look(s, t, &account/2),
         do: plan(t, info, %{}, s)
  end

  @doc """
  The launch plan of a turn of the home's own run (`Coding.Home.Runs`), with the model and the
  effort that `req` names (`named/2`), or the harness's own. Nobody is there to answer it, so
  it runs with the first permissions of those its harness can work with alone
  (`Permissions.unattended/3`): what the owner chose, for all sessions or for this one, is for
  turns they are there for, and so is what their menu offers.
  """
  @spec unattended(map(), map(), map()) ::
          {:ok, map(), map(), String.t() | nil} | {:error, term()}
  def unattended(t, req, s) when is_map(t) and is_map(req) and is_run(s) do
    with {:ok, _found} <- resumable(s, t),
         {:ok, info} <- look(s, t, &account/2),
         info = %{info | models: Map.new(info.host.models, &model(@by_name, &1))},
         {:ok, model, effort} <- by_name(info, req),
         {:ok, p} <- alone(t.agent, info.host, model),
         do: plan(t, info, req, s, {p, model, effort})
  end

  # An effort that a run names alone is for the model its harness runs by itself, which goes
  # unnamed then too. An app was shown the models, and names the one its effort is of.
  defp by_name(%{unnamed: %{} = own}, %{"effort_id" => id} = req)
       when not is_map_key(req, "model_id") do
    {_id, %{efforts: efforts}} = model(@by_name, %{own | model: nil})
    with {:ok, effort} <- effort(efforts, id), do: {:ok, nil, effort}
  end

  defp by_name(info, req), do: selection(info, req)

  defp alone(agent, host, model) do
    case Permissions.unattended(agent, host, model) do
      nil -> {:error, :unattended_unavailable}
      [] -> {:error, :unattended_not_allowed}
      [first | _rest] -> {:ok, first}
    end
  end

  @doc """
  The model and the effort a run names, as the fields of its request: it was shown no menu, so
  each is known by its name.
  """
  @spec named(String.t() | nil, String.t() | nil) :: map()
  def named(model, effort)
      when (is_binary(model) or is_nil(model)) and (is_binary(effort) or is_nil(effort)) do
    row = %{model: model, label: nil, efforts: List.wrap(effort), default: false}
    {id, %{efforts: efforts}} = model(@by_name, row)
    chosen = for {handle, _name} <- efforts, do: {"effort_id", handle}
    Map.new(if(model, do: [{"model_id", id} | chosen], else: chosen))
  end

  defp plan(t, info, req, s) do
    with {:ok, p} <- permission(info.view, req["permission_id"]),
         {:ok, model, effort} <- selection(info, req),
         :ok <- eligible(t.agent, info.host, p, model),
         do: plan(t, info, req, s, {p, model, effort})
  end

  defp plan(t, info, req, s, {p, model, effort}) do
    with {:ok, ultracode} <- switch(info, req),
         {:ok, fast} <- fast(info, req),
         {:ok, beside} <- command(s, t, info, req) do
      selected = %{
        permissions: p,
        model: model,
        effort: effort,
        ultracode: ultracode,
        fast: fast,
        fast_chosen: Map.get(req, "fast", t[:fast]),
        # Their paths, and nil for a harness that takes none (`ExtraFolders`).
        extra_folders: t.extra_folders && Enum.map(t.extras, & &1.cwd),
        mode_id: Harnesses.mode(t.agent, p)
      }

      tools = session_tools?(t, s)
      opts = Keyword.put(vendor_opts(s), :session_tools, tools)

      # A session keeps what it was opened with, and has no use for the owner's commands.
      with {:ok, plan} <- Provider.plan(t, info.host, selected, opts),
           do:
             {:ok, Map.merge(plan, %{session_tools: tools, beside: beside}),
              Map.delete(info.host, :commands), info.login[:account_id]}
    end
  end

  # Whether the session is told of the tools that reach the owner's other ones,
  # and opened with them (`Live`): decided once, so neither is without the other.
  # A harness that calls them at an address does so at a listener of the engine's,
  # which may be down. A session that is a run's has nothing to do with the others.
  defp session_tools?(_t, s) when is_run(s), do: false

  defp session_tools?(t, s) do
    case Harnesses.tools(t.agent) do
      :driver -> true
      :address -> SessionDoor.open(s.opts)
      nil -> false
    end
  end

  @doc """
  The session `t` with the file it is resumed from, where its harness needs one
  (`c:FermixCore.Coding.Harness.resumable/2`): with none this computer can confirm,
  nothing starts. Any other session is as it was.
  """
  @spec resumable(map(), map()) :: {:ok, map()} | {:error, :resume_unconfirmed}
  def resumable(s, %{native_id: id, agent: agent} = t) when is_map(s) and is_binary(id) do
    if Harnesses.can?(agent, :resumable), do: confirmed(s, t), else: {:ok, t}
  end

  def resumable(s, t) when is_map(s) and is_map(t), do: {:ok, t}

  defp confirmed(s, t) do
    with {:error, _reason} <- Harnesses.fetch!(t.agent).resumable(t, vendor_opts(s)),
         do: {:error, :resume_unconfirmed}
  end

  @doc "The options a vendor CLI of scope `s` runs with: its vendor settings and the scope's worker."
  @spec vendor_opts(map()) :: keyword()
  def vendor_opts(%{opts: opts} = s) when is_list(opts) do
    vendor = Keyword.get(s.opts, :vendor_opts, [])
    Keyword.merge(vendor, Keyword.take(s.opts, [:worker]))
  end

  defp fresh(view, req) do
    if view.policy_revision == req["policy_revision"], do: :ok, else: {:error, :stale_options}
  end

  defp eligible(agent, host, choice, model) do
    if Permissions.eligible?(agent, host, choice, model),
      do: :ok,
      else: {:error, :permission_unavailable}
  end

  defp permission(%{selected_permission_id: id, selected: p}, nil) when is_binary(id),
    do: {:ok, p}

  # Its harness offers no choice, so there is none to make. One that has the fields of a
  # choice and none that is allowed here needs its owner to look.
  defp permission(%{permission_fields: []}, nil), do: {:ok, %{}}

  defp permission(view, id) when is_binary(id) do
    case Enum.find(view.permissions, &(&1.id == id)) do
      %{values: values} -> {:ok, values}
      nil -> {:error, :invalid_permission}
    end
  end

  defp permission(_, _), do: {:error, :permission_required}

  defp selection(info, %{"model_id" => id} = req) do
    with %{model: name, efforts: efforts} <- Map.get(info.models, id),
         {:ok, value} <- effort(efforts, req["effort_id"]) do
      {:ok, name, value}
    else
      nil -> {:error, :invalid_model}
      {:error, reason} -> {:error, reason}
    end
  end

  defp selection(_, %{"effort_id" => _}), do: {:error, :invalid_effort}
  defp selection(info, _), do: {:ok, info.preserve, info.effort}

  defp effort(_, nil), do: {:ok, nil}

  defp effort(options, id) do
    case List.keyfind(options, id, 0) do
      {^id, value} -> {:ok, value}
      nil -> {:error, :invalid_effort}
    end
  end

  # The Ultracode position a Send runs with: the one it names, else the one
  # the options show, nil where the CLI offers no switch.
  defp switch(%{ultracode: nil}, %{"ultracode" => _}), do: {:error, :ultracode_unavailable}
  defp switch(_info, %{"ultracode" => on}) when is_boolean(on), do: {:ok, on}
  defp switch(info, _req), do: {:ok, info.ultracode}

  # The position of fast mode a Send runs with: the one it names, else the one the options show.
  # A model that has no fast mode is sent none, and a Send on it may name none.
  defp fast(info, req) do
    case {runs(info, req["model_id"])[:fast], req} do
      {nil, %{"fast" => _}} -> {:error, :fast_unavailable}
      {nil, _req} -> {:ok, nil}
      {_note, %{"fast" => on}} when is_boolean(on) -> {:ok, on}
      {_note, _req} -> {:ok, info.fast}
    end
  end

  # What goes to the driver beside the message, for the command or skill it was written with.
  # It is looked for in the list the app was shown, which is the folder's.
  defp command(s, t, info, %{"command_id" => id, "text" => text}) do
    with {:ok, facts} <- asked(s, t, info.entered, &AgentFacts.current/3),
         {:error, :command_unavailable} = gone <- Commands.chosen(facts, t.agent, id, text) do
      # The app reads the list again, and is to find the one there is now.
      :ok = AgentFacts.relisted(s, t.agent, t.folder_id)
      gone
    end
  end

  defp command(_s, _t, _info, _req), do: {:ok, %{}}

  # The row a Send runs: the one it names, else the one that runs the session.
  defp runs(info, nil), do: info.unnamed
  defp runs(info, id), do: Enum.find(info.host.models, &(&1.model == info.models[id].model))

  # A session shows what was kept for it, so every device shows one position,
  # and a fork its source's: the Ultracode its latest Fermix turn ran with, and
  # the fast mode its owner last chose, which no turn that named none moves.
  # With none kept, what the CLI reports in effect.
  defp position(nil, _kept), do: nil
  defp position(reported, nil) when is_boolean(reported), do: reported
  defp position(_reported, kept) when is_boolean(kept), do: kept

  defp target(s, req) do
    with {:ok, t} <- at(s, req, &between_turns/1), do: {:ok, inherit(t, s)}
  end

  # The session or the folder a request names, where `standing` has no word against the session.
  defp at(s, %{"task_id" => id} = req, standing) do
    with {:ok, task} <- catalog(s, {:open, s, id}),
         true <- task.agent == req["agent"] and task.folder_id == req["folder_id"],
         :ok <- standing.(task),
         :ok <- Folders.recheck(task, s, s.opts),
         {:ok, folder} <- catalog(s, {:folder, s, task.folder_id}) do
      {:ok, Map.put(task, :folder_revision, folder.revision)}
    else
      false -> {:error, :binding_mismatch}
      {:error, reason} -> {:error, reason}
    end
  end

  defp at(s, %{"folder_id" => id, "agent" => v}, _standing) do
    with {:ok, %{approved: true} = folder} <- catalog(s, {:folder, s, id}),
         {:ok, %{folder_id: ^id} = task} <- Folders.folder(folder.cwd, s, s.opts) do
      {:ok,
       Map.merge(task, %{
         agent: v,
         native_id: nil,
         folder_revision: folder.revision
       })}
    else
      {:ok, _} -> {:error, :access_required}
      {:error, reason} -> {:error, reason}
    end
  end

  defp between_turns(%{holder: "managed"}), do: {:error, :turn_active}
  defp between_turns(_task), do: :ok

  @doc """
  The CLI's login on the same worker and profile used to prepare the
  launch: whatever account it is signed in to runs it. Codex's last ready
  answer stands while its sign-in file is unchanged (`AccountCheck.current/3`);
  every other login is checked now. What a check found is recorded as the Index
  records its own (`{:login, ...}`), so a switch no sign-in file shows, such
  as Claude Code's in the macOS keychain, still moves the sign-in alert to
  the account signed in now. A kept answer was recorded by its own check and
  is no new evidence, so it withdraws no alert, and neither is one that a newer
  check overtook.
  """
  @spec account(map(), map()) :: {:ok, map(), keyword()} | {:error, term()}
  def account(%{opts: options} = s, %{agent: agent}) when is_binary(agent) and is_list(options) do
    opts = vendor_opts(s)

    case AccountCheck.current({s.home, s.owner, agent}, opts, options) do
      {:kept, login} -> {:ok, login, opts}
      {:asked, found} -> with :ok <- record_login(s, agent, found), do: signed_in(found, opts)
    end
  end

  defp signed_in(%{ready: true} = login, opts), do: {:ok, login, opts}
  defp signed_in(%{ready: false, state: state}, _opts), do: {:error, refusal(state)}
  defp signed_in({:error, reason}, _opts), do: {:error, reason}

  defp record_login(s, agent, %{} = found) do
    case catalog(s, {:login, %{home: s.home, owner: s.owner, vendor: agent}, found}) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp record_login(_s, _agent, {:error, _}), do: :ok

  # A check state with no operation word of its own reads as what it means
  # for a launch: a CLI that failed its check could not start, and one that
  # is gone is unavailable.
  defp refusal(:unverified), do: :launch_failed
  defp refusal(:missing), do: :cli_unavailable
  defp refusal(state), do: state

  # The CLI's login for a view of the choices, which runs nothing: the last
  # ready one, checked behind it (`AccountCheck.shown/4`), so a menu waits for
  # no CLI. That check is recorded as `account/2` records its own.
  defp shown(%{opts: options} = s, %{agent: agent, folder_id: folder}) do
    opts = vendor_opts(s)
    view = %{scope: s, folder_id: folder, record: &record_login(s, agent, &1)}
    {s.home, s.owner, agent} |> AccountCheck.shown(opts, options, view) |> signed_in(opts)
  end

  # The model list read here, for every options page and Send, records its
  # names (`Store.ModelLabels`) before anything reads them, so every page
  # after names those models in the CLI's own words. Sessions whose rows
  # that changed are read again by the apps showing the list. `sign_in` is
  # `shown/2` for a view, and `account/2` for what acts on the choices.
  defp look(s, t, sign_in) do
    with {:ok, here} <- entered(s, t, sign_in),
         {:ok, host} <- agent_facts(s, t, here),
         {:ok, named} <- catalog(s, {:model_labels, t.agent, ModelLabels.entries(host.models)}),
         :ok <- renamed(s, named),
         {:ok, {pref, rev}} <- catalog(s, {:preference, s, t.agent}) do
      info = build(s, t, host, pref, rev, here.files)
      {:ok, Map.merge(info, %{login: here.login, entered: here})}
    end
  end

  # What a program started in the folder would meet there: startup files that were reviewed, the
  # project's settings, and the login it is asked under.
  defp entered(s, t, sign_in) do
    with :ok <- ConfigReview.before_launch(s, t.root),
         {:ok, files} <- VendorConfig.project(t.root, t.cwd),
         {:ok, login, opts} <- sign_in.(s, t),
         do: {:ok, %{files: files, fingerprint: Protocol.digest(files), login: login, opts: opts}}
  end

  defp renamed(_s, 0), do: :ok
  defp renamed(s, _sessions), do: Activity.announce(s, {:coding_index, s.executor_id})

  # A session Fermix keeps loaded runs its next turn in the process these
  # facts describe, so they are that process's own, but only while the
  # project's settings and the CLI's account are the ones it loaded with: a
  # Send on any other unloads it and loads afresh (`Execution`), so the facts
  # that key the options are the ones that load reads.
  defp agent_facts(s, t, %{login: login, fingerprint: fingerprint} = here) do
    account = login[:account_id]

    case Live.loaded(s, t) do
      %{host: %{} = host, entered: ^fingerprint, login: ^account} -> {:ok, host}
      _ -> asked(s, t, here, &AgentFacts.current/3)
    end
  end

  # What the program says of the folder itself, by `ask`, one of `AgentFacts`' reads.
  defp asked(s, t, %{login: login, fingerprint: fingerprint, opts: opts}, ask) do
    account = login[:account_id]
    now = %{account_id: account, cli_version: login[:version], fingerprint: fingerprint}

    with {:ok, offer} <- catalog(s, {:offer, t.agent, account}),
         do: ask.(s, t |> Map.merge(now) |> Map.put(:offered, offer), opts)
  end

  defp build(s, t, host, pref, rev, files) do
    key =
      Protocol.digest(%{
        executor: s.executor_id,
        link: s.binding_revision,
        folder: t.folder_id,
        revision: t.folder_revision,
        agent: t.agent,
        version: host.version,
        binary: host.binary,
        config: host.config,
        requirements: host[:requirements],
        models: host.models,
        ultracode: host[:ultracode],
        fast: host[:fast],
        preference: rev,
        session: t.native_id || t[:fork_of],
        inherited: t[:inherited],
        # A Send that looked at the hold anew names what was shown before.
        task_revision: t[:shown_as] || t[:revision],
        fingerprint: files
      })

    {source, selected} = selected(t, host, pref)
    settings = Permissions.describe(t, host, key, source, selected)
    models = Map.new(host.models, &model(key, &1))
    ordered = offered(t, host, key, settings)
    binding = Map.take(t, [:folder_id, :folder_revision, :agent, :task_id, :revision])
    ultracode = position(host[:ultracode], t[:ultracode])
    fast = if Enum.any?(host.models, & &1[:fast]), do: position(host[:fast] == true, t[:fast])

    view =
      Map.merge(settings, %{
        binding:
          Map.merge(binding, %{executor_id: s.executor_id, binding_revision: s.binding_revision}),
        policy_revision: key,
        version: host.version,
        preference_revision: rev,
        models: ordered,
        effective_model: t[:model],
        effective_model_label: ModelLabels.label(ModelLabels.entries(host.models), t[:model])
      })

    {row, effort} = running(host.models, t)
    now = now(models, key, row, effort) |> Map.merge(%{ultracode: ultracode, fast: fast})

    %{
      view: Map.merge(view, Map.reject(now, fn {_, value} -> is_nil(value) end)),
      host: host,
      models: models,
      preserve: t[:model],
      effort: effort,
      ultracode: ultracode,
      fast: fast,
      # The row that runs a Send which names no model.
      unnamed: if(t[:model], do: row, else: Enum.find(host.models, & &1.default))
    }
  end

  # The row the session runs, and the effort of that row its latest Fermix
  # turn was sent, which a Send that names no model keeps. One sent for
  # another model, which the owner has since left in the terminal, says
  # nothing of this one. Several rows can run one model, as a Claude Code
  # alias and that model's own id do: the one the owner picked comes first,
  # then the first listed.
  defp running(rows, %{model: name} = t) when is_binary(name) do
    rows = Enum.filter(rows, &runs?(&1, [name]))
    row = Enum.find(rows, &(&1.model == t[:sent_model])) || List.first(rows)
    kept? = row && runs?(row, [t[:sent_model]]) && t[:sent_effort] in row.efforts
    {row, if(kept?, do: t.sent_effort)}
  end

  defp running(_rows, _t), do: {nil, nil}

  # That row and effort by the handles the menu gives them.
  defp now(_models, _key, nil, _effort), do: %{}

  defp now(models, key, row, effort) do
    {id, _} = model(key, row)
    chosen = for {handle, ^effort} <- models[id].efforts, do: handle
    %{effective_model_id: id, effective_effort_id: List.first(chosen)}
  end

  # Each row as the menu draws it, with the permissions it allows. A row
  # goes under More models (`overflow`) only when its harness puts it there
  # and it is neither the row a new session starts on
  # (`Provider.mark_default/2`) nor one that runs the session's model, which
  # may name a row by its own id or by the one it resolves to.
  defp offered(t, host, key, settings) do
    current = List.wrap(t[:model])

    for row <- host.models do
      {id, entry} = model(key, row)

      permissions =
        for choice <- settings.permissions,
            Permissions.eligible?(t.agent, host, choice.values, row.model),
            do: choice.id

      efforts = for {handle, name} <- entry.efforts, do: %{id: handle, name: effort_word(name)}
      overflow = row.overflow and not row.default and not runs?(row, current)

      entry
      |> Map.delete(:model)
      |> Map.merge(Map.take(row, [:fast]))
      |> Map.merge(%{id: id, efforts: efforts, permission_ids: permissions, overflow: overflow})
    end
  end

  defp runs?(row, current), do: row.model in current or row[:resolved] in current

  defp selected(%{native_id: nil, fork_of: native} = t, host, pref) when is_binary(native),
    do: selected(%{t | native_id: native}, host, pref)

  defp selected(%{native_id: native} = t, host, _) when is_binary(native),
    do:
      {"session",
       Permissions.kept(t.agent, host, picked(t)) ||
         Permissions.offered(t.agent, host, t[:inherited])}

  defp selected(_, _, pref) when map_size(pref) == 0, do: {"host", %{}}
  defp selected(t, host, pref), do: {"preference", Permissions.kept(t.agent, host, pref)}

  # Of what a session runs with, the part its owner picks, or nil for none.
  defp picked(t), do: Permissions.chosen(t.agent, t[:effective])

  # A session Fermix has yet to run starts on what another app, such as a
  # terminal, runs it with, by its own file. Once Fermix ran it, the choice made
  # here stands. It is part of what keys the options, so a Send on a choice that
  # app has changed since is out of date.
  defp inherit(%{source_path: _} = t, s) do
    if picked(t) do
      t
    else
      source = Watcher.source(%{vendor: t.agent}, vendor_opts(s))
      session = %{t | native_id: t.native_id || t[:fork_of]}
      Map.put(t, :inherited, ObservedPolicy.known(source, session, :warning))
    end
  end

  defp inherit(draft, _s), do: draft

  # Each effort as its handle and the vendor's own effort, the one the CLI is sent.
  defp model(key, row) do
    id = Protocol.digest(%{revision: key, model: row.model})
    efforts = for name <- row.efforts, do: {Protocol.digest(%{id: id, effort: name}), name}
    {id, %{model: row.model, label: row.label, efforts: efforts, default: row.default}}
  end

  defp effort_word(effort) do
    Map.get_lazy(@effort_words, effort, fn ->
      {first, rest} = String.split_at(effort, 1)
      String.upcase(first) <> rest
    end)
  end

  defp catalog(s, op), do: MachineStore.operation({:catalog, op}, server: s.store)
end
