defmodule FermixCoding.FileName do
  @moduledoc """
  How Code names a file, and which files it never shows. A file is named from
  the session's folder, or by its own name alone when it lies outside, so no
  path above the folder leaves the computer. Both read a path as text: the
  file system is never asked.
  """

  @excluded ~w(node_modules _build .git .ssh .env .aws .claude .codex credentials.json id_rsa id_ed25519 auth.json)
  @sensitive ~w(.pem .p12 .pfx .der .key .kdbx .sqlite .db .mobileprovision)

  @doc """
  The name Code gives the file at `path` of the session folder `dir`. A
  relative path is taken as already inside unless it climbs out or starts at
  a home (`~`). An absolute one is read with its `..` resolved.
  """
  @spec named(String.t(), String.t() | nil) :: String.t()
  def named(path, dir) when is_binary(path) and path != "" do
    {_place, name} = located(path, dir)
    name
  end

  @doc """
  Whether Code shows what the file at `path` holds: one inside the session
  folder by its name there, any other by its whole path (`visible?/1`).
  """
  @spec shown?(String.t(), String.t() | nil) :: boolean()
  def shown?(path, dir) when is_binary(path) and path != "" do
    case located(path, dir) do
      {:inside, name} -> visible?(name)
      {:outside, _name} -> path |> whole(dir) |> visible?()
    end
  end

  defp whole("~" <> _ = path, _dir), do: path
  defp whole(path, dir) when is_binary(dir), do: Path.expand(path, dir)
  defp whole(path, _dir), do: path

  defp located(path, dir) do
    cond do
      Path.type(path) != :absolute -> relative(path)
      is_binary(dir) -> under(Path.expand(path), Path.expand(dir))
      true -> {:outside, Path.basename(path)}
    end
  end

  defp under(path, dir) do
    if String.starts_with?(path, String.trim_trailing(dir, "/") <> "/"),
      do: {:inside, Path.relative_to(path, dir)},
      else: {:outside, Path.basename(path)}
  end

  defp relative("~" <> _ = path), do: {:outside, Path.basename(path)}

  defp relative(path) do
    if ".." in Path.split(path), do: {:outside, Path.basename(path)}, else: {:inside, path}
  end

  @doc """
  Whether Code shows what a file or folder of this name holds: neither it nor
  a folder on the way to it has a dot name, a secret's or an excluded one.
  """
  @spec visible?(String.t()) :: boolean()
  def visible?(""), do: false
  def visible?(name) when is_binary(name), do: name |> Path.split() |> Enum.all?(&part?/1)

  defp part?(part) do
    String.valid?(part) and byte_size(part) in 1..255 and not String.starts_with?(part, ".") and
      not Regex.match?(~r/[\x00-\x1F\x7F]/, part) and String.downcase(part) not in @excluded and
      String.downcase(Path.extname(part)) not in @sensitive
  end
end
