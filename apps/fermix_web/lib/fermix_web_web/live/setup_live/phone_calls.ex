defmodule FermixWebWeb.SetupLive.PhoneCalls do
  @moduledoc """
  The browser setup's Phone calls tab (M94 §12), the step after Voice and
  independent of Talk to Fermix: the switch beside where phone calls stand,
  the call in progress with its Stop, the recovery view of an unresolved call
  with the owner's confirmation that it ended, then the settings: the engine
  that calls, its voices, the caller number, the connection's credential and
  the key the chosen engine calls with, its provider's own. It lists no
  finished calls: each call's end is a line in the daemon log, and its report
  is in the chat that asked for it. The page's Restart asks `restart_hold/0`
  first, so it refuses while a call is in progress.

  It calls what the management methods call, in the page's own process, so
  each write is validated and refused exactly as the socket's is:
  `FermixCore.Management.Settings` for the `phone_calls` section (its rows,
  and its write, which applies the switch once it lands),
  `FermixCore.Management.Secrets` for the two credentials, and
  `FermixCore.Management.PhoneCalls` for the status, the stop, the recovery
  view and its confirmation. Every label, sentence and state word is the daemon's; a
  refusal is said in the daemon's words.

  The switch is its own setter, never part of the settings form, as the
  StackChan switch is. The form has no button of its own: the step's footer
  below the page submits it (`form_id/0`). A blank secret field keeps the
  stored value.

  The form follows its engine choice before it is saved, as the Voice tab's
  follows its model (M108 §09): a change of the form keeps what was typed as
  typed (`draft`), and draws the rows the chosen engine would publish, its
  voices and its key, from the daemon (`Settings.PhoneCalls.preview/3`), a
  voice that engine also has kept and one it lacks shown as its default.
  Nothing is written until the form is saved. A save that changes the
  engine writes it first, on its own, as an app chooses an engine and reads
  the section again, so the voice and the key are written against the
  chosen engine's rows; the secrets the form shows are written by their
  rows' own ids.

  While a call is in progress the section reads its state again on a timer
  (`handle_info/2`), the Phone card's way, and stops once no call is.

  Seams, under `config :fermix_web, :phone_calls`: `management` (options for
  `Management.PhoneCalls`, which the section's rows and the secret writes are
  handed too), `settings` (options for the section's write, such as
  `:phone_calls_switch`) and `schedule` (a `(message, ms -> any)` that stands
  for the timer, for a test).
  """

  use FermixWebWeb, :html

  alias FermixCore.Management.PhoneCalls, as: ManagementPhoneCalls
  alias FermixCore.Management.Protocol
  alias FermixCore.Management.Secrets, as: ManagementSecrets
  alias FermixCore.Management.Settings, as: ManagementSettings
  alias FermixCore.Management.Settings.PhoneCalls, as: PhoneCallsSection
  alias FermixCore.Setup.ConfigStore

  @section "phone_calls"
  @switch "phone_calls_enabled"
  @engine "phone_calls_engine"
  @voice "phone_calls_voice"
  @form_id "phone-calls-form"
  # While a call holds the slot the section reads its state again this often,
  # as the Phone card reads a pairing (`SetupLive.Phone`); otherwise it waits.
  @poll_ms 2_000
  @live_states ~w(calling stopping)
  @fields ~w(engine voice caller_number sip_username)

  @doc "The section's state before anything is read."
  @spec initial() :: map()
  def initial,
    do: %{
      rows: [],
      form: [],
      draft: %{},
      status: nil,
      recovery: [],
      unreadable: nil,
      notice: nil,
      refusal: nil,
      poll: nil
    }

  @doc """
  Reads the section's rows, the status and the recovery view, and draws the
  form from them, over what the form holds unsaved.
  """
  @spec load(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def load(socket) do
    opts = management_opts()
    {:ok, %{"rows" => rows}} = ManagementSettings.get(@section, phone_calls: opts)

    socket
    |> update(fn state ->
      %{state | rows: rows, form: form_rows(rows, state.form, state.draft), unreadable: nil}
      |> read(:status, ManagementPhoneCalls.status(opts), & &1)
      |> read(:recovery, ManagementPhoneCalls.recovery(opts), & &1["calls"])
    end)
    |> poll_while_live()
  end

  @doc """
  The section's own timed read (`{:phone_calls_poll, ref}`): read again while
  a call is in progress. A read an earlier poll scheduled is dropped.
  """
  @spec handle_info(term(), Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def handle_info({:phone_calls_poll, ref}, %{assigns: %{phone_calls: %{poll: ref}}} = socket),
    do: socket |> update(&%{&1 | poll: nil}) |> load()

  def handle_info({:phone_calls_poll, _stale}, socket), do: socket

  # One timer at a time, and only on a connected page while the summary says
  # a call is in progress.
  defp poll_while_live(%{assigns: %{phone_calls: %{poll: nil} = state}} = socket) do
    if Phoenix.LiveView.connected?(socket) and live?(state.status) do
      ref = make_ref()
      :ok = schedule({:phone_calls_poll, ref}, @poll_ms)
      update(socket, &%{&1 | poll: ref})
    else
      socket
    end
  end

  defp poll_while_live(socket), do: socket

  defp live?(%{"summary" => %{"state" => state}}), do: state in @live_states
  defp live?(_status), do: false

  defp schedule(message, wait_ms) do
    case Keyword.get(seams(), :schedule) do
      nil -> Process.send_after(self(), message, wait_ms)
      schedule when is_function(schedule, 2) -> schedule.(message, wait_ms)
    end

    :ok
  end

  # A read the daemon refused keeps the section drawn and says why, apart from
  # what the owner's last action answered.
  defp read(state, key, {:ok, view}, pick), do: Map.put(state, key, pick.(view))

  defp read(state, _key, {:error, {:unavailable, _capability, sentence}}, _pick),
    do: Map.put(state, :unreadable, sentence)

  @doc """
  One `phone_calls_*` event. Answers the socket and, for a settings write,
  its result, so the page refreshes its report; every other event answers nil.
  """
  @spec handle_event(String.t(), map(), Phoenix.LiveView.Socket.t()) ::
          {Phoenix.LiveView.Socket.t(), map() | nil}
  def handle_event("phone_calls_switch", %{"enabled" => value}, socket)
      when value in ["true", "false"],
      do: write(socket, %{@switch => value == "true"}, [])

  def handle_event("phone_calls_change", %{"phone_calls" => params}, socket)
      when is_map(params),
      do: {update(socket, &drafted(&1, params)), nil}

  def handle_event("phone_calls_save", %{"phone_calls" => params}, socket) when is_map(params),
    do: write(socket, values(params), secrets(params, socket.assigns.phone_calls.form))

  def handle_event("phone_calls_stop", %{"call_id" => call_id}, socket) when is_binary(call_id) do
    params = %{"call_id" => call_id}

    case ManagementPhoneCalls.route("phone_calls.stop", params, management_opts()) do
      {:ok, %{"sentence" => sentence}} -> {socket |> said(:notice, sentence) |> load(), nil}
      {:error, code, details} -> {socket |> said(:refusal, refusal(code, details)) |> load(), nil}
    end
  end

  # The owner's word, from the recovery view, that their Telnyx portal shows
  # the call ended (`phone_calls.recovery.confirm`).
  def handle_event("phone_calls_confirm", %{"call_id" => call_id}, socket)
      when is_binary(call_id) do
    params = %{"call_id" => call_id}

    case ManagementPhoneCalls.route("phone_calls.recovery.confirm", params, management_opts()) do
      {:ok, %{"sentence" => sentence}} -> {socket |> said(:notice, sentence) |> load(), nil}
      {:error, code, details} -> {socket |> said(:refusal, refusal(code, details)) |> load(), nil}
    end
  end

  @doc """
  Whether the page's Restart may run now: `:ok`, or the sentence that refuses
  it while a phone call is in progress (`Management.PhoneCalls.check_restart/1`).
  """
  @spec restart_hold() :: :ok | {:error, String.t()}
  def restart_hold do
    case ManagementPhoneCalls.check_restart(management_opts()) do
      :ok -> :ok
      {:error, :unavailable, %{"sentence" => sentence}} -> {:error, sentence}
    end
  end

  # What the form holds unsaved, as typed, and the rows it is drawn from.
  defp drafted(state, params) do
    draft = Map.take(params, @fields)
    %{state | draft: draft, form: form_rows(state.rows, state.form, draft)}
  end

  # The saved rows until the form holds a change; then the rows the daemon
  # would publish for the form's engine and voice, each taken only as one of
  # the options the form drew, so a hand-made post draws what was drawn.
  defp form_rows(rows, _form, draft) when draft == %{}, do: rows

  defp form_rows(rows, form, draft) do
    form = if form == [], do: rows, else: form
    engine = offered(draft["engine"], row(form, @engine))
    voice = offered(draft["voice"], row(form, @voice))
    snapshot = PhoneCallsSection.preview(ConfigStore.current_snapshot(), engine, voice)

    {:ok, %{"rows" => drawn}} =
      ManagementSettings.get(@section, snapshot: snapshot, phone_calls: management_opts())

    drawn
  end

  defp offered(value, row) do
    if Enum.any?(row["options"], &(&1["value"] == value)), do: value, else: row["value"]
  end

  defp values(params) do
    for field <- @fields,
        is_binary(params[field]),
        into: %{},
        do: {"phone_calls_" <> field, params[field]}
  end

  # Each secret row the form drew, by its own id, and only one the owner
  # typed into: a blank one keeps the stored value.
  defp secrets(params, form) do
    typed = Map.get(params, "secrets", %{})

    for %{"kind" => "secret", "key" => id} <- form,
        value = typed[id],
        is_binary(value) and String.trim(value) != "",
        do: {id, value}
  end

  # The settings first, then each secret, so a refused secret leaves the
  # settings saved and says which value was not stored. A save keeps nothing
  # unsaved; a refused one keeps what the owner typed.
  defp write(socket, values, secrets) do
    with {:ok, result} <- apply_values(values, socket.assigns.phone_calls.rows),
         :ok <- store_secrets(secrets) do
      {socket
       |> said(:notice, first_side_effect(result))
       |> update(&%{&1 | draft: %{}})
       |> load(), result}
    else
      {:error, sentence} -> {socket |> said(:refusal, sentence) |> load(), nil}
    end
  end

  # A change of engine is written on its own first, so every other value is
  # checked against the rows of the engine it was chosen under.
  defp apply_values(values, rows) do
    {engine, rest} = Map.split(values, [@engine])

    with {:ok, _engine} <- apply_engine(engine, row(rows, @engine)["value"]),
         do: apply_rest(rest)
  end

  defp apply_engine(%{@engine => saved}, saved), do: {:ok, nil}
  defp apply_engine(engine, _saved) when map_size(engine) == 0, do: {:ok, nil}
  defp apply_engine(engine, _saved), do: apply_rest(engine)

  defp apply_rest(values) when map_size(values) == 0, do: {:ok, %{"side_effects" => []}}

  defp apply_rest(values) do
    opts = Keyword.put(settings_opts(), :phone_calls, management_opts())

    case ManagementSettings.apply(@section, values, opts) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:error, write_sentence(reason)}
    end
  end

  defp store_secrets(secrets) do
    Enum.reduce_while(secrets, :ok, fn {id, value}, :ok ->
      case ManagementSecrets.set(id, value, phone_calls: management_opts()) do
        {:ok, _view} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, write_sentence(reason)}}
      end
    end)
  end

  defp write_sentence({:invalid_params, _field, sentence}), do: sentence
  defp write_sentence({:unavailable, _capability, sentence}), do: sentence
  defp write_sentence({:config_unreadable, sentence}), do: sentence
  defp write_sentence({:external_change, _sections}), do: message(:external_change)
  defp write_sentence({:secret_store_failed, _id, _reason}), do: message(:secret_store_failed)

  defp refusal(_code, %{"sentence" => sentence}) when is_binary(sentence), do: sentence
  defp refusal(code, _details), do: message(code)

  defp message(code), do: Map.fetch!(Protocol.error_messages(), code)

  defp first_side_effect(%{"side_effects" => [sentence | _rest]}), do: sentence
  defp first_side_effect(_result), do: nil

  defp said(socket, :notice, sentence),
    do: update(socket, &%{&1 | notice: sentence, refusal: nil})

  defp said(socket, :refusal, sentence),
    do: update(socket, &%{&1 | notice: nil, refusal: sentence})

  defp update(socket, fun), do: Phoenix.Component.update(socket, :phone_calls, fun)

  @doc """
  The options the page hands every setup save (`Setup.Wizard.save_answers/3`):
  where the hold on a credential a phone call in progress reads looks for
  the calls, the same seam the section's own reads use.
  """
  @spec wizard_opts() :: keyword()
  def wizard_opts, do: [phone_calls: management_opts()]

  defp management_opts, do: Keyword.get(seams(), :management, [])
  defp settings_opts, do: Keyword.get(seams(), :settings, [])
  defp seams, do: Application.get_env(:fermix_web, :phone_calls, [])

  # -- drawing -----------------------------------------------------------------------

  @doc "The id of the settings form, which the step's footer submits."
  @spec form_id() :: String.t()
  def form_id, do: @form_id

  attr :phone_calls, :map, required: true

  @doc """
  The tab's page, top to bottom: what phone calls are, where they stand
  beside their switch, what the owner's last action answered, a call in
  progress, each unresolved call, then the settings form.
  """
  def pane(%{phone_calls: %{rows: []}} = assigns), do: ~H""

  def pane(assigns) do
    state = assigns.phone_calls
    switch = row(state.rows, @switch)

    assigns =
      assign(assigns,
        switch: switch,
        on?: switch["value"] == true,
        status: state.status,
        summary: row(state.rows, "phone_calls_status")
      )

    ~H"""
    <div id="phone-calls" class="space-y-5">
      <div class="max-w-3xl">
        <h2 class="text-2xl font-semibold tracking-normal">{@switch["label"]}</h2>
        <p class="mt-2 text-sm leading-6 text-base-content/70">{@switch["footer"]}</p>
      </div>

      <div class="flex items-center justify-between gap-4 rounded-box border border-base-300 bg-base-200/40 px-4 py-3">
        <p id="phone-calls-summary" class="flex flex-wrap items-baseline gap-x-2 text-sm">
          <span class="font-medium">{@summary["value"]}</span>
          <span class="text-base-content/70">{@summary["footer"]}</span>
        </p>
        <form id="phone-calls-switch" phx-submit="phone_calls_switch">
          <input type="hidden" name="enabled" value={to_string(not @on?)} />
          <button type="submit" class={["btn btn-sm", @on? && "btn-primary"]}>
            {if @on?, do: "On", else: "Off"}
          </button>
        </form>
      </div>

      <p :if={@phone_calls.notice} id="phone-calls-notice" class="text-sm">
        {@phone_calls.notice}
      </p>
      <p :if={@phone_calls.refusal} id="phone-calls-refusal" class="text-sm text-warning">
        {@phone_calls.refusal}
      </p>
      <p
        :if={@phone_calls.unreadable}
        id="phone-calls-unreadable"
        class="text-sm text-base-content/70"
      >
        {@phone_calls.unreadable}
      </p>
      <.current_call :if={@status && @status["call"]} call={@status["call"]} />
      <.recovery :for={call <- @phone_calls.recovery} call={call} />
      <.settings_form rows={@phone_calls.form} draft={@phone_calls.draft} />
    </div>
    """
  end

  attr :rows, :list, required: true
  attr :draft, :map, required: true

  # The rows in the daemon's order: the engine, its voices, the number and
  # the username as typed, then every secret row the engine publishes.
  defp settings_form(assigns) do
    assigns =
      assign(assigns,
        engine: row(assigns.rows, @engine),
        voice: row(assigns.rows, @voice),
        number: row(assigns.rows, "phone_calls_caller_number"),
        username: row(assigns.rows, "phone_calls_sip_username"),
        secrets: Enum.filter(assigns.rows, &(&1["kind"] == "secret"))
      )

    ~H"""
    <form
      id={form_id()}
      phx-change="phone_calls_change"
      phx-submit="phone_calls_save"
      class="grid items-start gap-4 @xl:grid-cols-2"
    >
      <.choice_field id="phone-calls-engine" row={@engine} name="phone_calls[engine]" />
      <.choice_field id="phone-calls-voice" row={@voice} name="phone_calls[voice]" />
      <.text_field row={@number} name="phone_calls[caller_number]" typed={@draft["caller_number"]} />
      <.text_field row={@username} name="phone_calls[sip_username]" typed={@draft["sip_username"]} />
      <.secret_field
        :for={row <- @secrets}
        row={row}
        name={"phone_calls[secrets][#{row["key"]}]"}
      />
    </form>
    """
  end

  attr :id, :string, required: true
  attr :row, :map, required: true
  attr :name, :string, required: true

  defp choice_field(assigns) do
    ~H"""
    <label class="form-control w-full">
      <span class="label pb-1 text-sm font-medium">{@row["label"]}</span>
      <select id={@id} name={@name} class="select select-bordered w-full bg-base-100">
        <option
          :for={option <- @row["options"]}
          value={option["value"]}
          selected={option["value"] == @row["value"]}
        >
          {option["label"]}
        </option>
      </select>
      <span :if={@row["footer"]} class="label pt-1 text-xs text-base-content/60">
        {@row["footer"]}
      </span>
    </label>
    """
  end

  attr :row, :map, required: true
  attr :name, :string, required: true
  attr :typed, :string, default: nil

  defp text_field(assigns) do
    ~H"""
    <label class="form-control w-full">
      <span class="label pb-1 text-sm font-medium">{@row["label"]}</span>
      <input
        type="text"
        name={@name}
        value={@typed || @row["value"]}
        placeholder={@row["example"]}
        class="input input-bordered w-full bg-base-100"
      />
      <span :if={@row["footer"]} class="label pt-1 text-xs text-base-content/60">
        {@row["footer"]}
      </span>
    </label>
    """
  end

  attr :row, :map, required: true
  attr :name, :string, required: true

  defp secret_field(assigns) do
    ~H"""
    <label class="form-control w-full">
      <span class="label pb-1 text-sm font-medium">{@row["label"]}</span>
      <input
        type="password"
        name={@name}
        value=""
        placeholder={if @row["present"], do: "stored - leave blank to keep", else: "paste secret"}
        class="input input-bordered w-full bg-base-100 font-mono"
      />
      <span :if={@row["footer"]} class="label pt-1 text-xs text-base-content/60">
        {@row["footer"]}
      </span>
    </label>
    """
  end

  attr :call, :map, required: true

  defp current_call(assigns) do
    ~H"""
    <div id="phone-calls-call" class="rounded-box bg-base-200 p-4 text-sm space-y-2">
      <p class="font-medium">{@call["contact_name"]}</p>
      <p id="phone-calls-call-sentence">{@call["sentence"]}</p>
      <form
        :if={not @call["uncertain"] and @call["state"] != "stopping"}
        id="phone-calls-stop"
        phx-submit="phone_calls_stop"
      >
        <input type="hidden" name="call_id" value={@call["call_id"]} />
        <button type="submit" class="btn btn-sm btn-outline">Stop the call</button>
      </form>
    </div>
    """
  end

  attr :call, :map, required: true

  defp recovery(assigns) do
    ~H"""
    <div
      id={"phone-calls-recovery-#{@call["call_id"]}"}
      class="rounded-box border border-warning/40 p-4 text-sm space-y-2"
    >
      <p class="font-medium">{@call["sentence"]}</p>
      <dl class="grid grid-cols-[auto_1fr] gap-x-3 gap-y-1">
        <dt class="text-base-content/70">Attempted</dt>
        <dd>{at(@call["attempted_at"])}</dd>
        <dt class="text-base-content/70">Called</dt>
        <dd>{@call["contact_name"]} {@call["destination"]}</dd>
        <dt :if={@call["slot_release_at"]} class="text-base-content/70">Slot frees by</dt>
        <dd :if={@call["slot_release_at"]}>{at(@call["slot_release_at"])}</dd>
      </dl>
      <p>{@call["release"]}</p>
      <ul class="list-disc pl-5 space-y-1">
        <li :for={step <- @call["containment"]}>{step}</li>
      </ul>
      <form id={"phone-calls-confirm-#{@call["call_id"]}"} phx-submit="phone_calls_confirm">
        <input type="hidden" name="call_id" value={@call["call_id"]} />
        <button type="submit" class="btn btn-sm btn-outline">The call has ended</button>
      </form>
    </div>
    """
  end

  defp row(rows, key), do: Enum.find(rows, &(&1["key"] == key))

  # A time the daemon publishes, to the minute: how it reads, not what it says.
  defp at(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, at, _offset} -> Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")
      {:error, _reason} -> iso
    end
  end

  defp at(nil), do: nil
end
