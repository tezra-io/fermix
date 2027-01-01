defmodule FermixTestSupport.PaperAdapter do
  @moduledoc """
  The adapter of a run that `FermixTestSupport.PaperHarness` does once. It stands for the next
  harness a chat or a job can start: nothing else in the tree knows it, so what the run tool,
  the access gate and a follow-up do for it, they do from what it answers here. A caller puts
  it on the list with `adapters: [..., #{inspect(__MODULE__)}]` (`FermixCore.Harness.Vendors`),
  or with `:harness_adapters` in a turn's context.
  """

  @behaviour FermixCore.Harness.Adapter

  alias FermixCore.Harness.Adapter

  @impl true
  def vendor, do: "paper"

  @impl true
  def arguments do
    [
      sheet_size: %{type: "string", enum: ["a4", "a5"], description: "The size of the sheet."},
      creases: %{type: "integer", description: "The most creases a fold may have."}
    ]
  end

  @impl true
  def plan(params, ctx) when is_map(params) and is_map(ctx) do
    with {:ok, program} <- Adapter.resolve_binary("paper", ctx) do
      {:ok,
       %{
         binary: program,
         argv: ["fold" | Enum.map(params, fn {key, value} -> "#{key}=#{value}" end)] ++ [:prompt],
         cwd: Map.fetch!(ctx, :cwd),
         extra_lock_roots: [],
         resumable: false,
         env_names: []
       }}
    end
  end

  @impl true
  def terminal?(%{"type" => type}), do: type in ["folded", "torn"]
  def terminal?(_event), do: false

  @impl true
  def extract(%{"sheet" => sheet}) when is_binary(sheet), do: %{vendor_session_id: sheet}
  def extract(_event), do: %{}

  @impl true
  def resume_hint(_row), do: nil
end
