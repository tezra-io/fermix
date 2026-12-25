defmodule FermixCore.Tools.CodingBrief do
  @moduledoc """
  What is going on in the owner's coding projects: a line for each and for
  the sessions of the last day, or one project's last recaps
  (`Coding.Home.Status`, told by `Coding.Home.Brief`). It reads what the home
  keeps, starts no session and asks no agent.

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

  # How many of a project's last used sessions one reading brings.
  @sessions 10
  # How many projects of one name it brings, and how many names a refusal gives.
  @same_name 3
  @names 50
  # What is told of every project at once: the sessions of the last day, up to so many.
  @day 86_400
  @day_sessions 30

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
      "project, that one; without, all of them and the last day's sessions. A project is " <>
      "called what its folder is, so a name you can't place may be one, and memory holds " <>
      "none of this. Starting a coding agent or setting up a job needs no reading first, and " <>
      "waits for the owner after one."
  end

  @impl true
  def when_to_use,
    do:
      "When the owner asks how a coding project stands, what a coding session did, or what it " <>
        "left to do, or asks after a name you can't place."

  @impl true
  @spec parameters() :: map()
  def parameters do
    %{
      type: "object",
      properties: %{project: %{type: "string", description: "A project's name."}},
      additionalProperties: false
    }
  end

  @impl true
  def examples do
    [
      %{args: %{}, note: "every project and the sessions of the last day"},
      %{args: %{"project" => "Orchard"}, note: "one project's recaps"}
    ]
  end

  @impl true
  def failure_modes do
    [
      %{tag: "no_project", description: "no project has that name; the names are given"},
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
    case Map.get(args, "project") do
      nil -> {:ok, nil}
      name when is_binary(name) -> {:ok, name |> String.trim() |> given()}
      _other -> {:error, :invalid_project}
    end
  end

  defp given(""), do: nil
  defp given(name), do: name

  defp told(nil, who, now, opts) do
    with {:ok, page} <- Status.projects(who, opts),
         {:ok, day} <- Status.since(who, DateTime.to_unix(now) - @day, @day_sessions, opts),
         do: {:ok, Brief.projects(page, day, now)}
  end

  # Two projects can have one name, on two computers for one: each is told.
  defp told(name, who, now, opts) do
    with {:ok, %{ids: [_ | _] = ids}} <- Status.named(who, name, opts),
         {shown, rest} = Enum.split(ids, @same_name),
         {:ok, told} <- each(shown, who, now, opts) do
      {:ok, Enum.join(told ++ unshown(length(rest)), "\n\n")}
    else
      {:ok, %{ids: [], labels: labels}} -> {:error, {:no_project, name, labels}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp unshown(0), do: []
  defp unshown(1), do: ["Not shown: 1 more project of this name."]
  defp unshown(n), do: ["Not shown: #{n} more projects of this name."]

  defp each([], _who, _now, _opts), do: {:ok, []}

  defp each([id | rest], who, now, opts) do
    with {:ok, project} <- Status.project(who, id, nil, @sessions, opts),
         {:ok, told} <- each(rest, who, now, opts),
         do: {:ok, [Brief.project(project, now) | told]}
  end

  defp refused(:not_permitted) do
    refusal(
      "not_permitted",
      "coding_brief is for the owner's own private chat, or a job set up there that names it."
    )
  end

  defp refused(:invalid_project), do: refusal("invalid_project", "`project` is a project's name.")

  defp refused({:no_project, name, []}),
    do: refusal("no_project", "There is no coding project #{inspect(name)}, or any other yet.")

  defp refused({:no_project, name, labels}) do
    {shown, rest} = Enum.split(labels, @names)
    names = Enum.map_join(shown, ", ", &inspect/1)
    more = if rest == [], do: "", else: ", and #{length(rest)} more"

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
