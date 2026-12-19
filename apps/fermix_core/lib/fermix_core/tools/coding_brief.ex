defmodule FermixCore.Tools.CodingBrief do
  @moduledoc "Read approved project summaries in an authenticated private owner turn."
  @behaviour FermixCore.Capabilities.Builtin.Tool

  alias FermixCore.Capabilities.Builtin.Tool
  alias FermixCore.Coding.Home.BriefRecall
  alias FermixCore.Tools.Support

  @impl true
  def name, do: "coding_brief"
  @impl true
  def category, do: :memory
  @impl true
  def description,
    do:
      "Read recent, dated coding project decisions and reports shared by the owner. Read-only. No transcripts or commands."

  @impl true
  def when_to_use,
    do: "When the owner asks about recent work, decisions or next steps across coding projects."

  @impl true
  def parameters,
    do: %{
      type: "object",
      properties: %{project: %{type: "string", description: "Optional exact project name."}},
      additionalProperties: false
    }

  @spec advertise?(map()) :: boolean()
  def advertise?(context) when is_map(context), do: BriefRecall.authorize(context) == :ok

  @impl true
  @spec execute(map(), Tool.context()) :: {:ok, Tool.tool_result()}
  def execute(args, context) when is_map(args) and is_map(context) do
    Support.run(name(), Map.delete(context, :tool_trace), fn -> read(args, context) end)
  end

  defp read(args, context) do
    with true <- valid?(args),
         {:ok, content} <- BriefRecall.lookup(context, args["project"]) do
      text =
        if content == "", do: "No current shared project updates are available.", else: content

      {:ok, Tool.success(text)}
    else
      _ -> Support.error("Shared project briefs are unavailable on this turn.")
    end
  end

  defp valid?(%{"project" => p} = args) when map_size(args) == 1 and is_binary(p),
    do: byte_size(p) in 1..128

  defp valid?(args), do: args == %{}
end
