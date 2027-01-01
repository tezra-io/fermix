defmodule FermixCoding.Acp.Choices do
  @moduledoc """
  What an ACP program lets its client choose for a session. It says so as it opens one, and
  again after each choice: one option for each thing, with the value it has then. The
  protocol's word for what an option is for is its category, and an option is found by that.
  Its ID is the program's own word for it.
  """

  # What the driver knows an option to be for. Any other is left out of what it passes on.
  @kinds ~w(model thought_level mode)
  # The most values of an option that are passed on, and the longest text of one.
  @most 100
  @text_bytes 200

  @typedoc "What is chosen, and the value it is to have."
  @type choice :: {kind :: String.t(), value :: String.t()}

  @doc """
  What the launch `spec` says was chosen, in the order it is set: the level can go by the model.
  The mode is the one part of a set of permissions, so it is found there. The launch has a mode
  of its own beside it, which says what the program is started for.
  """
  @spec chosen(map()) :: [choice()]
  def chosen(spec) when is_map(spec) do
    for {kind, value} when is_binary(value) <- [
          {"model", spec["model"]},
          {"thought_level", spec["effort"]},
          {"mode", get_in(spec, ["permissions", "mode"])}
        ],
        do: {kind, value}
  end

  @doc """
  The option for `kind` as it stands in `options`: the ID it is set by, nil where it has none,
  and the value it has. Nil where there is no such option.
  """
  @spec standing(term(), String.t()) :: {id :: String.t() | nil, value :: String.t()} | nil
  def standing(options, kind) when is_list(options) and is_binary(kind) do
    Enum.find_value(options, fn
      %{"category" => ^kind, "currentValue" => value} = option when is_binary(value) ->
        {if(is_binary(option["id"]), do: option["id"]), value}

      _other ->
        nil
    end)
  end

  def standing(_none, kind) when is_binary(kind), do: nil

  @doc "The value that the option for `kind` has in `options`, nil where there is none."
  @spec value(term(), String.t()) :: String.t() | nil
  def value(options, kind), do: with({_id, value} <- standing(options, kind), do: value)

  @doc """
  The permissions that a session runs with as its `options` stand, which is its mode. Nil where
  the program has no mode.
  """
  @spec permissions(term()) :: %{String.t() => String.t()} | nil
  def permissions(options) do
    mode = value(options, "mode")
    if mode, do: %{"mode" => mode}
  end

  @doc """
  The failure of a turn whose program does not take what was chosen for `kind`. The words that
  an app has for a model are none for a mode, which is a setting that was not confirmed.
  """
  @spec refused(String.t()) :: :model_unavailable | :incompatible
  def refused("mode"), do: :incompatible
  def refused(kind) when kind in @kinds, do: :model_unavailable

  @doc """
  The program's own name for each model it offers, by the ID it says a session's model with. A
  session's model is shown by that name. What has none is shown by its ID.
  """
  @spec model_names(term()) :: %{String.t() => String.t()}
  def model_names(options) when is_list(options) do
    offered =
      Enum.find_value(options, [], fn
        %{"category" => "model", "options" => offered} when is_list(offered) -> offered
        _other -> nil
      end)

    for %{"value" => id, "name" => name} <- values(offered), into: %{}, do: {id, name}
  end

  def model_names(_none), do: %{}

  @doc """
  What can be chosen, for the engine to keep: of each thing the driver knows the option's name,
  the value it has and the values it can have. An option in no form of the protocol, or with
  nothing to choose, is left out.
  """
  @spec offer(term()) :: [map()]
  def offer(options) when is_list(options),
    do: for(kind <- @kinds, entry = Enum.find_value(options, &entry(&1, kind)), do: entry)

  def offer(_none), do: []

  defp entry(%{"category" => kind, "type" => "select", "id" => id} = option, kind)
       when is_binary(id) do
    with %{"name" => name, "currentValue" => value, "options" => offered} <- option,
         true <- text?(name) and text?(value) and is_list(offered),
         [_ | _] = choices <- values(offered) do
      %{"kind" => kind, "name" => name, "value" => value, "choices" => choices}
    else
      _unreadable -> nil
    end
  end

  defp entry(_other, _kind), do: nil

  defp values(offered) do
    for %{"value" => value, "name" => name} <- Enum.take(offered, @most),
        text?(value) and text?(name),
        do: %{"value" => value, "name" => name}
  end

  defp text?(text), do: is_binary(text) and byte_size(text) in 1..@text_bytes
end
