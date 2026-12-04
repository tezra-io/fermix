defmodule FermixCore.SkillCuration.AppCard do
  @moduledoc """
  A skill proposal in the Fermix app (M106 §8, D12; MILESTONE_26 §6.6).

  When the owner's inbox is the app, a proposal's message is a row in the
  app's timeline, one line that names the skill (`row_text/1`), and its card
  is the approval card every app draws (`spec/2`, kind `:skill`): a question
  that names the skill, the proposal as the card's detail, Approve and Deny.
  Those are the routes a chat's buttons synthesize, `/skills approve TOKEN`
  and `/skills deny TOKEN` (`Gateway.Commands.Skills`), so a tap in the app is
  the one typed path, answered from the Mac chat or a paired phone by the rule
  for an answer typed in the app (`Delivery.OwnerInbox.answered_in_app/2`).

  As a heal's card is (`Jobs.HealCard`), this card is no message: it is
  offered again from the proposal's record after every hello, an engine
  restart included (`waiting/1`), for as long as the proposal is pending and
  bound to the app. A proposal waits until a later cycle supersedes it, a
  moment its record does not hold, so the card names no deadline of its own:
  each offer lives as long as one cycle (`ttl_s/0`), and the app is told when
  the proposal ends. The command tells it of an answer; the cycle's sweep
  tells it of a proposal it expired (`tell_expired/2`), through the listener
  the channels application registers as `:app_approval_listener`
  (`skill_card_ended(profile, token, outcome)`); core alone tells nobody.

  Seams: `:repo`, `:app_card_listener` (`fn profile, token, outcome -> any
  end`, or `nil` for nobody).
  """

  require Logger

  alias FermixCore.Delivery.OwnerInbox
  alias FermixCore.Memory.Repo
  alias FermixCore.SkillCuration

  @typedoc "A proposal waiting on its card in the app's chat `profile`."
  @type waiting :: %{token: String.t(), summary: String.t(), profile: String.t()}

  @doc """
  The row a proposal's message is in the app's timeline: one line that names
  the skill and what would be done with it ("A skill I could add:
  tide_tables"). Its card carries the proposal, so the row says it once, and
  the row stays when the card is gone, so the timeline keeps what was
  proposed.
  """
  @spec row_text(String.t()) :: String.t()
  def row_text(summary) when is_binary(summary) and summary != "" do
    {header, _rest} = header_and_rest(summary)

    case named(header) do
      {verb, name} -> "A skill I could #{verb}: #{name}"
      :unknown -> header
    end
  end

  @doc """
  The approval spec the app is sent for the proposal `token` whose stored
  summary is `summary`: the card's text is a question that names the skill
  ("Add the skill tide_tables?"), its detail the rest of the proposal, and it
  lives `ttl_s/0` seconds from each offer. An app draws a card's detail as
  plain text, never as Markdown, so one of the owner's quoted messages is
  given without its quote mark.
  """
  @spec spec(String.t(), String.t()) :: map()
  def spec(summary, token)
      when is_binary(summary) and summary != "" and is_binary(token) and token != "" do
    {header, rest} = header_and_rest(summary)
    spec = %{kind: :skill, text: summary, token: token, lines: [question(header)], ttl_s: ttl_s()}

    case rest |> String.split("\n", trim: true) |> Enum.map_join("\n", &unquoted/1) do
      "" -> spec
      detail -> Map.put(spec, :detail, detail)
    end
  end

  defp header_and_rest(summary) do
    case String.split(summary, "\n", parts: 2) do
      [header, rest] -> {header, rest}
      [header] -> {header, ""}
    end
  end

  defp question(header) do
    case named(header) do
      {verb, name} -> "#{String.capitalize(verb)} the skill #{name}?"
      :unknown -> header
    end
  end

  # A summary's first line, as `Delivery.render_summary/1` writes one, read
  # as what would be done and the skill it would be done with. A line of no
  # shape known here is shown as it is.
  defp named("Skill proposal: " <> rest),
    do: {"add", String.replace_suffix(rest, " (new skill)", "")}

  defp named("Skill update proposal: " <> name), do: {"update", name}
  defp named("Skill archive proposal: " <> name), do: {"archive", name}
  defp named(_other), do: :unknown

  defp unquoted("> " <> line), do: line
  defp unquoted(line), do: line

  @doc "How long one offer of a proposal's card lives, in seconds: one cycle."
  @spec ttl_s() :: pos_integer()
  def ttl_s, do: SkillCuration.cycle_days() * 86_400

  @doc """
  Every pending proposal bound to the Fermix app, oldest first, each with the
  app's chat it waits in (`profile`). A proposal no card can be made of
  (`spec/2`: an empty summary or token) is left out and logged by its token,
  so it costs only its own card. Never raises: a store that is not running
  or does not answer is `{:error, reason}`. `opts`: `:repo`.
  """
  @spec waiting(keyword()) :: {:ok, [waiting()]} | {:error, term()}
  def waiting(opts \\ []) when is_list(opts) do
    with {:ok, rows} <-
           read(&Repo.list_skill_curation_proposals(%{statuses: ["pending"]}, &1), opts) do
      {:ok,
       rows
       |> Enum.sort_by(&{DateTime.to_unix(&1.created_at, :microsecond), &1.id})
       |> Enum.flat_map(&in_app/1)}
    end
  end

  # Bound to the app: the origin an answer typed in the app carries, by the
  # one rule that says so.
  defp in_app(%{origin_channel: channel, origin_chat_id: chat_id} = row)
       when is_binary(channel) and is_binary(chat_id) and chat_id != "" do
    case OwnerInbox.answered_in_app(channel, chat_id) do
      {:ok, app} -> carded(row, app.chat_id)
      :error -> []
    end
  end

  defp in_app(_unsent), do: []

  # What `spec/2` takes, or nothing: the card is read in a phone session's or
  # a Mac connection's own process at every hello, so one proposal no card
  # can be made of is logged and left out rather than raised on.
  defp carded(%{token: token, summary: summary}, profile)
       when is_binary(token) and token != "" and is_binary(summary) and summary != "",
       do: [%{token: token, summary: summary, profile: profile}]

  defp carded(row, _profile) do
    Logger.error(
      "Skill proposal #{row.token}: no card can be made of it (its summary or token is " <>
        "empty), so the app is not offered it"
    )

    []
  end

  @doc """
  Tells the app of each card in `waiting` (read before a sweep) whose
  proposal that sweep expired. Never raises, and never fails its caller: what
  could not be read or told is logged, and an app offered its cards again
  after its next hello no longer sees that one. `opts`: `:repo`,
  `:app_card_listener`.
  """
  @spec tell_expired([waiting()], keyword()) :: :ok
  def tell_expired(waiting, opts \\ []) when is_list(waiting) and is_list(opts) do
    case listener(opts) do
      nil -> :ok
      listener -> Enum.each(waiting, &tell_if_expired(&1, listener, opts))
    end
  end

  defp tell_if_expired(%{token: token, profile: profile}, listener, opts) do
    case read(&Repo.get_skill_curation_proposal(token, &1), opts) do
      {:ok, %{status: "expired"}} -> tell(listener, profile, token)
      {:ok, _still_waiting_or_answered} -> :ok
      {:error, reason} -> log_untold(token, reason)
    end
  end

  defp tell(listener, profile, token) do
    listener.(profile, token, :expired)
    :ok
  catch
    kind, reason -> log_untold(token, Exception.format_banner(kind, reason))
  end

  defp log_untold(token, reason) do
    Logger.error(
      "Skill proposal #{token}: the app was not told its card ended (expired): " <>
        if(is_binary(reason), do: reason, else: inspect(reason))
    )
  end

  # The listener a caller names (`nil` for nobody), else the one the channels
  # application registers; nil while it does not run (a tree-less CLI, core
  # alone), when no app is there to tell.
  defp listener(opts) do
    case Keyword.fetch(opts, :app_card_listener) do
      {:ok, listener} -> listener
      :error -> registered_listener()
    end
  end

  defp registered_listener do
    case Application.get_env(:fermix_core, :app_approval_listener) do
      nil -> nil
      module when is_atom(module) -> &module.skill_card_ended/3
    end
  end

  # A store that is not running (an engine that opens no database) or that
  # does not answer is an error to say, never an exit in the caller.
  defp read(request, opts) do
    repo = Keyword.get(opts, :repo, Repo)

    if GenServer.whereis(repo),
      do: request.(server: repo),
      else: {:error, :repo_not_running}
  catch
    :exit, reason -> {:error, {:repo_exit, reason}}
  end
end
