defmodule FermixCore.PhoneCalls.SecretScrub do
  @moduledoc """
  The scrub every word a voice vendor says passes through before it reaches
  a phone call's worker: whatever an engine's transport hands on (a vendor
  error's message, a close reason, an event of a type it does not know, a
  transport reason) is free of the call's secrets, its API key and the trunk
  password.

  A secret can appear inside a message in more forms than the one it was
  stored in, so each secret is looked for in every form it can take there
  (`forms/1`): as stored, trimmed, as `inspect/1` prints it, as JSON escapes
  it, percent-encoded and in base64 at any offset. `text/2` replaces each
  form in a string and `term/2` walks any term, applying a string rule to
  every string inside it. `scrubber/1` is the two together over a call's
  secrets, as one function.

  This module holds what no vendor owns. A rule of one vendor's (OpenAI
  quoting a refused key back masked, `OpenAILive.scrubber/1`) is that
  engine's, layered over `text/2` through `term/2`.
  """

  @redacted "[REDACTED]"
  # How deep `term/2` reads a term: a vendor event nests a few levels.
  # Reached: the part below is replaced whole, never passed on unread.
  @depth 32
  # A base64 run shorter than this could be anything, so it is not a form.
  @min_base64_form 8

  @doc "What stands in for a secret, and for a part nested too deep to read."
  @spec redacted() :: String.t()
  def redacted, do: @redacted

  @doc """
  The scrub of a call's `secrets` as a function: it answers its term with
  every string inside it, map keys included, scrubbed of every form of each
  secret (`forms/1`, `text/2`), its structure kept (`term/2`). The function
  closes over the forms, so whoever holds it (a call's connection, for the
  life of the call) holds no credential it could print.
  """
  @spec scrubber([String.t()]) :: (term() -> term())
  def scrubber(secrets) when is_list(secrets) do
    forms = forms(secrets)
    fn value -> term(value, &text(&1, forms)) end
  end

  @doc """
  Every form `secrets` can take inside a message: each as stored and
  trimmed, and each of those as `inspect/1` prints it, as JSON escapes it
  (plainly, with non-ASCII as `\\uXXXX`, with `/`, `<`, `>` and `&` escaped
  too), percent-encoded (as a query string and as a path write it, escapes
  in either case) and in base64 (both alphabets, at each offset it can start
  at inside a longer encoding, such as a basic-auth `user:password`). Longest
  first, so no form is left half replaced. Anything in `secrets` that is not
  a non-empty string is skipped.
  """
  @spec forms([term()]) :: [String.t()]
  def forms(secrets) when is_list(secrets) do
    secrets
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.flat_map(&[&1, String.trim(&1)])
    |> Enum.flat_map(&([&1, inspected(&1)] ++ json_escaped(&1) ++ encoded(&1)))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.sort_by(&byte_size/1, :desc)
  end

  @doc "`text` with each of `forms` (`forms/1`) replaced by `#{@redacted}`."
  @spec text(String.t(), [String.t()]) :: String.t()
  def text(text, forms) when is_binary(text) and is_list(forms),
    do: Enum.reduce(forms, text, &String.replace(&2, &1, @redacted))

  @doc """
  `value` with `rule` applied to every string inside it, map keys and a
  struct's fields included. A charlist, the shape Erlang's transport reasons
  take, is read as text and stays a charlist. Structure is kept, an improper
  list included, and no term makes it raise; a part nested deeper than
  #{@depth} levels is replaced whole by `#{@redacted}`.
  """
  @spec term(term(), (String.t() -> String.t())) :: term()
  def term(value, rule) when is_function(rule, 1), do: walk(value, rule, @depth)

  defp walk(_value, _rule, 0), do: @redacted
  defp walk(text, rule, _depth) when is_binary(text), do: rule.(text)

  defp walk(list, rule, depth) when is_list(list) do
    if :io_lib.printable_unicode_list(list),
      do: list |> List.to_string() |> rule.() |> String.to_charlist(),
      else: walk_list(list, rule, depth - 1)
  end

  defp walk(tuple, rule, depth) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> walk(rule, depth) |> List.to_tuple()

  defp walk(%{__struct__: _module} = struct, rule, depth),
    do: :maps.map(fn _field, value -> walk(value, rule, depth - 1) end, struct)

  defp walk(%{} = map, rule, depth),
    do:
      Map.new(map, fn {key, value} ->
        {walk(key, rule, depth - 1), walk(value, rule, depth - 1)}
      end)

  defp walk(other, _rule, _depth), do: other

  # Element by element, so an improper list's tail is read like any term.
  defp walk_list([head | tail], rule, depth),
    do: [walk(head, rule, depth) | walk_list(tail, rule, depth)]

  defp walk_list([], _rule, _depth), do: []
  defp walk_list(tail, rule, depth), do: walk(tail, rule, depth)

  defp encoded(form), do: percent_encoded(form) ++ base64_forms(form)

  # As a query string or a path writes it, its escapes in either case.
  defp percent_encoded(form) do
    [URI.encode_www_form(form), URI.encode(form, &URI.char_unreserved?/1)]
    |> Enum.flat_map(
      &[&1, Regex.replace(~r/%[0-9A-F]{2}/, &1, fn escape -> String.downcase(escape) end)]
    )
  end

  # The base64 characters `form` alone decides wherever it sits in a longer
  # encoding (a basic-auth `user:password`, say): for each of the three
  # offsets it can start at within a 3-byte group, the whole groups it fills,
  # in both alphabets.
  defp base64_forms(form) do
    for offset <- 0..2,
        alphabet <- [:standard, :url],
        run = aligned_base64(form, offset, alphabet),
        byte_size(run) >= @min_base64_form,
        do: run
  end

  defp aligned_base64(form, offset, alphabet) do
    padded = :binary.copy(<<0>>, offset) <> form
    whole = div(byte_size(padded), 3) * 4
    skip = if offset == 0, do: 0, else: 4
    encoded = base64(padded, alphabet)
    if whole > skip, do: binary_part(encoded, skip, whole - skip), else: ""
  end

  defp base64(bytes, :standard), do: Base.encode64(bytes)
  defp base64(bytes, :url), do: Base.url_encode64(bytes)

  defp inspected(form), do: form |> inspect() |> String.slice(1..-2//1)

  # As a JSON encoder writes it inside a string: plainly, with every
  # non-ASCII character as `\uXXXX`, and with `/`, `<`, `>` and `&` escaped too.
  defp json_escaped(form) do
    for escape <- [:json, :unicode_safe, :html_safe],
        {:ok, encoded} <- [Jason.encode(form, escape: escape)],
        do: String.slice(encoded, 1..-2//1)
  end
end
