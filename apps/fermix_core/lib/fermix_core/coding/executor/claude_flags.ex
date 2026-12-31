defmodule FermixCore.Coding.Executor.ClaudeFlags do
  @moduledoc """
  Whether Claude Code last ran a session with its feature flags, as the
  session's own file says. It fetches none where the owner turned its telemetry
  off, which the terminals of a VS Code that sends none do for them.

  What Fermix starts on a session runs it as it last ran (`ClaudeHost`), for two
  reasons. Telemetry is the owner's choice, and a session they keep it off for
  sends none because Fermix took a turn in it. And without its flags Claude Code
  describes its tools to the provider in another way: the provider ties what the
  agent thought to the tools it had, so asked the other way it drops that
  thinking and reads nothing after it from its cache, and a long session is paid
  for once more.

  Claude Code writes a row for each request, which names the request's shape,
  and a shape's tools once. The two have to agree: tools marked for streaming in
  a request without the provenance header ran with the flags, unmarked ones in
  one with it without them. Anything else, an older Claude Code's file among it,
  does not tell. The file is read from its end, back to the newest turn's
  request and its shape, 64 MiB at most.
  """
  alias FermixCore.Coding.Executor.ClaudeTranscript
  alias FermixCore.Coding.Executor.LineReader

  @bytes 67_108_864
  # The session's own turns, in a terminal and driven. Claude Code's helpers
  # and its own errands have other tools.
  @turns ~w(repl_main_thread sdk)
  @row ~s("api-request)

  @spec last(map(), keyword()) :: {:ok, :on | :off} | {:error, atom()}
  def last(%{native_id: id, cwd: cwd} = session, opts)
      when is_binary(id) and is_binary(cwd) and is_list(opts) do
    with {:ok, path} <- ClaudeTranscript.resolve(session, opts),
         {:ok, %{type: :regular, size: size}} <- File.lstat(path),
         {:ok, fd} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        fd |> LineReader.back(size, @bytes, nil, &look/2) |> told()
      after
        :ok = :file.close(fd)
      end
    else
      {:error, reason} -> {:error, reason}
      _no_session_file -> {:error, :history_unavailable}
    end
  end

  # The newest turn's request is met first, and its shape before it.
  defp look({:long, _stop}, met), do: {:cont, met}

  defp look({_start, _stop, line}, met) do
    if :binary.match(line, @row) == :nomatch,
      do: {:cont, met},
      else: line |> Jason.decode() |> row(met)
  end

  defp row({:ok, %{"type" => "api-request", "querySource" => from} = request}, nil)
       when from in @turns do
    case request do
      %{"shapeHash" => hash, "params" => %{"betas" => betas}} when is_list(betas) ->
        {:cont, {hash, Enum.any?(betas, &provenance?/1)}}

      _of_another_form ->
        {:halt, nil}
    end
  end

  defp row({:ok, %{"type" => "api-request-shape", "shapeHash" => hash} = row}, {hash, header?}) do
    case row do
      %{"shape" => %{"tools" => tools}} when is_list(tools) ->
        {:halt, {Enum.any?(tools, &match?(%{"eager_input_streaming" => _}, &1)), header?}}

      _of_another_form ->
        {:halt, nil}
    end
  end

  defp row(_other, met), do: {:cont, met}

  defp provenance?("tool-provenance-" <> _date), do: true
  defp provenance?(_other), do: false

  defp told({:halt, {true, false}}), do: {:ok, :on}
  defp told({:halt, {false, true}}), do: {:ok, :off}
  defp told({:error, reason}), do: {:error, reason}
  defp told(_neither), do: {:error, :not_told}
end
