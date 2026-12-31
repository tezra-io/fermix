defmodule FermixTestSupport.FakeStt do
  @moduledoc """
  The stand-in `fermix-stt` sidecar
  (`apps/fermix_core/test/fermix_core/transcription/fake_stt_sidecar.pl`) and
  the pack folders it is started with.

  The daemon starts the sidecar with an empty environment and nothing but
  `--pack <dir>`, so everything a test chooses about the stand-in is a file in
  that folder: `pack!/1` writes them. A pack folder is named for its pack
  (`:name`, default `"en-ru-uk"`) inside a SafeRm temp folder of its own, which
  the test removes with `remove!/1`, normally from `on_exit`.

    * `:mode` — the stand-in's behaviour, as its header lists them;
    * `:proto` — the `protocol_version` its hello declares;
    * `:segments` — `segment` events (maps) sent, in order, when the stream
      ends, each given the stream's `id`, and `"join" => false` unless it says.
  """

  @binary Path.expand(
            "../../apps/fermix_core/test/fermix_core/transcription/fake_stt_sidecar.pl",
            __DIR__
          )

  @doc "The stand-in's absolute path."
  @spec binary() :: Path.t()
  def binary, do: @binary

  @doc "A new pack folder holding what `opts` chooses."
  @spec pack!(keyword()) :: Path.t()
  def pack!(opts \\ []) when is_list(opts) do
    dir =
      Path.join(
        FermixTestSupport.SafeRm.make_tmp_dir!("fake-stt"),
        Keyword.get(opts, :name, "en-ru-uk")
      )

    File.mkdir!(dir)
    write(dir, "mode", Keyword.get(opts, :mode))
    write(dir, "proto", opts |> Keyword.get(:proto) |> integer())
    write(dir, "segments", opts |> Keyword.get(:segments) |> segments())
    dir
  end

  @doc "Removes a pack folder `pack!/1` made, and the temp folder it is in."
  @spec remove!(Path.t()) :: :ok
  def remove!(pack) when is_binary(pack) do
    FermixTestSupport.SafeRm.rm_rf!(Path.dirname(pack))
    :ok
  end

  defp write(_dir, _name, nil), do: :ok
  defp write(dir, name, content), do: File.write!(Path.join(dir, name), content)

  defp integer(nil), do: nil
  defp integer(value) when is_integer(value), do: Integer.to_string(value)

  defp segments(nil), do: nil

  defp segments(list) when is_list(list) do
    Enum.map_join(list, "", fn segment ->
      %{"join" => false}
      |> Map.merge(segment)
      |> Map.merge(%{"event" => "segment", "id" => "s1"})
      |> Jason.encode!()
      |> Kernel.<>("\n")
    end)
  end
end
