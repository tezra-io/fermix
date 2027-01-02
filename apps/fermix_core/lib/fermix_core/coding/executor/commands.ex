defmodule FermixCore.Coding.Executor.Commands do
  @moduledoc """
  The commands and skills a harness's program lists in a folder, which the owner chooses
  from as they write a message. Fermix has no list of its own: each entry is one the program
  said, in its words and its order, and only its own screen's are left out, by the harness.

  They are part of the facts of that folder (`AgentFacts`), which keeps them in memory
  alone. Their names and descriptions are the owner's, so none goes to a log, to telemetry
  or to a push.
  """
  alias FermixCoding.Wire
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol
  alias FermixCore.RawFile

  # What one answer may hold, so that the whole list goes in one line of any transport.
  @most 500
  @name_bytes 100
  @description_bytes 240
  @hint_bytes 100
  @source_bytes 60

  # A name has to be found again in a message, so it is one word that shows every character.
  @name ~r/\A[^\s\p{C}]+\z/u

  @typedoc """
  One of them: its `name` and what it is for, `insert`, which starts the message that runs it,
  and `hint`, which says what may follow. `source` is the program's own word for where it
  comes from. `path` is where a skill's file is, for a program that asks for it by that. It
  stays on this computer.
  """
  @type entry :: %{
          required(:id) => String.t(),
          required(:name) => String.t(),
          required(:description) => String.t(),
          required(:kind) => String.t(),
          required(:insert) => String.t(),
          optional(:hint) => String.t(),
          optional(:source) => String.t(),
          optional(:path) => Path.t()
        }

  @doc """
  The entries to keep of what the program of `agent` listed, in its order. Each of `listed` has
  a `name`, a `description` and a `kind` ("command" or "skill"), the `sign` that is written
  before its name, and may have a `hint`, a `source` and a `path`. Text is one line, cut at its
  bound. One whose name could not be written in a message is left out, since a name that was cut
  would run nothing.
  """
  @spec kept(String.t(), [map()]) :: [entry()]
  def kept(agent, listed) when is_binary(agent) and is_list(listed) do
    listed
    |> Stream.filter(&named?/1)
    |> Stream.map(&entry(agent, &1))
    |> Stream.uniq_by(& &1.id)
    |> Enum.take(@most)
  end

  defp named?(%{name: name}),
    do:
      is_binary(name) and byte_size(name) <= @name_bytes and String.valid?(name) and
        name =~ @name

  # Two skills can have one name, as the owner's own and a project's do, and are told apart
  # by their files.
  defp entry(agent, %{name: name, kind: kind, sign: sign} = said) do
    path = said[:path]

    %{
      id: Protocol.digest(%{agent: agent, kind: kind, name: name, path: path}),
      name: name,
      description: Wire.line(said[:description], @description_bytes) || "",
      hint: Wire.line(said[:hint], @hint_bytes),
      kind: kind,
      source: Wire.line(said[:source], @source_bytes),
      insert: sign <> name <> " ",
      path: path
    }
    |> Map.reject(fn {_field, value} -> is_nil(value) end)
  end

  @doc "Whether the harness of that name has such a list (`c:FermixCore.Coding.Harness.command/2`)."
  @spec listed?(String.t()) :: boolean()
  def listed?(agent) when is_binary(agent), do: Harnesses.can?(agent, :command)

  @doc """
  The list an app is shown, from the facts of a folder. A program from before it could list
  them says nothing of any, and is refused. Where a session has to say them first
  (`c:FermixCore.Coding.Harness.commands_said/1`) the facts have an empty list until one did.
  """
  @spec shown(map()) :: {:ok, [map()]} | {:error, :unsupported_operation}
  def shown(%{commands: entries}) when is_list(entries),
    do: {:ok, Enum.map(entries, &Map.delete(&1, :path))}

  def shown(facts) when is_map(facts), do: {:error, :unsupported_operation}

  @doc """
  What goes to the driver beside `text`, the message the owner wrote with the entry `id` chosen,
  as the harness says it. One that is on the list no more starts nothing, and neither does one
  whose file is gone since the list was read: the program would run the words without it, and
  say nothing of that.
  """
  @spec chosen(map(), String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, :command_unavailable}
  def chosen(facts, agent, id, text)
      when is_map(facts) and is_binary(agent) and is_binary(id) and is_binary(text) do
    with true <- listed?(agent),
         %{} = entry <- Enum.find(facts[:commands] || [], &(&1.id == id)),
         true <- there?(entry) do
      {:ok, Harnesses.fetch!(agent).command(entry, text)}
    else
      _gone -> {:error, :command_unavailable}
    end
  end

  # By its file, at the end of any link, where the program reads it by that.
  defp there?(%{path: path}), do: match?({:ok, %{type: :regular}}, RawFile.stat(path))
  defp there?(_entry), do: true
end
