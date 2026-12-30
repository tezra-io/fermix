defmodule Fermix.CLI.TerminalQR do
  @moduledoc """
  Renders a pairing link as a QR code a terminal can print.

  A character cell is about twice as tall as it is wide, so each character
  shows two modules, one above the other, and the code reads square. That and
  the lowest error correction keep a link with a relay and a few addresses
  within 80 columns: a code wider than the terminal wraps, and no phone reads
  it. A screen needs no more correction, since nothing on it is torn or smudged.

  Every line sets its own colours, black on white. In the terminal's own, a
  dark theme would print the code inverted, which not every scanner reads. A
  two-module quiet zone surrounds it so a phone camera can find its edges.
  """

  @quiet_modules 2
  @black_on_white "\e[38;5;16;48;5;231m"
  @reset "\e[0m"

  @doc "The QR code for `uri`, two module rows to a line."
  @spec render(String.t()) :: {:ok, String.t()} | {:error, term()}
  def render(uri) when is_binary(uri) and uri != "" do
    case QRCode.create(uri, :low) do
      {:ok, %{matrix: matrix}} -> {:ok, render_matrix(matrix)}
      {:error, reason} -> {:error, {:qr_generation_failed, reason}}
    end
  end

  defp render_matrix(matrix) do
    pad = List.duplicate(0, @quiet_modules)
    quiet_row = List.duplicate(0, length(matrix) + 2 * @quiet_modules)
    quiet = List.duplicate(quiet_row, @quiet_modules)
    rows = quiet ++ Enum.map(matrix, fn row -> pad ++ row ++ pad end) ++ quiet

    rows
    |> Enum.chunk_every(2, 2, [quiet_row])
    |> Enum.map_join("\n", &render_line/1)
  end

  defp render_line([upper, lower]) do
    cells = Enum.zip_with(upper, lower, &render_cell/2)
    IO.iodata_to_binary([@black_on_white, cells, @reset])
  end

  defp render_cell(1, 1), do: "█"
  defp render_cell(1, _light), do: "▀"
  defp render_cell(_light, 1), do: "▄"
  defp render_cell(_upper, _lower), do: " "
end
