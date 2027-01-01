defmodule FermixCoding.Codex.Cards do
  @moduledoc """
  The words a Codex request's card shows, read from the app-server's v2
  request shapes. Each function returns `{:ok, title, detail}`, or `:error`
  for a shape it has no words for, which keeps the raw form. A readable
  card shows the whole request: access a request widens comes first. A
  path is written as `FermixCoding.Driver.shown_path/3` writes it; what goes
  back to Codex is unchanged.
  """
  alias FermixCoding.Driver
  alias FermixCoding.McpRequest

  @type place :: %{required(:cwd) => String.t(), required(:home) => String.t() | nil}
  @type card :: {:ok, String.t(), String.t()} | :error

  @protocols %{
    "http" => "HTTP",
    "https" => "HTTPS",
    "socks5Tcp" => "SOCKS5 (TCP)",
    "socks5Udp" => "SOCKS5 (UDP)"
  }
  @specials %{
    "root" => "the whole file system",
    "minimal" => "the system files every command needs",
    "tmpdir" => "the temporary folder",
    "slash_tmp" => "/tmp"
  }

  @doc "A command request. Only a plain command reads as words."
  @spec command(map(), place()) :: card()
  def command(%{"command" => cmd} = p, %{cwd: "/" <> _} = place)
      when is_binary(cmd) and cmd != "" do
    with true <- p["kind"] in [nil, "command"],
         {:ok, notes} <- notes(p, place),
         base = p["cwd"] || place.cwd,
         {:ok, reach} <- reach(p["networkApprovalContext"]),
         {:ok, more} <- more_access(p["additionalPermissions"], base, place) do
      wider = if reach ++ more == [], do: [], else: [Enum.join(reach ++ more, "\n")]
      {:ok, command_title(p["commandActions"], base, place), detail(wider ++ [cmd], notes)}
    else
      _ -> :error
    end
  end

  def command(_p, _place), do: :error

  @doc """
  A file-change request over the patch of the item it gates, or `nil` when
  Codex listed no files for that item.
  """
  @spec file_change(map(), list() | nil, place()) :: card()
  def file_change(p, patch, %{cwd: "/" <> _} = place) when is_map(p) do
    with {:ok, root} <- root(p["grantRoot"], place),
         {:ok, why} <- text_line(p["reason"], "Reason: "),
         {:ok, title, blocks} <- patch(patch, place) do
      {:ok, title, detail(root ++ blocks, why)}
    else
      _ -> :error
    end
  end

  @doc "A request for more access."
  @spec permissions(map(), place()) :: card()
  def permissions(%{"permissions" => profile} = p, %{cwd: "/" <> _} = place) do
    with {:ok, notes} <- notes(p, place),
         {:ok, [_ | _] = asks} <- profile(profile, p["cwd"] || place.cwd, place) do
      {:ok, "Allow more access", detail([Enum.join(asks, "\n")], notes)}
    else
      _ -> :error
    end
  end

  def permissions(_p, _place), do: :error

  @doc """
  A call of an MCP server's tool, with what it is given. The title is made of the server's
  own name, which Codex gives, and the words that whoever asks can write are marked.
  """
  @spec tool(map()) :: card()
  def tool(%{
        "serverName" => server,
        "message" => message,
        "requestedSchema" => %{"properties" => none},
        "_meta" => %{"tool_name" => name} = call
      })
      when is_binary(message) and none == %{} do
    with true <- McpRequest.name?(server) and McpRequest.name?(name),
         {:ok, given} <- given(call["tool_params"]),
         {:ok, about} <- text_line(call["tool_description"], "What the server says of it: ") do
      {:ok, "Use #{name} from MCP server #{server}",
       Enum.join([given, "Asked as: " <> message | about], "\n\n")}
    else
      _ -> :error
    end
  end

  def tool(_p), do: :error

  # Codex names no arguments for a tool that it calls without any.
  defp given(none) when none in [nil, %{}], do: {:ok, "No arguments."}
  defp given(params) when is_map(params), do: {:ok, Jason.encode!(params, pretty: true)}
  defp given(_params), do: :error

  defp detail(parts, []), do: Enum.join(parts, "\n\n")
  defp detail(parts, notes), do: Enum.join(parts ++ [Enum.join(notes, "\n")], "\n\n")

  # Where a request runs and why. The session's own folder goes without
  # saying.
  defp notes(p, place) do
    with {:ok, where} <- folder(p["cwd"], place),
         {:ok, env} <- text_line(p["environmentId"], "Environment: "),
         {:ok, why} <- text_line(p["reason"], "Reason: ") do
      {:ok, where ++ env ++ why}
    end
  end

  defp folder(nil, _place), do: {:ok, []}

  defp folder(cwd, place) when is_binary(cwd) and cwd != "" do
    case shown(cwd, place) do
      "." -> {:ok, []}
      path -> {:ok, ["In " <> path]}
    end
  end

  defp folder(_cwd, _place), do: :error

  defp text_line(nil, _label), do: {:ok, []}
  defp text_line("", _label), do: {:ok, []}
  defp text_line(text, label) when is_binary(text), do: {:ok, [label <> text]}
  defp text_line(_text, _label), do: :error

  defp shown(path, place), do: Driver.shown_path(path, place.cwd, place.home)

  # A path a request names, from the folder the request runs in.
  defp at("/" <> _ = path, _base, place), do: shown(path, place)
  defp at("~" <> _ = path, _base, _place), do: path
  defp at(path, base, place), do: shown(Path.join(base, path), place)

  defp reach(nil), do: {:ok, []}

  defp reach(%{"host" => host, "protocol" => protocol} = context)
       when map_size(context) == 2 and is_map_key(@protocols, protocol) and is_binary(host) do
    if subject?(host),
      do: {:ok, ["Asks to reach #{host} over #{@protocols[protocol]}."]},
      else: :error
  end

  defp reach(_context), do: :error

  defp more_access(nil, _base, _place), do: {:ok, []}

  defp more_access(profile, base, place) do
    case profile(profile, base, place) do
      {:ok, []} -> {:ok, []}
      {:ok, asks} -> {:ok, ["Asks for more access:" | asks]}
      :error -> :error
    end
  end

  # A command's title from the one action Codex parsed it to, when Codex
  # knows that action; the detail always holds the command itself.
  defp command_title([%{"type" => "read", "name" => name}], _base, _place) when is_binary(name) do
    if subject?(name), do: "Read " <> name, else: "Run a command"
  end

  defp command_title([%{"type" => "listFiles"} = action], base, place),
    do: "List files" <> within(action["path"], base, place)

  defp command_title([%{"type" => "search", "query" => query} = action], base, place)
       when is_binary(query) do
    if subject?(query),
      do: "Search for " <> query <> within(action["path"], base, place),
      else: "Run a command"
  end

  defp command_title(_actions, _base, _place), do: "Run a command"

  defp within(path, base, place) when is_binary(path) and path != "" do
    case at(path, base, place) do
      "." -> ""
      shown -> " in " <> shown
    end
  end

  defp within(_path, _base, _place), do: ""

  defp root(nil, _place), do: {:ok, []}

  defp root(dir, place) when is_binary(dir) and dir != "",
    do: {:ok, ["Asks to allow writes under #{shown(dir, place)} for the rest of the session."]}

  defp root(_dir, _place), do: :error

  defp patch(patch, _place) when patch in [nil, []],
    do: {:ok, "Change files", ["Codex did not list the files it wants to change."]}

  defp patch(patch, place) when is_list(patch) do
    blocks = Enum.map(patch, &change(&1, place))

    cond do
      not Enum.all?(blocks, &is_tuple/1) -> :error
      length(blocks) == 1 -> {:ok, elem(hd(blocks), 0), [elem(hd(blocks), 1)]}
      true -> {:ok, "Change #{length(blocks)} files", Enum.map(blocks, &elem(&1, 1))}
    end
  end

  defp patch(_patch, _place), do: :error

  # A change as its verb and path over its diff, with the title a card
  # that holds it alone takes.
  defp change(%{"path" => path, "kind" => kind, "diff" => diff} = change, place)
       when map_size(change) == 3 and is_binary(path) and path != "" and is_binary(diff) do
    case verb(kind, place) do
      {:ok, verb, target} ->
        head = verb <> " " <> shown(path, place) <> target
        lines = Enum.reject([head, String.trim_trailing(diff)], &(&1 == ""))
        {verb <> " " <> Path.basename(path), Enum.join(lines, "\n")}

      :error ->
        :error
    end
  end

  defp change(_change, _place), do: :error

  defp verb(%{"type" => "add"} = kind, _place) when map_size(kind) == 1, do: {:ok, "Create", ""}

  defp verb(%{"type" => "delete"} = kind, _place) when map_size(kind) == 1,
    do: {:ok, "Delete", ""}

  defp verb(%{"type" => "update"} = kind, place) do
    case kind do
      %{"move_path" => to} when map_size(kind) == 2 and is_binary(to) and to != "" ->
        {:ok, "Move", " to " <> shown(to, place)}

      %{"move_path" => nil} when map_size(kind) == 2 ->
        {:ok, "Edit", ""}

      _ when map_size(kind) == 1 ->
        {:ok, "Edit", ""}

      _ ->
        :error
    end
  end

  defp verb(_kind, _place), do: :error

  # A permission profile: the network, the legacy read and write lists,
  # then each sandbox entry. `globScanMaxDepth` only tunes how deep a glob
  # looks, so it adds no line.
  defp profile(profile, base, place) when is_map(profile) do
    with true <- only?(profile, ~w(network fileSystem)),
         {:ok, network} <- network(profile["network"]),
         {:ok, files} <- file_system(profile["fileSystem"], base, place) do
      {:ok, network ++ files}
    else
      _ -> :error
    end
  end

  defp profile(_profile, _base, _place), do: :error

  defp network(nil), do: {:ok, []}

  defp network(%{} = network) do
    case {only?(network, ["enabled"]), network["enabled"]} do
      {true, true} -> {:ok, ["Use the network"]}
      {true, off} when off in [nil, false] -> {:ok, []}
      _ -> :error
    end
  end

  defp network(_network), do: :error

  defp file_system(nil, _base, _place), do: {:ok, []}

  defp file_system(%{} = files, base, place) do
    legacy = fn verb -> &legacy(&1, verb, base, place) end

    with true <- only?(files, ~w(read write entries globScanMaxDepth)),
         true <- is_nil(files["globScanMaxDepth"]) or is_integer(files["globScanMaxDepth"]),
         {:ok, read} <- listed(files["read"], legacy.("Read")),
         {:ok, write} <- listed(files["write"], legacy.("Write")),
         {:ok, entries} <- listed(files["entries"], &entry(&1, base, place)) do
      {:ok, read ++ write ++ entries}
    else
      _ -> :error
    end
  end

  defp file_system(_files, _base, _place), do: :error

  defp listed(nil, _line), do: {:ok, []}

  defp listed(list, line) when is_list(list) and length(list) <= 64 do
    lines = Enum.map(list, line)

    if Enum.all?(lines, &match?({:ok, _}, &1)),
      do: {:ok, Enum.map(lines, &elem(&1, 1))},
      else: :error
  end

  defp listed(_list, _line), do: :error

  defp legacy(path, verb, base, place) when is_binary(path) and path != "",
    do: {:ok, verb <> " " <> at(path, base, place)}

  defp legacy(_path, _verb, _base, _place), do: :error

  defp entry(%{"access" => access, "path" => target} = entry, base, place)
       when map_size(entry) == 2 and access in ~w(read write deny) do
    case target(target, base, place) do
      {:ok, words} -> {:ok, String.capitalize(access) <> " " <> words}
      :error -> :error
    end
  end

  defp entry(_entry, _base, _place), do: :error

  defp target(%{"type" => "path", "path" => path} = t, base, place)
       when map_size(t) == 2 and is_binary(path) and path != "",
       do: {:ok, at(path, base, place)}

  defp target(%{"type" => "glob_pattern", "pattern" => pattern} = t, _base, _place)
       when map_size(t) == 2 and is_binary(pattern) do
    if subject?(pattern), do: {:ok, "files matching " <> pattern}, else: :error
  end

  defp target(%{"type" => "special", "value" => value} = t, _base, _place)
       when map_size(t) == 2,
       do: special(value)

  defp target(_target, _base, _place), do: :error

  defp special(%{"kind" => kind} = value)
       when map_size(value) == 1 and is_map_key(@specials, kind),
       do: {:ok, @specials[kind]}

  defp special(%{"kind" => "project_roots"} = value) do
    case {only?(value, ~w(kind subpath)), value["subpath"]} do
      {true, nil} -> {:ok, "the project folders"}
      {true, sub} when is_binary(sub) and sub != "" -> {:ok, sub <> " in the project folders"}
      _ -> :error
    end
  end

  defp special(_value), do: :error

  defp subject?(text), do: byte_size(text) in 1..255 and not String.contains?(text, "\n")

  defp only?(map, keys), do: Enum.all?(Map.keys(map), &(&1 in keys))
end
