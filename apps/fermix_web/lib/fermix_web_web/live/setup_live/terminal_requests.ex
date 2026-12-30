defmodule FermixWebWeb.SetupLive.TerminalRequests do
  @moduledoc """
  The switch under the setup page's coding pane that turns the requests of a Claude
  Code session in a terminal on and off (M61, D10): one row of the
  `harness_machine` settings section, read and saved through
  `FermixCore.Management.Settings` as an app does it, in the daemon's words. It is
  its own setter, never part of the coding form.

  The row is read each time the pane is opened. The page of a linked computer has no
  such section and shows nothing: the switch is the home's.

  Turning it on can take minutes, so a save runs beside the page (`start_async/3`)
  and waits for all of it. A page that is closed meanwhile leaves the change running.
  The row is read again after a save and says what came of it. A refusal it does not
  say is said beside it.

  Seam: `config :fermix_web, :terminal_requests`, options for the section's read and
  write.
  """

  use FermixWebWeb, :html

  import Phoenix.LiveView, only: [start_async: 3]

  alias FermixCore.Coding.Executor.ClaudeTerminalSwitch
  alias FermixCore.Management.Protocol
  alias FermixCore.Management.Settings
  alias Phoenix.LiveView.Socket

  require Logger

  @section "harness_machine"
  @key "claude_terminal_requests"
  @tab "coding"

  @doc "The switch's state before anything is read."
  @spec initial() :: map()
  def initial, do: %{row: nil, turning: nil, refusal: nil}

  @doc "Reads the row when the coding pane is the one shown."
  @spec on_tab(Socket.t(), String.t()) :: Socket.t()
  def on_tab(%Socket{} = socket, @tab), do: load(socket)
  def on_tab(%Socket{} = socket, _tab), do: socket

  defp load(socket) do
    case Settings.get(@section, seam()) do
      {:ok, %{"rows" => rows}} -> put(socket, :row, Enum.find(rows, &(&1["key"] == @key)))
      {:error, {:unknown_section, _section}} -> put(socket, :row, nil)
    end
  end

  @doc """
  The switch's own event. It changes nothing where the page shows no switch, or while
  a change of this page's runs.
  """
  @spec handle_event(String.t(), map(), Socket.t()) :: Socket.t()
  def handle_event(
        "terminal_requests_switch",
        %{"enabled" => value},
        %{assigns: %{terminal_requests: %{row: %{}, turning: nil}}} = socket
      )
      when value in ["true", "false"] do
    on? = value == "true"
    opts = Keyword.put(seam(), :save_ms, ClaudeTerminalSwitch.turn_ms())

    socket
    |> put(:turning, if(on?, do: :on, else: :off))
    |> put(:refusal, nil)
    |> start_async(:terminal_requests, fn -> Settings.apply(@section, %{@key => on?}, opts) end)
  end

  def handle_event("terminal_requests_switch", _params, socket), do: socket

  @doc "What came of a save."
  @spec handle_async({:ok, term()} | {:exit, term()}, Socket.t()) :: Socket.t()
  def handle_async(result, %Socket{} = socket),
    do: socket |> put(:turning, nil) |> put(:refusal, refusal(result)) |> load()

  defp refusal({:ok, {:ok, _saved}}), do: nil
  defp refusal({:ok, {:error, {:invalid_params, _field, sentence}}}), do: sentence
  defp refusal({:ok, {:error, {:config_unreadable, sentence}}}), do: sentence

  defp refusal({:ok, {:error, {:external_change, _sections}}}),
    do: Map.fetch!(Protocol.error_messages(), :external_change)

  defp refusal({:exit, reason}) do
    Logger.error("setup: the save of the terminal requests stopped: #{inspect(reason)}")
    Map.fetch!(Protocol.error_messages(), :internal_error)
  end

  defp put(socket, key, value),
    do: Phoenix.Component.update(socket, :terminal_requests, &Map.put(&1, key, value))

  defp seam, do: Application.get_env(:fermix_web, :terminal_requests, [])

  attr :terminal_requests, :map, required: true

  @doc "The card, below the coding form."
  def card(%{terminal_requests: %{row: nil}} = assigns), do: ~H""

  def card(assigns) do
    %{row: row, turning: turning, refusal: refusal} = assigns.terminal_requests
    %{"footer" => footer, "info" => info} = row

    assigns =
      assign(assigns,
        row: row,
        on?: row["value"],
        turning: turning,
        # With nothing else to say, the footer is how the info begins.
        said: if(not String.starts_with?(info, footer), do: footer),
        # The row says why itself, but for what kept the switch from being asked.
        refusal: if(refusal && not String.contains?(footer, refusal), do: refusal)
      )

    ~H"""
    <section
      id="terminal-requests"
      class="mt-8 max-w-3xl space-y-2 rounded-box border border-base-300 p-5"
    >
      <div class="flex items-center justify-between gap-4">
        <h3 class="text-sm font-medium">{@row["label"]}</h3>
        <form id="terminal-requests-switch" phx-submit="terminal_requests_switch">
          <input type="hidden" name="enabled" value={to_string(not @on?)} />
          <button
            type="submit"
            disabled={@turning != nil}
            class={["btn btn-sm", @on? && "btn-primary"]}
          >
            {button(@turning, @on?)}
          </button>
        </form>
      </div>
      <p :if={@said} id="terminal-requests-said" class="text-sm">{@said}</p>
      <p :if={@refusal} id="terminal-requests-refusal" class="text-sm text-warning">{@refusal}</p>
      <p class="text-xs text-base-content/60">{@row["info"]}</p>
    </section>
    """
  end

  defp button(:on, _on?), do: "Turning on"
  defp button(:off, _on?), do: "Turning off"
  defp button(nil, true), do: "On"
  defp button(nil, false), do: "Off"
end
