defmodule FermixTestSupport.PagedCodex do
  @moduledoc """
  A stand-in for `codex app-server` over one thread that Codex keeps item by
  item. It pages as the real one does (0.179.0, measured): newest or oldest
  first, `nextCursor` after the page's last item and nil at the thread's end,
  `backwardsCursor` at its first item, which a read in the other direction
  gives again, and neither moved by what is written later.

  A cursor names a place, not an item, so one to items taken back since reads
  what is left before it.

  The pages are files written here, one for each a client may ask for, so a
  request for any other is refused, as Codex refuses a cursor it never gave.
  """
  alias FermixTestSupport.SafeRm

  @script ~S"""
  #!/bin/sh
  set -eu
  while IFS= read -r line; do
    printf '%s\n' "$line" >> "$HOME/requests"
    id=${line#*'"id":'}; id=${id%%[!0-9]*}
    case "$line" in
      *'"initialized"'*) ;;
      *'"initialize"'*) echo '{"id":1,"result":{"userAgent":"codex-cli/0.179.0"}}' ;;
      *'"thread/read"'*) printf '{"id":%s,"result":%s}\n' "$id" "$(cat "$HOME/thread.json")" ;;
      *'"thread/list"'*) printf '{"id":%s,"result":%s}\n' "$id" "$(cat "$HOME/helpers.json")" ;;
      *'"thread/items/list"'*)
        cursor=; case "$line" in *'"cursor":"'*) cursor=${line#*'"cursor":"'}; cursor=${cursor%%'"'*} ;; esac
        order=${line#*'"sortDirection":"'}; order=${order%%'"'*}
        limit=${line#*'"limit":'}; limit=${limit%%[!0-9]*}
        page="$HOME/steps/$order-$limit-$cursor"
        if [ -f "$page" ]; then printf '{"id":%s,"result":' "$id"; cat "$page"; echo '}'
        else printf '{"id":%s,"error":{"code":-32600,"message":"invalid cursor"}}\n' "$id"; fi ;;
      *) printf '{"id":%s,"error":{"code":-32601,"message":"unknown"}}\n' "$id" ;;
    esac
  done
  """
  # What `CodexItems` asks for in one step.
  @step 25

  @doc "The program, installed in `home`, over the thread `id` with no item yet."
  @spec install!(Path.t(), String.t()) :: Path.t()
  def install!(home, id) when is_binary(home) and is_binary(id) do
    exe = Path.join(home, "codex")
    File.write!(exe, @script)
    File.chmod!(exe, 0o700)
    thread = %{"id" => id, "historyMode" => "paginated"}
    put(home, "thread.json", %{"thread" => thread})
    helper = %{"id" => id, "parentThreadId" => "parent", "historyMode" => "paginated"}
    put(home, "helpers.json", %{"data" => [helper], "nextCursor" => nil})
    write!(home, [])
    exe
  end

  @doc "What the thread holds now: `{turn, item}` pairs in the order they ran."
  @spec write!(Path.t(), [{String.t(), map()}]) :: :ok
  def write!(home, items) when is_binary(home) and is_list(items) do
    once = length(Path.wildcard(Path.join(home, "steps/asc-1-at-*")))
    SafeRm.rm_rf!(Path.join(home, "steps"))
    File.mkdir_p!(Path.join(home, "steps"))
    rows = items |> Enum.with_index(1) |> Enum.reverse()
    put(home, "steps/desc-1-", page(rows, 1))

    for n <- 1..max(once, length(rows))//1 do
      older = Enum.drop(rows, max(length(rows) - n + 1, 0))
      put(home, "steps/desc-#{@step}-before-#{n}", page(older, @step))
      put(home, "steps/asc-1-at-#{n}", page(Enum.filter(rows, &(elem(&1, 1) == n)), 1))
    end

    :ok
  end

  @doc "The methods asked for and their parameters, in order, since the last call."
  @spec asked(Path.t()) :: [{String.t(), map()}]
  def asked(home) when is_binary(home) do
    file = Path.join(home, "requests")

    requests =
      file |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

    File.write!(file, "")
    for %{"method" => method} = request <- requests, do: {method, request["params"] || %{}}
  end

  defp page(rows, limit) do
    {shown, rest} = Enum.split(rows, limit)
    data = for {{turn, item}, _n} <- shown, do: %{"turnId" => turn, "item" => item}
    first = with [{_item, n} | _] <- shown, do: "at-#{n}", else: (_ -> nil)

    last =
      with [_ | _] <- rest, {_item, n} <- List.last(shown), do: "before-#{n}", else: (_ -> nil)

    %{"data" => data, "nextCursor" => last, "backwardsCursor" => first}
  end

  defp put(home, name, body),
    do: File.write!(Path.join(home, name), Jason.encode!(body), [:raw])
end
