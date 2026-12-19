defmodule FermixCore.Coding.Executor.BriefLink do
  @moduledoc """
  Private home to executor protocol. The owner API cannot submit summary
  results or forge a generation. A linked computer never receives a model
  credential or the home agent's history.
  """
  alias FermixCore.Coding.Home.Route
  alias FermixCore.Harness.MachineStore

  @keys ~w(type project_id generation executor_id binding_revision action)
  @job ~w(task_id stamp revision)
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
    if valid?(req), do: Route.call(s, req), else: {:error, :invalid_brief}
  end

  @spec valid?(map()) :: boolean()
  def valid?(
        %{
          "type" => "coding_brief_sync",
          "executor_id" => id,
          "binding_revision" => revision,
          "project_id" => p,
          "generation" => gen,
          "action" => action
        } = req
      )
      when is_binary(id) and is_binary(p) and byte_size(p) in 1..128 and
             revision in 1..9_007_199_254_740_991 and gen in 1..9_007_199_254_740_991 do
    fields?(action, Map.drop(req, @keys))
  end

  def valid?(_), do: false

  defp fields?(action, data) when action in ~w(pending select revoke recent), do: data == %{}

  defp fields?("list", %{"cursor" => cursor} = d) when map_size(d) == 1,
    do: is_binary(cursor) and byte_size(cursor) <= 128

  defp fields?("correct", %{"text" => text} = d) when is_binary(text) and byte_size(text) <= 384,
    do: fields?("forget", Map.delete(d, "text"))

  defp fields?(action, %{"task_id" => id, "revision" => rev} = d)
       when action in ~w(forget backfill) and map_size(d) == 2,
       do: is_binary(id) and byte_size(id) in 1..128 and rev in 1..9_007_199_254_740_991

  defp fields?("save", %{"facts" => facts} = d) when is_list(facts) and length(facts) in 1..6,
    do: fields?("check", Map.delete(d, "facts")) and Enum.all?(facts, &valid_fact?/1)

  defp fields?(action, %{"stamp" => stamp} = d)
       when action in ~w(check failure) and is_binary(stamp) and byte_size(stamp) == 32,
       do: fields?("forget", Map.delete(d, "stamp"))

  defp fields?(_, _), do: false

  defp valid_fact?(%{"id" => id, "kind" => k, "text" => text} = d) when map_size(d) == 3,
    do:
      is_binary(id) and byte_size(id) == 32 and k in ~w(observed agent owner) and is_binary(text) and
        byte_size(text) <= 384

  defp valid_fact?(_), do: false

  @spec execute(map(), map()) :: {:ok, map()} | {:error, term()}
  def execute(s, %{"action" => action} = req) when is_map(s) do
    op = operation(action, req, now(s.opts))
    cmd = {:brief, s, req["project_id"], req["generation"], op}

    case MachineStore.operation(cmd, server: s.store) do
      {:ok, list} when is_list(list) -> {:ok, %{"rows" => list}}
      {:ok, v} when is_atom(v) -> {:ok, %{"status" => Atom.to_string(v)}}
      {:ok, map} -> {:ok, map}
      {:error, reason} -> {:error, reason}
    end
  end

  defp operation("select", _, now), do: {:select, true, now}
  defp operation("revoke", _, now), do: {:select, false, now}
  defp operation("list", req, now), do: {:list, now, req["cursor"]}
  defp operation("recent", _, now), do: {:recent, now}
  defp operation("pending", _, now), do: {:pending, now}
  defp operation("failure", req, now), do: {:failure, Map.take(req, @job), now}
  defp operation("check", req, now), do: {:check, Map.take(req, @job), now}
  defp operation("save", req, now), do: {:save, Map.take(req, @job), req["facts"], now}

  defp operation("correct", req, now),
    do: {:correct, req["task_id"], req["revision"], req["text"], now}

  defp operation("forget", req, _), do: {:forget, req["task_id"], req["revision"]}
  defp operation("backfill", req, now), do: {:backfill, req["task_id"], req["revision"], now}

  @spec now(keyword()) :: integer()
  def now(opts) when is_list(opts),
    do: Keyword.get(opts, :brief_now, fn -> System.system_time(:second) end).()
end
