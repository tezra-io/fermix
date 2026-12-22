defmodule FermixCore.Coding.Home.BriefLink do
  @moduledoc """
  The home's end of the private brief protocol: build one request for a
  project's brief generation, check it as the executor will, and send it
  over the route. The executor's end is `Coding.Executor.BriefLink`.
  """
  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Home.Route

  @spec call(map(), map(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def call(s, g, action, data \\ %{})
      when is_map(s) and is_map(g) and is_binary(action) and is_map(data) do
    fields = %{
      "type" => "coding_brief_sync",
      "executor_id" => s.executor_id,
      "binding_revision" => s.binding_revision,
      "project_id" => g.project_id,
      "generation" => g.revision,
      "action" => action
    }

    req = Map.merge(data, fields)
    if Executor.BriefLink.valid?(req), do: Route.call(s, req), else: {:error, :invalid_brief}
  end
end
