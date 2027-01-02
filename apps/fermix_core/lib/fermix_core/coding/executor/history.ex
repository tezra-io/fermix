defmodule FermixCore.Coding.Executor.History do
  @moduledoc """
  A session's native history, a page at a time from its newest item back.
  Without a cursor a page ends at the session's last item; inside a page
  items are in the order they ran. What was written, and where, the session's
  harness answers (`FermixCore.Coding.Harness`); who reads, the seal on a place an
  app is given and what a history that is missing means are the same for all. This
  interface has no launch or approval actions.
  """
  alias FermixCore.Coding.Executor.Files
  alias FermixCore.Coding.Executor.HistoryPage
  alias FermixCore.Coding.Executor.HistoryRecord
  alias FermixCore.Coding.Executor.Reference
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol

  @typedoc "Where a tail reads on from (`t:FermixCore.Coding.Harness.position/0`)."
  @type position :: Harness.position()
  @typedoc "What an anchor read that the page after it need not read again, in the harness's form."
  @type read :: term()
  @type page :: %{
          task_id: String.t(),
          items: [map()],
          next_cursor: String.t() | nil,
          turns: [%{turn_ref: String.t(), model: String.t() | nil}]
        }

  @doc """
  One page of `task`'s history. `turns` names the turns its items ran in, in
  their order, each with the model that wrote the last of its replies read
  here, nil where the harness's record does not say. `opts` holds the harness's
  options, `reference`, `copies` and, for the first page after an anchor, `read`.
  """
  @spec page(map(), :phone | :desktop, map(), keyword()) :: {:ok, page()} | {:error, term()}
  def page(task, client, request, opts)
      when is_map(task) and client in [:phone, :desktop] and is_map(request) and is_list(opts) do
    with {:ok, task} <- reader(task, client, request["subagent"], opts),
         {:ok, from} <- cursor(task, request["cursor"]) do
      case filled(task, from, Map.get(request, "limit", 50), opts) do
        {:ok, page, next} -> shaped(task, page, next)
        {:error, :unwritten} -> unwritten(task)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # What a read needs of its session: who reads, and a helper's own ID.
  defp reader(task, client, helper, opts) do
    case Keyword.fetch(opts, :reference) do
      {:ok, ref} when is_map(ref) ->
        reader = %{reference: ref, audience: client, copies: opts[:copies], helper: helper}
        {:ok, Map.merge(task, reader)}

      _ ->
        {:error, :invalid_reference}
    end
  end

  # Fermix learns a session's ID only once its harness opened it.
  defp filled(%{native_id: nil}, _from, _limit, _opts), do: {:error, :unwritten}
  defp filled(task, from, limit, opts), do: harness(task).page(task, from, limit, opts)

  defp harness(%{agent: agent}), do: Harnesses.fetch!(agent)

  # A session Fermix started has no native history until its first turn
  # runs. Until then the page is empty with no cursor, as the page of a session
  # whose first record is still being written is, and the turn's live view shows
  # what follows. History there to read and not verifiable, or missing
  # anywhere else, is `history_unavailable`.
  defp unwritten(task) do
    if pending?(task),
      do: {:ok, %{task_id: task.task_id, items: [], next_cursor: nil, turns: []}},
      else: {:error, :history_unavailable}
  end

  # The turn a terminal's request waits in is none Fermix started.
  defp pending?(%{terminal_cards: true}), do: false

  defp pending?(%{active_turn_id: turn, last_result: nil, helper: nil} = task)
       when is_binary(turn),
       do: started?(task)

  defp pending?(_task), do: false

  # A session the owner started here, or one that is a run's.
  defp started?(%{source: "code"}), do: true
  defp started?(task), do: task[:of_run] == true

  defp shaped(task, page, next) do
    {items, turns} = HistoryPage.shown(page)

    with {:ok, token} <- token(task, next),
         do: {:ok, %{task_id: task.task_id, items: items, next_cursor: token, turns: turns}}
  end

  # A cursor seals the place its page ends at, in its harness's own form, for this
  # session and this app alone.
  defp cursor(_task, nil), do: {:ok, nil}

  defp cursor(task, token) when is_binary(token) and byte_size(token) <= 1024 do
    scope = page_scope(task)

    case Reference.open(task.reference, token) do
      {:ok, %{"scope" => ^scope} = place} -> {:ok, Map.delete(place, "scope")}
      _ -> {:error, :stale_page}
    end
  end

  defp cursor(_, _), do: {:error, :stale_page}

  defp token(_task, nil), do: {:ok, nil}

  defp token(task, next) do
    handle = Reference.issue(task.reference, Map.put(next, :scope, page_scope(task)))
    if byte_size(handle) <= 1024, do: {:ok, handle}, else: {:error, :invalid_native_cursor}
  end

  defp page_scope(task) do
    Protocol.digest(%{
      id: task.native_id,
      task: task.task_id,
      client: task.audience,
      helper: task.helper
    })
  end

  @doc "Read again only the native record that advertised this output. Never splice a revised item."
  @spec output(map(), map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def output(task, ctx, id, opts)
      when is_map(task) and is_map(ctx) and is_binary(id) and is_list(opts),
      do:
        again(task, ctx, id, opts, "text/plain", fn row, _ref ->
          HistoryRecord.output(task, row)
        end)

  @doc "The whole change of a file a step named, read again as `output/4` reads an output."
  @spec change(map(), map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def change(task, ctx, id, opts)
      when is_map(task) and is_map(ctx) and is_binary(id) and is_list(opts) do
    again(task, ctx, id, opts, "text/x-diff", fn
      row, %{"file" => n} -> HistoryRecord.change(task, row, n)
      _row, _output -> nil
    end)
  end

  defp again(task, ctx, id, opts, mime, read) do
    with {:ok, %{"position" => place, "item" => item, "sha" => hash} = ref} <-
           Reference.open(ctx, id),
         session = Map.put(task, :helper, ref["helper"]),
         {:ok, row} <- harness(task).record(session, place, opts),
         {^item, bytes} <- read.(row, ref),
         ^hash <- Files.sha256(bytes) do
      {:ok,
       %{
         bytes: bytes,
         native_id: task.native_id,
         sha256: hash,
         size: byte_size(bytes),
         mime: mime
       }}
    else
      _ -> {:error, :output_changed}
    end
  end

  @doc """
  Where a tail on a session starts, the checked path of the file it watches
  from then on, and what was read to find it, which a page read after it
  takes as `read`.
  """
  @spec anchor(map(), :phone | :desktop, keyword()) ::
          {:ok, position(), String.t(), read() | nil} | {:error, term()}
  def anchor(task, client, opts)
      when is_map(task) and client in [:phone, :desktop] and is_list(opts) do
    with {:ok, task} <- reader(task, client, nil, opts), do: harness(task).anchor(task, opts)
  end

  @doc """
  What a session wrote after `position`, each item as this client's
  history page shows it, and the position to read on from, which
  `anchor/3` or an earlier read gave.
  """
  @spec since(map(), :phone | :desktop, position(), keyword()) ::
          {:ok, [map()], position()} | {:error, term()}
  def since(task, client, position, opts)
      when is_map(task) and client in [:phone, :desktop] and is_tuple(position) and is_list(opts) do
    with {:ok, task} <- reader(task, client, nil, opts),
         do: harness(task).since(task, position, opts)
  end
end
