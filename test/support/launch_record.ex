defmodule FermixTestSupport.LaunchRecord do
  @moduledoc """
  What a stand-in vendor CLI was really started with. An engine that builds the
  right environment can still lose a name on the way to the program (the worker
  replaces the whole environment, and a shim starts the CLI), so a test that
  asks what a CLI was given reads it from the CLI's own process.
  """

  @type launch :: %{args: String.t(), cwd: Path.t(), env: %{String.t() => String.t()}}

  @doc """
  Puts a recorder in the place of the stand-in at `path`: it writes its
  arguments, folder and environment under `dir`, then becomes the stand-in, in
  the same process. The environment is moved into place last, so a launch that
  is listed is recorded whole.
  """
  @spec install!(Path.t(), Path.t()) :: :ok
  def install!(path, dir) when is_binary(path) and is_binary(dir) do
    program = path <> ".recorded"
    File.mkdir_p!(dir)
    File.rename!(path, program)

    File.write!(path, """
    #!/bin/sh
    record="#{dir}/$$"
    printf '%s' "$*" > "$record.args"
    printf '%s' "$PWD" > "$record.cwd"
    /usr/bin/env > "$record.part" && /bin/mv "$record.part" "$record.env"
    exec "#{program}" "$@"
    """)

    File.chmod!(path, 0o700)
  end

  @doc "Every launch recorded under `dir`, in the order of its arguments."
  @spec launches(Path.t()) :: [launch()]
  def launches(dir) when is_binary(dir) do
    for file <- File.ls!(dir), Path.extname(file) == ".env" do
      record = Path.join(dir, Path.rootname(file))

      %{
        args: File.read!(record <> ".args"),
        cwd: File.read!(record <> ".cwd"),
        env: environment(File.read!(record <> ".env"))
      }
    end
    |> Enum.sort_by(& &1.args)
  end

  defp environment(dump) do
    for line <- String.split(dump, "\n", trim: true),
        [name, value] <- [String.split(line, "=", parts: 2)],
        into: %{},
        do: {name, value}
  end
end
