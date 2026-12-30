defmodule Fermix.CLI.TerminalQRTest do
  use ExUnit.Case, async: true

  alias Fermix.CLI.TerminalQR

  @uri "fermix://pair?v=1&port=4031&secret=EXAMPLE"

  test "draws two rows of the code in each line, dark on light whatever the terminal's colours" do
    assert {:ok, qr} = TerminalQR.render(@uri)
    {:ok, %{matrix: matrix}} = QRCode.create(@uri, :low)

    lines = String.split(qr, "\n")
    assert Enum.all?(lines, &String.starts_with?(&1, "\e[38;5;16;48;5;231m"))
    assert Enum.all?(lines, &String.ends_with?(&1, "\e[0m"))

    side = length(matrix) + 4
    drawn = Enum.flat_map(lines, &modules/1)
    assert Enum.all?(drawn, &(length(&1) == side))
    # The code's side is odd, so the last line's lower half is one more light row.
    assert length(drawn) == side + 1

    light = List.duplicate(0, side)
    assert Enum.take(drawn, 2) == [light, light]
    assert Enum.take(drawn, -3) == [light, light, light]

    assert drawn |> Enum.drop(2) |> Enum.drop(-3) |> Enum.map(&Enum.slice(&1, 2..-3//1)) ==
             matrix
  end

  test "a link with a relay and three addresses fits a terminal of 80 columns" do
    addresses = Jason.encode!(["192.0.2.11", "198.51.100.7", "203.0.113.9"])

    uri =
      "fermix://pair?" <>
        URI.encode_query([
          {"v", "2"},
          {"candidates", addresses},
          {"port", "4631"},
          {"tls_fp", String.duplicate("5e", 32)},
          {"gateway_pk", Base.encode64(:crypto.hash(:sha256, "gateway"))},
          {"secret", Base.encode64(:crypto.hash(:sha256, "secret"))},
          {"name", "copperjar"},
          {"profile", "default"},
          {"iroh", String.duplicate("a7", 32)},
          {"relays", "us1.relay.example.test:443"},
          {"relays_rev", "1"}
        ])

    assert {:ok, qr} = TerminalQR.render(uri)
    lines = String.split(qr, "\n")
    assert lines |> hd() |> modules() |> hd() |> length() <= 80
    assert length(lines) <= 40
  end

  test "the same link renders the same code" do
    assert TerminalQR.render(@uri) == TerminalQR.render(@uri)
  end

  test "a link longer than any code can hold is refused, not truncated" do
    assert {:error, {:qr_generation_failed, _reason}} =
             TerminalQR.render(String.duplicate("x", 3_000))
  end

  # One printed line as the two rows of modules it shows.
  defp modules(line) do
    halves =
      line
      |> String.replace(~r/\e\[[0-9;]*m/, "")
      |> String.graphemes()
      |> Enum.map(&Map.fetch!(%{"█" => {1, 1}, "▀" => {1, 0}, "▄" => {0, 1}, " " => {0, 0}}, &1))

    [Enum.map(halves, &elem(&1, 0)), Enum.map(halves, &elem(&1, 1))]
  end
end
