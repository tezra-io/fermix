defmodule FermixCoding.Form do
  @moduledoc """
  A form the owner is asked to fill in, by an ACP program or by an MCP server
  (`FermixCoding.McpRequest`): a flat object of texts, numbers, yes or no, and choices,
  which is all either protocol allows one. The card's fields give every answer as text, or
  as a list of texts, and `content/2` makes of them what each field takes.
  """
  alias FermixCoding.Wire

  # What one card holds, as the engine takes it (`FermixCore.Coding.Executor.Decision`).
  @fields 12
  @options 24
  @formats %{
    "email" => "an email address",
    "uri" => "a web address",
    "date" => "a date",
    "date-time" => "a date and a time"
  }

  # The numbers, as a card's field names them (`Wire.number/2`).
  @numbers ~w(whole_number number)

  @typedoc "What a field takes, and whether it may not stay empty."
  @type taken :: {:text | :yes_or_no | :several | String.t(), boolean()}

  @doc """
  A form's card: its title and words, its fields, and what each field takes. A field says
  `required` as the program's schema does, and one that takes a number says that it does.
  `:error` is a form no card can show whole.
  """
  @spec card(map()) ::
          {:ok, %{title: String.t(), detail: String.t()}, [map()], %{String.t() => taken()}}
          | :error
  def card(%{"message" => message, "requestedSchema" => %{"properties" => properties} = schema})
      when is_binary(message) and is_map(properties) and map_size(properties) <= @fields do
    required = List.wrap(schema["required"])
    fields = for {id, property} <- Enum.sort(properties), do: field(id, property, id in required)

    if :error in fields or not is_list(schema["required"] || []) do
      :error
    else
      about = [message, words(schema["description"])] |> Enum.filter(& &1) |> Enum.join("\n\n")
      info = %{title: words(schema["title"]) || "The harness has a question", detail: about}
      {views, taken} = Enum.unzip(fields)
      {:ok, info, views, Map.new(taken)}
    end
  end

  def card(_request), do: :error

  defp field(id, %{} = property, required?) do
    with {:ok, takes, notes, options} <- takes(property),
         {:ok, limits} <- limits(property) do
      notes = notes ++ limits ++ default(property["default"])

      view = %{
        "id" => id,
        "label" => label(words(property["title"]) || id, notes, words(property["description"])),
        "options" => options,
        "multiple" => takes == :several,
        "free_text" => options == [],
        "required" => required?
      }

      view = if takes in @numbers, do: Map.put(view, "takes", takes), else: view
      {view, {id, {takes, required?}}}
    end
  end

  defp field(_id, _property, _required?), do: :error

  defp label(name, [], about), do: Enum.join([name | List.wrap(about)], ": ")
  defp label(name, notes, about), do: label("#{name} (#{Enum.join(notes, ", ")})", [], about)

  defp words(text) when is_binary(text) and text != "", do: text
  defp words(_none), do: nil

  defp takes(%{"type" => "string", "oneOf" => options}), do: chosen(:text, titled(options))

  defp takes(%{"type" => "string", "enum" => values, "enumNames" => names})
       when is_list(values) and is_list(names) and length(values) == length(names),
       do: chosen(:text, Enum.zip_with(names, values, &option/2))

  defp takes(%{"type" => "string", "enum" => values}), do: chosen(:text, plain(values))

  defp takes(%{"type" => "string", "format" => format}) when is_binary(format),
    do: {:ok, :text, [Map.get(@formats, format, format)], []}

  defp takes(%{"type" => "string"}), do: {:ok, :text, [], []}
  defp takes(%{"type" => "integer"}), do: {:ok, "whole_number", ["whole number"], []}
  defp takes(%{"type" => "number"}), do: {:ok, "number", ["number"], []}

  defp takes(%{"type" => "boolean"}),
    do: chosen(:yes_or_no, [option("Yes", "true"), option("No", "false")])

  defp takes(%{"type" => "array", "items" => %{"anyOf" => options}}),
    do: chosen(:several, titled(options))

  defp takes(%{"type" => "array", "items" => %{"enum" => values}}),
    do: chosen(:several, plain(values))

  defp takes(_property), do: :error

  defp chosen(takes, options) when length(options) in 1..@options,
    do: if(:error in options, do: :error, else: {:ok, takes, [], options})

  defp chosen(_takes, _options), do: :error

  defp titled(options) when is_list(options) do
    Enum.map(options, fn
      %{"const" => value, "title" => title} -> option(title, value)
      _other -> :error
    end)
  end

  defp titled(_other), do: []

  defp plain(values) when is_list(values), do: Enum.map(values, &option(&1, &1))
  defp plain(_other), do: []

  # An empty one is nothing the owner can choose by.
  defp option(label, value)
       when is_binary(label) and label != "" and is_binary(value) and value != "",
       do: %{"label" => label, "value" => value}

  defp option(_label, _value), do: :error

  # The program holds an answer to its limits. The owner reads them before that.
  defp limits(property) do
    ranges = [
      range(property["minLength"], property["maxLength"], " characters"),
      range(property["minimum"], property["maximum"], ""),
      range(property["minItems"], property["maxItems"], " choices"),
      form(property["pattern"])
    ]

    if :error in ranges, do: :error, else: {:ok, Enum.reject(ranges, &is_nil/1)}
  end

  defp range(nil, nil, _unit), do: nil
  defp range(low, nil, unit) when is_number(low), do: "at least #{low}#{unit}"
  defp range(nil, high, unit) when is_number(high), do: "at most #{high}#{unit}"

  defp range(low, high, unit) when is_number(low) and is_number(high),
    do: "between #{low} and #{high}#{unit}"

  defp range(_low, _high, _unit), do: :error

  defp form(nil), do: nil
  defp form(pattern) when is_binary(pattern), do: "in the form #{pattern}"
  defp form(_other), do: :error

  defp default(nil), do: []
  defp default(true), do: ["default: yes"]
  defp default(false), do: ["default: no"]
  defp default(value) when is_binary(value), do: ["default: #{value}"]
  defp default(value), do: ["default: #{Jason.encode!(value)}"]

  @doc """
  The owner's answers in the types the form asked for. A field that may stay empty, and
  did, is left out. `:error` is an answer to no field, none to one that needs it, or a text
  that is no number where the form takes one.
  """
  @spec content(%{String.t() => taken()}, %{String.t() => String.t() | [String.t()]}) ::
          {:ok, map()} | :error
  def content(taken, answers) when is_map(taken) and is_map(answers) do
    given = Map.reject(answers, fn {id, value} -> empty?(taken[id], value) end)
    read = for {id, value} <- given, do: {id, value(taken[id], value)}
    needed = for {id, {_takes, true}} <- taken, do: id

    if Enum.all?(needed, &is_map_key(given, &1)) and Enum.all?(read, &match?({_, {:ok, _}}, &1)),
      do: {:ok, Map.new(read, fn {id, {:ok, value}} -> {id, value} end)},
      else: :error
  end

  defp empty?({_takes, false}, value), do: value in ["", []]
  defp empty?(_taken, _value), do: false

  defp value({:text, _}, text) when is_binary(text), do: {:ok, text}
  defp value({:yes_or_no, _}, text) when text in ["true", "false"], do: {:ok, text == "true"}
  defp value({:several, _}, values), do: {:ok, List.wrap(values)}

  defp value({number, _}, text) when number in @numbers and is_binary(text),
    do: Wire.number(number, text)

  defp value(_taken, _value), do: :error
end
