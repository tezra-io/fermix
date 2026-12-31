defmodule FermixCoding.Calls do
  @moduledoc """
  What a call did, as the apps fold a run of calls: the `category` they
  count it under, a `summary` in the agent's own words where it gave some
  and otherwise the call's subject, and an MCP call's `server`. A path is
  named relative to the session folder, or by its name alone when it lies
  outside, so no path above the folder leaves the computer. Each driver says
  which of its harness's calls does what, in the words made here, and history
  and the live view both read a call there.
  """
  alias FermixCoding.FileName
  alias FermixCoding.Text

  @max_bytes 160
  @categories ~w(run edit read search web mcp plan subagent other)

  @doc "Every `category` a call is counted under."
  @spec categories() :: [String.t(), ...]
  def categories, do: @categories

  @doc """
  The words for a call of that category with that subject, which is cut to one bounded
  line. `{"mcp", server}` is a tool of a connected server, with the server's name.
  """
  @spec words(String.t() | {String.t(), term()}, term()) :: %{String.t() => String.t()}
  def words({"mcp", server}, subject) do
    case limit(server) do
      nil -> words("mcp", subject)
      name -> Map.put(words("mcp", subject), "server", name)
    end
  end

  def words(category, subject) when category in @categories do
    case limit(subject) do
      nil -> %{"category" => category}
      text -> %{"category" => category, "summary" => text}
    end
  end

  @doc "A path as a call names it (`FermixCoding.FileName.named/2`), nil for anything else."
  @spec named(term(), String.t() | nil) :: String.t() | nil
  def named(path, dir) when is_binary(path) and path != "", do: FileName.named(path, dir)
  def named(_, _), do: nil

  @doc "The first line of a text that has one, nil for anything else."
  @spec first_line(term()) :: String.t() | nil
  def first_line(text) when is_binary(text),
    do: text |> String.trim() |> String.split("\n", parts: 2) |> hd()

  def first_line(_), do: nil

  @doc "Text trimmed and cut to 160 bytes at a whole character; nil when blank or not text."
  @spec limit(term()) :: String.t() | nil
  def limit(text) when is_binary(text) do
    text = String.trim(text)
    if text != "", do: Text.cut(text, @max_bytes)
  end

  def limit(_), do: nil
end
