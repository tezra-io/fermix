defmodule FermixCore.Tools.CodingBrief do
  @moduledoc """
  What is going on in the owner's coding projects: each with the sessions of the
  last day, one project's sessions, or everything one session settled
  (`Coding.Home.Status`, told by `Coding.Home.Brief`). It reads what the home
  keeps, starts no session and asks no agent. An answer that leaves something
  out names it, and what to ask to have it.

  Offered and run only where `Kept.Access.permitted?/2` admits it: the
  owner's private turn or voice call, or a scheduled job whose allowed tools
  name it. An agent may repeat what it read on a page, so what this returns
  is outside content (`Capabilities.UntrustedContent`): after it a list still
  takes an add or a tick, and every other change waits for the owner.

  Context seams: `:memory_repo`, `:coding_opts` and `:now_fn`.
  """
  @behaviour FermixCore.Capabilities.Builtin.Tool

  alias FermixCore.Capabilities.Builtin.Tool
  alias FermixCore.Coding.Home.Brief
  alias FermixCore.Coding.Home.Status
  alias FermixCore.Harness.Config
  alias FermixCore.Kept.Access
  alias FermixCore.Memory.Repo
  alias FermixCore.Tools.Support

  # The most bytes of one answer, some 6,000 tokens. A session or a project
  # longer than that is still told whole, alone.
  @most 24_000
  # The places of settled lines, as the home numbers them.
  @places 1..9_007_199_254_740_991
  # How many rows one answer looks at, more than it usually has room for.
  @projects 25
  @sessions 20
  @lines 200
  # Beside a project's last used session, how many others of the last day.
  @day 86_400
  @each 5
  # How many projects of one name it brings, how many names a refusal gives,
  # and how many sessions one reference stands for.
  @same_name 3
  @names 50
  @alike 10

  @impl true
  @spec name() :: String.t()
  def name, do: "coding_brief"

  @impl true
  def category, do: :memory

  @impl true
  @spec description() :: String.t()
  def description do
    "Read what is going on in the owner's coding projects: what each session's agent said of " <>
      "its own work, whether its last turn failed and what waits for the owner. With a " <>
      "project, that one; with a session, everything it settled; without, all projects and " <>
      "the last day's sessions. Memory holds none of this. Starting a coding agent or setting up a job needs no reading first, and " <>
      "waits for the owner after one."
  end

  @impl true
  def when_to_use,
    do:
      "When the owner asks how a coding project stands, what a coding session did, or what it " <>
        "left to do."

  @impl true
  @spec parameters() :: map()
  def parameters do
    %{
      type: "object",
      properties: %{
        project: %{type: "string", description: "A project's name."},
        session: %{type: "string", description: "A session's reference, as an answer gives it."},
        after: %{
          type: "string",
          description: "What an answer that stopped before the end says to go on after."
        }
      },
      additionalProperties: false
    }
  end

  @impl true
  def examples do
    [
      %{args: %{}, note: "every project and the sessions of the last day"},
      %{args: %{"project" => "Orchard"}, note: "one project's recaps"},
      %{args: %{"session" => "1f0c9a2e"}, note: "everything one session settled"}
    ]
  end

  @impl true
  def failure_modes do
    [
      %{tag: "no_project", description: "no project has that name; the names are given"},
      %{tag: "no_session", description: "no session with a recap has that reference"},
      %{tag: "several_sessions", description: "the reference fits more than one; they are given"},
      %{
        tag: "invalid_argument",
        description: "an argument is no text, or no place to go on after"
      },
      %{
        tag: "not_permitted",
        description: "not the owner's private turn, and not a job naming it"
      }
    ]
  end

  @doc "Offered where `Kept.Access.permitted?/2` admits it and Code is on; `execute/2` asks again."
  @spec advertise?(map()) :: boolean()
  def advertise?(context) when is_map(context),
    do: Access.permitted?(context, name()) and Config.enabled?()

  @impl true
  @spec execute(map(), Tool.context()) :: {:ok, Tool.tool_result()}
  def execute(args, context) when is_map(args) and is_map(context) do
    Support.run(name(), context, fn -> read(args, context) end)
  end

  defp read(args, context) do
    with :ok <- permitted(context),
         {:ok, wanted} <- wanted(args),
         opts = opts(context),
         {:ok, who} <- Status.who(opts),
         {:ok, text} <- told(wanted, who, now(context), opts) do
      {:ok, Tool.success(text)}
    else
      {:error, reason} -> refused(reason)
    end
  end

  defp permitted(context),
    do: if(Access.permitted?(context, name()), do: :ok, else: {:error, :not_permitted})

  defp wanted(args) do
    given = for name <- ~w(project session after), do: {name, given(args[name])}

    case List.keyfind(given, :error, 1) do
      nil -> {:ok, Map.new(given)}
      {name, :error} -> {:error, {:invalid_argument, name}}
    end
  end

  defp given(nil), do: nil
  defp given(text) when is_binary(text), do: if(String.trim(text) != "", do: String.trim(text))
  defp given(_other), do: :error

  defp told(%{"session" => ref} = wanted, who, now, opts) when is_binary(ref) do
    with {:ok, from} <- line(wanted["after"]),
         {:ok, session} <- session(who, ref, now, opts),
         {:ok, page} <- Status.settled(who, session, from, @lines, opts),
         do: {:ok, Brief.session(session, page, now, @most)}
  end

  defp told(%{"project" => nil} = wanted, who, now, opts) do
    day = {DateTime.to_unix(now) - @day, @each}

    with {:ok, from} <- place(who, wanted["after"], opts),
         {:ok, page} <- Status.projects(who, from, @projects, day, opts),
         do: {:ok, Brief.projects(page, now, @most)}
  end

  # Two projects can have one name, on two computers for one: each is told.
  defp told(%{"project" => name} = wanted, who, now, opts) do
    with {:ok, found} <- projects(who, name, opts),
         {:ok, {found, from}} <- going_on(who, found, wanted["after"], now, opts),
         {shown, rest} = Enum.split(found, @same_name),
         {:ok, told} <- each(shown, from, div(@most, length(shown)), who, now, opts) do
      {:ok, Enum.join(told ++ unshown(rest), "\n\n")}
    end
  end

  defp line(nil), do: {:ok, nil}

  defp line(text) do
    case Integer.parse(text) do
      {line, ""} when line in @places -> {:ok, line}
      _ -> {:error, {:invalid_argument, "after"}}
    end
  end

  defp place(_who, nil, _opts), do: {:ok, nil}

  defp place(who, id, opts) do
    with {:ok, [project | _]} <- projects(who, id, opts), do: {:ok, project.place}
  end

  defp projects(who, name, opts) do
    case Status.named(who, name, opts) do
      {:ok, %{found: [], labels: labels}} -> {:error, {:no_project, name, labels}}
      {:ok, %{found: found}} -> {:ok, found}
      {:error, reason} -> {:error, reason}
    end
  end

  # After a session, only its own project goes on.
  defp going_on(_who, found, nil, _now, _opts), do: {:ok, {found, nil}}

  defp going_on(who, found, ref, now, opts) do
    with {:ok, session} <- session(who, ref, now, opts) do
      case Enum.filter(found, &(&1.project_id == session.project_id)) do
        [] -> {:error, {:no_session, ref}}
        [project] -> {:ok, {[project], session.place}}
      end
    end
  end

  defp session(who, ref, now, opts) do
    case Status.starting(who, ref, @alike, opts) do
      {:ok, %{sessions: []}} -> {:error, {:no_session, ref}}
      {:ok, %{sessions: [session]}} -> {:ok, session}
      {:ok, alike} -> {:error, {:several_sessions, Brief.several(ref, alike, now)}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp unshown([]), do: []

  defp unshown(rest) do
    ids = Enum.map_join(rest, ", ", &inspect(&1.called))
    ["Not shown, though they have the same name: read project #{ids}."]
  end

  defp each([], _from, _most, _who, _now, _opts), do: {:ok, []}

  defp each([project | rest], from, most, who, now, opts) do
    with {:ok, page} <- Status.project(who, project.project_id, from, @sessions, opts),
         {:ok, told} <- each(rest, from, most, who, now, opts),
         do: {:ok, [Brief.project(Map.merge(project, page), now, most) | told]}
  end

  defp refused(:not_permitted) do
    refusal(
      "not_permitted",
      "coding_brief is for the owner's own private chat, or a job set up there that names it."
    )
  end

  defp refused({:invalid_argument, "after"}),
    do: refusal("invalid_argument", "`after` is what the answer to go on from names, as text.")

  defp refused({:invalid_argument, name}),
    do: refusal("invalid_argument", "`#{name}` is a #{name}'s name or reference, as text.")

  defp refused({:several_sessions, said}), do: refusal("several_sessions", said)

  # Forgotten since, or its project's recaps were switched off.
  defp refused({:no_session, ref}) do
    refusal(
      "no_session",
      "No session with the reference #{inspect(ref)} keeps a recap here. Reading its project " <>
        "gives the references there are."
    )
  end

  defp refused(:not_found), do: refusal("no_session", "That session's recap is gone just now.")

  defp refused({:no_project, name, []}),
    do: refusal("no_project", "There is no coding project #{inspect(name)}, or any other yet.")

  defp refused({:no_project, name, labels}) do
    {shown, rest} = Enum.split(labels, @names)
    names = Enum.map_join(shown, ", ", &inspect/1)
    more = if rest == [], do: "", else: ", and #{length(rest)} more, read without a project"

    refusal(
      "no_project",
      "There is no coding project #{inspect(name)}. The projects: #{names}#{more}."
    )
  end

  defp refused(reason) do
    refusal("unavailable", "The coding projects can't be read now (#{inspect(reason)}).")
  end

  defp refusal(code, sentence), do: {:ok, Tool.error(sentence), %{error_code: code}}

  defp opts(context) do
    [repo: Map.get(context, :memory_repo, Repo)]
    |> Keyword.merge(Map.get(context, :coding_opts, []))
  end

  defp now(%{now_fn: now_fn}) when is_function(now_fn, 0), do: now_fn.()
  defp now(_context), do: DateTime.utc_now()
end
