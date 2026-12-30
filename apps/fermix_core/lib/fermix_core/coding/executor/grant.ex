defmodule FermixCore.Coding.Executor.Grant do
  @moduledoc """
  The access a turn runs under, as a message it sends keeps it while it waits
  (`Store.Messages`): which device asked for the turn, over which pairing or
  link. It holds names and revisions and no credential, so it opens nothing by
  itself: it is checked again, on the home as any stored Code binding is and on
  a linked computer against its link, each time a message is delivered.
  """
  alias FermixCore.Coding.Executor.Link
  alias FermixCore.Coding.Home.Service

  @home ~w(client device owner home epoch executor_id binding_revision pairing generation)a
  @link ~w(client device owner home epoch executor_id binding_revision actor)a
  @clients %{"phone" => :phone, "desktop" => :desktop}
  # What the check answers once the access itself is gone, not only out of
  # reach for now: Code turned off, a device unpaired or a computer unlinked.
  @ended [
    :disabled,
    :not_authorized,
    :continue_required,
    :stale_binding,
    :stale_epoch,
    :link_denied
  ]

  @doc "What to keep of scope `s`: the home's own, or a linked computer's."
  @spec keep(map()) :: %{String.t() => term()}
  def keep(%{repo: _} = s), do: kept(s, @home, "home")
  def keep(s) when is_map(s), do: kept(s, @link, "link")

  defp kept(s, keys, via) do
    s
    |> Map.take(keys)
    |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
    |> Map.merge(%{"via" => via, "client" => Atom.to_string(s.client)})
  end

  @doc """
  The scope the kept access gives now, or `{:error, reason}`. `ended?/1` says
  whether the access is gone or this computer cannot tell now.
  """
  @spec resume(%{String.t() => term()}, keyword()) :: {:ok, map()} | {:error, term()}
  def resume(%{"via" => "home"} = kept, opts) when is_list(opts),
    do: Service.resume(named(kept, @home), opts)

  def resume(%{"via" => "link"} = kept, opts) when is_list(opts),
    do: Link.resume(named(kept, @link), opts)

  defp named(kept, keys) do
    keys
    |> Map.new(&{&1, kept[Atom.to_string(&1)]})
    |> Map.update!(:client, &Map.fetch!(@clients, &1))
  end

  @spec ended?(term()) :: boolean()
  def ended?(reason), do: reason in @ended
end
