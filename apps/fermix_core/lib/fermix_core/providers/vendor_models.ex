defmodule FermixCore.Providers.VendorModels do
  @moduledoc """
  Reads a vendor's own model list (OpenAI, Anthropic, SpaceXAI) into the ids
  Fermix offers in place of the shipped ones (`ModelListing.vendor_models/2`).
  Pure: `ModelListing` makes the request, this reads its body.

  A listed model is kept when it is not on its way out (OpenAI's
  `shutdown_date` is null; Anthropic's `lifecycle` is `active`, or absent;
  xAI marks nothing), was released on or after `@released_since`, and
  `ModelCatalog.entry_for/2` has facts for it, its own or, for a newer version
  of a shipped model, that model's: the vendor says which models exist, never
  what they are. An entry without a
  string id or a usable date is dropped. The ids come newest first, the id
  breaking a tie.
  """

  alias FermixCore.Providers.ModelCatalog

  # Only ever moves forward, to trim old models from the pickers.
  @released_since ~U[2026-01-01 00:00:00Z]

  @type provider :: :openai | :anthropic | :xai

  @doc """
  The ids `body`, the vendor's answer from `url`, offers, newest first; an
  answer of another shape, or an Anthropic list with a further page, is
  `{:error, sentence}` naming `url`.
  """
  @spec read(provider(), term(), String.t()) :: {:ok, [String.t()]} | {:error, String.t()}
  def read(:openai, %{"data" => models}, _url) when is_list(models),
    do: {:ok, kept(:openai, models)}

  def read(:anthropic, %{"has_more" => true}, url),
    do: {:error, "the model list from #{url} has more than one page, which Fermix does not read"}

  def read(:anthropic, %{"data" => models}, _url) when is_list(models),
    do: {:ok, kept(:anthropic, models)}

  def read(:xai, %{"models" => models}, _url) when is_list(models),
    do: {:ok, kept(:xai, models)}

  def read(provider, _body, url) when provider in [:openai, :anthropic, :xai] and is_binary(url),
    do: {:error, "unexpected response from #{url}"}

  defp kept(provider, models) do
    since = DateTime.to_unix(@released_since)

    models
    |> Enum.flat_map(&dated(provider, &1))
    |> Enum.filter(fn {id, released, model} ->
      released >= since and current?(provider, model) and
        ModelCatalog.entry_for(provider, id) != nil
    end)
    |> Enum.sort_by(fn {id, released, _model} -> {-released, id} end)
    |> Enum.map(fn {id, _released, _model} -> id end)
  end

  # `[{id, released_unix_seconds, model}]`, or `[]` for an entry without a
  # string id or a usable date.
  defp dated(:anthropic, %{"id" => id, "created_at" => created_at} = model)
       when is_binary(id) and is_binary(created_at) do
    case DateTime.from_iso8601(created_at) do
      {:ok, released, _offset} -> [{id, DateTime.to_unix(released), model}]
      {:error, _reason} -> []
    end
  end

  defp dated(provider, %{"id" => id, "created" => created} = model)
       when provider in [:openai, :xai] and is_binary(id) and is_integer(created),
       do: [{id, created, model}]

  defp dated(_provider, _model), do: []

  defp current?(:openai, model), do: Map.get(model, "shutdown_date") == nil
  defp current?(:anthropic, model), do: Map.get(model, "lifecycle", "active") == "active"
  defp current?(:xai, _model), do: true
end
