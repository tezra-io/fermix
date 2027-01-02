defmodule FermixCoding.Claude do
  @moduledoc "A bidirectional Claude Code stream for a single new or explicitly resumed session."
  @behaviour FermixCoding.Driver
  import FermixCoding.Claude.SessionTools, only: [message?: 2, offered?: 4]
  alias FermixCoding.Claude.Approvals
  alias FermixCoding.Claude.Items
  alias FermixCoding.Claude.SessionTools
  alias FermixCoding.Claude.Tasks
  alias FermixCoding.Driver
  alias FermixCoding.Wire

  # The Messages API's bounds for one picture: 10 MB once Base64-encoded
  # (7,500,000 bytes encode to exactly 10,000,000) and 8,000 pixels a side.
  # All pictures of one message together stay well under its request bound.
  @image_bytes 7_500_000
  @image_side 8_000
  @images_bytes 20_000_000
  @image_types ~w(image/png image/jpeg image/gif image/webp)
  @follow_ups 8
  @steers Driver.steers()
  # How long a turn waits for a follow-up Claude Code may never start, such
  # as a helper's report when the helper died without one.
  @hold_ms 1_800_000
  @calls ~w(command files tool subagent)

  # The folder a session's init names. The first turn of a process is in the
  # session's own folder. Once a turn has begun there, Claude Code runs each
  # one where the last command's `cd` left it, and the session id alone says
  # whose it is.
  defguardp in_place(s, dir) when dir == s.dir or (s.placed and is_binary(dir))

  # Claude Code's closed set of API error tags (`SDKAssistantMessageError`),
  # each on the failure word that says what the owner can do about it. A tag
  # it adds later is `native_error` until it has a word here.
  @tags %{
    "authentication_failed" => :signed_out,
    "cloud_credential_error" => :authentication_required,
    "oauth_org_not_allowed" => :forbidden,
    "account_on_hold" => :forbidden,
    "billing_error" => :quota,
    "rate_limit" => :rate_limited,
    "overloaded" => :provider_busy,
    "server_error" => :provider_busy,
    "model_not_found" => :model_unavailable,
    "invalid_request" => :native_error,
    "max_output_tokens" => :native_error,
    "unknown" => :native_error
  }

  @doc """
  What Claude takes as a picture: a PNG, JPEG, GIF or WebP of up to `bytes`
  and `side` pixels a side, `total` bytes for every picture of one message,
  and an animation, of which it reads the first frame.
  """
  @spec image_limits() :: map()
  def image_limits,
    do: %{bytes: @image_bytes, side: @image_side, total: @images_bytes, animation: true}

  @impl true
  def items(row, audience, place \\ %{}), do: Items.items(row, audience, place)

  @impl true
  def step(row, dir), do: Items.step(row, dir)

  @impl true
  def inline_picture_bytes, do: @image_bytes

  # The owner's own message, repeated with its pictures (`native/2`), can be
  # too long to read back, and what the owner sent is no gap in the agent's
  # work.
  @impl true
  def oversized(%{pictured: true, prompt: nil} = s), do: {:ok, %{s | pictured: false}, []}
  def oversized(s), do: {:ok, s, [Driver.gap()]}

  # A turn that was over when its CLI left ended as its result says.
  @impl true
  def exited(%{stage: :closing} = s), do: finish(s, "completed", nil)

  def exited(s) do
    {next, told} = begun(s)
    {:ok, next, told}
  end

  @impl true
  def new(%{"cwd" => dir, "session_id" => id} = spec) when is_binary(id) and is_binary(dir) do
    %{
      dir: dir,
      placed: false,
      home: home(spec),
      id: id,
      stage: :cold,
      open: nil,
      turn: Driver.uuid(),
      mode: get_in(spec, ["permissions", "mode"]),
      effective: nil,
      after_plan: spec["modes_after_plan"] || [],
      model: spec["expected_model"],
      pending: %{},
      stopped: false,
      helpers: %{},
      tasks: %{},
      stops: %{},
      agents: %{},
      helper_calls: %{},
      held: 0,
      closing: nil,
      usage: nil,
      failure: nil,
      own_turn: nil,
      prompt: nil,
      name: nil,
      naming: nil,
      reported: nil,
      unopened: false,
      tells: false,
      steers: %{},
      openers: [],
      pictured: false,
      compact: nil,
      restoring: nil,
      tools: nil,
      calls: %{}
    }
  end

  # The owner's home, as the CLI's environment names it, which a card
  # writes as `~`: nil when the spec names none absolute.
  defp home(%{"env" => %{"HOME" => "/" <> _ = home}}), do: home
  defp home(_spec), do: nil

  # What the engine opens a new session with for its name, if anything, goes
  # in with its first message (`named/2`).
  @impl true
  def control(%{stage: :cold} = s, %{"type" => "open", "native_id" => id} = open)
      when is_nil(id) or id == s.id do
    with {:ok, tools} <- SessionTools.offer(open) do
      key = Driver.token()
      next = %{s | stage: :opening, open: key, name: name(open), tools: tools}
      {:ok, next, [request(key, "initialize", SessionTools.opening(tools))]}
    end
  end

  # A retained session takes the next send as a turn of its own. While a
  # turn Claude started on its own as the session opened runs, the owner's
  # message waits for its result (`own_ended/2`).
  def control(%{stage: stage, prompt: nil} = s, %{"type" => "send", "text" => text} = cmd)
      when stage in [:bound, :idle] and is_binary(text) do
    with {:ok, images} <- images(Map.get(cmd, "images", [])) do
      next = %{next_turn(s) | pictured: images != []}
      sent(next, message(next.turn, images ++ [%{"type" => "text", "text" => text}]))
    end
  end

  # Claude Code shortens its session at a command of its own, sent as the owner's
  # message, with what the summary is to keep behind it. The turn is `:asked` until
  # it has what it was asked for (`compressed/2`).
  def control(%{stage: stage, prompt: nil} = s, %{"type" => "compact"} = cmd)
      when stage in [:bound, :idle] do
    with {:ok, command} <- compact(cmd["text"]) do
      next = %{next_turn(s) | pictured: false, compact: :asked}
      sent(next, message(next.turn, [%{"type" => "text", "text" => command}]))
    end
  end

  # The files go back to what they were before a message at a request of Claude Code's
  # own, which the agent hears nothing of (`restored/2`).
  def control(%{stage: stage, prompt: nil} = s, %{"type" => "restore_files", "message" => id})
      when stage in [:bound, :idle] and is_binary(id),
      do: restore(next_turn(s), id)

  # A steer is a message of its own, which Claude Code reads after the step it
  # is on and says so (`heard/4`), several after one step in the order they
  # came. It goes only to a CLI that said when it took the message before it,
  # as no other can be believed to have read one. A turn asked to stop reads
  # nothing more.
  def control(%{stage: stage, tells: true, stopped: false} = s, %{
        "type" => "steer",
        "ref" => ref,
        "text" => text
      })
      when stage in [:running, :held] and is_binary(ref) and is_binary(text) and
             map_size(s.steers) < @steers do
    id = Driver.uuid()
    steer = message(id, [%{"type" => "text", "text" => text}])
    held = %{ref: ref, queued: false, sent: System.unique_integer([:monotonic])}
    {:ok, put_in(s.steers[id], held), [{:write, steer}]}
  end

  # The end of its turn already answered a steer that raced it, or the stop of
  # one step, and a session at rest that says anything is unloaded.
  def control(%{stage: stage} = s, %{"type" => type})
      when stage in [:idle, :done] and type in ~w(steer stop_step),
      do: {:ok, s, []}

  def control(s, %{"type" => "steer", "ref" => ref}) when is_binary(ref),
    do: Driver.rejected(s, "steer", ref)

  # A turn asked to stop takes what it left running with it.
  def control(%{stopped: true} = s, %{"type" => "stop_step", "ref" => ref}) when is_binary(ref),
    do: Driver.rejected(s, "stop_step", ref)

  def control(s, %{"type" => "stop_step", "ref" => ref, "item_id" => step})
      when is_binary(ref) and is_binary(step),
      do: Tasks.stop(s, ref, step)

  # A control that ends the turn first says which steers the agent has, as
  # nothing the CLI says after it may be heard.
  def control(%{stage: :held, held: n} = s, %{"type" => "hold_expired", "held" => n}) do
    {next, told} = begun(s)
    with {:ok, next, ended} <- finish(next, "completed", nil), do: {:ok, next, told ++ ended}
  end

  def control(s, %{"type" => "hold_expired"}), do: {:ok, s, []}

  # A turn that is over has nothing left to stop, and ends as it is.
  def control(%{stage: :closing} = s, %{"type" => "interrupt"}),
    do: finish(s, "completed", nil)

  def control(s, %{"type" => "interrupt"}) do
    {next, told} = begun(s)
    asked = withdrawn(s) ++ [request(Driver.token(), "interrupt")]
    {:ok, %{next | stopped: true, calls: %{}}, told ++ asked}
  end

  def control(%{stage: stage} = s, %{"type" => "answer"} = msg) when stage in [:running, :held],
    do: Approvals.answer(s, msg)

  # Once the turn ends no request waits on an answer.
  def control(%{stage: stage} = s, %{"type" => "answer"}) when stage in [:closing, :done],
    do: Driver.rejected(s, "answer")

  # What the engine found for a call of its own tools, in whatever stage it
  # comes: the call it answers says whether it still waits.
  def control(s, %{"type" => "tool_answer"} = msg), do: SessionTools.answer(s, msg)
  def control(_, _), do: {:error, :invalid_control}

  # The owner's words as Claude Code reads them from its input. The ID names
  # their row in its transcript and what it says of them (`command_lifecycle`).
  defp message(id, content) do
    %{
      "type" => "user",
      "uuid" => id,
      "message" => %{"role" => "user", "content" => content},
      "parent_tool_use_id" => nil,
      "origin" => %{"kind" => "human"}
    }
  end

  defp compact(nil), do: {:ok, "/compact"}
  defp compact(words) when is_binary(words), do: {:ok, String.trim("/compact " <> words)}
  defp compact(_words), do: {:error, :invalid_control}

  # A picture arrives as its media type and its bytes in Base64, read by the
  # worker from the stored copy the engine named (`FermixCoding.Stream`).
  defp images(entries) when is_list(entries) and length(entries) <= 8 do
    if Enum.all?(entries, &image?/1),
      do: {:ok, Enum.map(entries, &image/1)},
      else: {:error, :invalid_control}
  end

  defp images(_), do: {:error, :invalid_control}

  defp image?(%{"media_type" => type, "data" => data}),
    do: type in @image_types and is_binary(data) and data != ""

  defp image?(_), do: false

  defp image(%{"media_type" => type, "data" => data}),
    do: %{
      "type" => "image",
      "source" => %{"type" => "base64", "media_type" => type, "data" => data}
    }

  # What a turn Claude started on its own as the session opened set going,
  # a helper for instance, is the owner's turn's to wait on.
  defp next_turn(%{stage: :idle} = s), do: %{fresh(s) | turn: Driver.uuid()}
  defp next_turn(%{own_turn: nil} = s), do: fresh(s)
  defp next_turn(s), do: s

  defp sent(%{own_turn: :running} = s, user), do: {:ok, %{s | prompt: user}, []}

  defp sent(%{stage: :idle} = s, user),
    do: named(%{s | stage: :sent}, [inbound(Driver.token(), "accept"), {:write, user}])

  defp sent(s, user), do: named(%{s | stage: :sent}, [{:write, user}])

  # Whether Claude Code lets the owner's other Claude Code sessions message
  # this one, as its own setting has it. At rest one would start a turn Fermix
  # has not admitted, so the CLI refuses it and tells its sender, and the turn
  # ends once it does (`refuse/2`). A launch says `accept` (`ClaudeHost.plan/4`),
  # and the answer to a later one is nobody's to wait for.
  defp inbound(key, policy) do
    settings = %{"settings" => %{"crossSessionInbound" => policy}}
    request(key, "apply_flag_settings", settings)
  end

  # A turn Claude started on its own can still write files, so it ends first.
  defp restore(%{own_turn: :running} = s, id), do: {:ok, %{s | prompt: {:files, id}}, []}

  defp restore(s, id) do
    key = Driver.token()
    asked = request(key, "rewind_files", %{"user_message_id" => id, "dry_run" => false})
    began = {:event, %{"type" => "started"}}
    {:ok, %{s | stage: :restoring, restoring: key}, [began, asked]}
  end

  # A name the engine gives (`title`) becomes the session's own. Words to
  # title it from (`title_from`) ask Claude Code to make a title and keep it
  # with the session, which it does unasked only in its own terminal. Each is
  # the control its refusal names (`Wire.rejection/1`) and its request.
  defp name(%{"title" => title}) when is_binary(title),
    do: {"rename", "rename_session", %{"title" => title}}

  defp name(%{"title_from" => words}) when is_binary(words),
    do: {"title", "generate_session_title", %{"description" => words, "persist" => true}}

  defp name(_open), do: nil

  # A new session's name follows its first message, as a session Claude Code
  # holds no message of yet has nothing to keep a name with, and the turn
  # never waits for its answer (`native/2`).
  defp named(%{name: nil} = s, writes), do: {:ok, s, writes}

  defp named(%{name: {control, subtype, fields}} = s, writes) do
    key = Driver.token()
    asked = request(key, subtype, fields)
    {:ok, %{s | name: nil, naming: {key, control}}, writes ++ [asked]}
  end

  defp request(key, subtype, fields \\ %{}),
    do:
      {:write,
       %{
         "type" => "control_request",
         "request_id" => key,
         "request" => Map.put(fields, "subtype", subtype)
       }}

  # The agent can have a steer the end of its turn asked to take back
  # (`withdrawn/1`), which the engine hears of a turn that is over too.
  @impl true
  def native(
        %{stage: :done} = s,
        %{"type" => "command_lifecycle", "command_uuid" => id, "state" => "started"}
      )
      when is_map_key(s.steers, id) do
    {%{ref: ref}, steers} = Map.pop!(s.steers, id)
    Driver.accepted(%{s | steers: steers}, "steer", ref)
  end

  def native(%{stage: :done} = s, _frame), do: {:ok, s, []}

  # Claude Code repeats each message the agent reads (`ClaudeHost.plan/4`), the
  # one way another Claude Code session's reaches this stream: that is read as
  # any message it shows. Every other one Fermix wrote itself, or Claude Code
  # for the agent, and is no news of the turn.
  def native(s, %{"isReplay" => true, "origin" => %{"kind" => "peer"}} = m),
    do: native(s, Map.delete(m, "isReplay"))

  def native(s, %{"isReplay" => true} = m),
    do: {:ok, %{s | pictured: s.pictured and m["uuid"] != s.turn}, []}

  # Whatever follows the steers that opened a turn says that those were all.
  def native(%{openers: [_ | _]} = s, %{"type" => type} = m) when type != "command_lifecycle" do
    {next, told} = begun(s)
    with {:ok, next, actions} <- native(next, m), do: {:ok, next, told ++ actions}
  end

  # The answer to a new session's name, whenever it comes, a session at rest
  # included: the engine hears of a refusal, and the turn runs on either way.
  # A title it could not make is a success that names none, and one it made
  # is never read here: the engine reads a session's title from its transcript.
  def native(%{naming: {key, control}} = s, %{
        "type" => "control_response",
        "response" => %{"request_id" => key} = answer
      }) do
    answered = %{s | naming: nil}

    if answer["subtype"] == "success",
      do: {:ok, answered, []},
      else: Driver.rejected(answered, control)
  end

  # Fermix's own tool server is asked in every stage, before `initialize` is
  # answered and at rest too, and the tools it offers need no card.
  def native(s, %{
        "type" => "control_request",
        "request_id" => id,
        "request" => %{"subtype" => "mcp_message", "server_name" => server, "message" => message}
      })
      when message?(s, server) and is_map(message),
      do: SessionTools.receive_message(s, id, message)

  def native(
        s,
        %{
          "type" => "control_request",
          "request" => %{
            "subtype" => "can_use_tool",
            "tool_name" => tool,
            "mcp_server" => %{"name" => server, "source" => source}
          }
        } = request
      )
      when s.stage != :idle and offered?(s, tool, server, source),
      do: SessionTools.allow(s, request)

  # Whether it stops the one task it was asked to, or in its own words why not.
  def native(s, %{"type" => "control_response", "response" => %{"request_id" => key} = answer})
      when is_map_key(s.stops, key),
      do: Tasks.answered(s, key, answer)

  # Any answer counts: a CLI that does not know the setting says so, and has no
  # message to hold back.
  def native(%{closing: {key, left}} = s, %{
        "type" => "control_response",
        "response" => %{"request_id" => key}
      }),
      do: if(left > 0, do: refuse(s, left - 1), else: rest(s))

  def native(%{stage: :restoring, restoring: key} = s, %{
        "type" => "control_response",
        "response" => %{"request_id" => key} = answer
      }),
      do: restored(%{s | restoring: nil}, answer)

  # A turn Claude starts on its own while the files go back is not Fermix's. It shows
  # nothing, and ends with the process, which does not rest behind it (`quiet?/1`).
  def native(%{stage: :restoring} = s, %{"type" => "system", "subtype" => "init"}),
    do: {:ok, %{s | own_turn: :running}, []}

  def native(%{stage: :restoring} = s, %{"type" => type})
      when type in ~w(assistant user result stream_event),
      do: {:ok, %{s | own_turn: :running}, []}

  # A retained session waits for its next send. A turn it starts on its
  # own is not Fermix's, and the engine unloads it. One that starts as the
  # turn closes says so first (`run_on/2`).
  def native(%{stage: stage}, %{"type" => type})
      when stage in [:closing, :idle] and type in ~w(assistant user result stream_event),
      do: Driver.refused(:unexpected_turn, "#{type} in stage #{stage}")

  def native(s, %{"session_id" => id}) when is_binary(id) and id != s.id,
    do: Driver.refused(:binding_mismatch, "session id differs")

  def native(%{stage: :opening, open: key} = s, %{
        "type" => "control_response",
        "response" => %{
          "subtype" => "success",
          "request_id" => key,
          "response" => info
        }
      })
      when is_map(info),
      do: bind(s, info)

  def native(%{stage: :opening}, %{"type" => "control_response"}),
    do: Driver.refused(:unexpected_turn, "control response other than initialize's success")

  # One that can't open the session as it was told says why, and ends.
  def native(%{stage: :opening} = s, %{"type" => "result", "errors" => [words | _]})
      when is_binary(words),
      do: failed(s, :native_error, words)

  # Claude Code can be at work on a compaction, and done with it, before it says that
  # a turn began. So the first it says of one begins the turn, which its init, if it
  # comes behind, begins again with the model it names.
  def native(%{stage: :sent, compact: :asked} = s, %{"type" => type, "subtype" => word} = m)
      when type == "result" or word in ~w(status compact_boundary) do
    begun = %{s | stage: :running}
    with {:ok, next, actions} <- native(begun, m), do: {:ok, next, [opens(begun) | actions]}
  end

  def native(
        %{stage: stage} = s,
        %{"type" => "system", "subtype" => "init", "session_id" => id, "cwd" => dir} = m
      )
      when (stage == :sent or (stage == :running and not is_nil(s.compact))) and id == s.id and
             in_place(s, dir) do
    case unfit(s, m) do
      nil ->
        begun = %{s | stage: :running, placed: true, reported: m["model"]}
        {next, told} = SessionTools.listed(begun, m)
        {:ok, next, [opens(begun) | told]}

      {code, detail} ->
        Driver.refused(code, detail)
    end
  end

  # Claude Code answers a helper's report, or a steer the turn ended before
  # reading, in a turn of its own on the same session, which is still this
  # Fermix turn. Which of the two opened it, its init does not say.
  def native(
        %{stage: :held} = s,
        %{"type" => "system", "subtype" => "init", "session_id" => id, "cwd" => dir} = m
      )
      when id == s.id and in_place(s, dir) do
    case unfit(s, m) do
      nil -> {:ok, %{s | stage: :running, unopened: true}, []}
      {code, detail} -> Driver.refused(code, detail)
    end
  end

  def native(%{stage: :closing} = s, %{"type" => "system", "subtype" => "init"} = m),
    do: run_on(s, m)

  # A reopened session can start a turn of its own before the owner's
  # message reaches it: Claude Code reporting what it had queued, such as
  # a helper the stop of the last turn took with it. That turn, one at
  # most, is this Fermix turn's, and the owner's message waits for it.
  def native(
        %{stage: stage, own_turn: nil} = s,
        %{"type" => "system", "subtype" => "init", "session_id" => id, "cwd" => dir} = m
      )
      when stage in [:opening, :bound] and id == s.id and dir == s.dir do
    case unfit(s, m) do
      nil -> {:ok, %{s | own_turn: :running, placed: true}, []}
      {code, detail} -> Driver.refused(code, detail)
    end
  end

  def native(
        %{stage: stage, own_turn: own} = s,
        %{"type" => "system", "subtype" => "init", "cwd" => dir}
      )
      when stage in [:opening, :bound] and not is_nil(own) and in_place(s, dir),
      do: Driver.refused(:unexpected_turn, "a second turn of Claude's own in stage #{stage}")

  # A process that opens in another folder opened another session; an init out
  # of turn is not a turn Fermix expects.
  def native(%{stage: stage} = s, %{"type" => "system", "subtype" => "init", "cwd" => dir})
      when in_place(s, dir),
      do: Driver.refused(:unexpected_turn, "init in stage #{stage}")

  def native(%{stage: stage}, %{"type" => "system", "subtype" => "init"}),
    do: Driver.refused(:binding_mismatch, "init for another folder in stage #{stage}")

  def native(%{stage: stage} = s, %{"type" => "control_request"} = request)
      when stage in [:running, :held],
      do: Approvals.receive_request(s, request)

  def native(_, %{"type" => "control_request"}), do: {:error, :unsupported_decision}

  def native(s, %{"type" => "control_cancel_request", "request_id" => id}),
    do: Approvals.resolve(SessionTools.forget(s, {:id, id}), :id, id)

  # Claude Code says when the agent has a message it was sent. A CLI that says
  # it of the message that opened the turn can be steered.
  def native(%{turn: id} = s, %{"type" => "command_lifecycle", "command_uuid" => id}),
    do: {:ok, %{s | tells: true}, []}

  def native(s, %{"type" => "command_lifecycle", "command_uuid" => id} = m)
      when is_map_key(s.steers, id),
      do: heard(s, id, s.steers[id], m["state"])

  def native(%{stage: :closing} = s, %{"type" => "command_lifecycle", "state" => "started"} = m),
    do: run_on(s, m)

  # A helper's own calls and words are its own, read from its transcript
  # on demand, never the main agent's. Its step's result still settles a
  # request of the helper's nobody answered, the one thing of it this turn
  # shows.
  def native(s, %{
        "type" => "user",
        "parent_tool_use_id" => use,
        "message" => %{"content" => items}
      })
      when is_binary(use) and is_list(items) and length(items) <= 256 do
    ids = for %{"type" => "tool_result", "tool_use_id" => id} <- items, do: id
    {next, closed} = steps_ended(s, ids)
    {:ok, %{next | helper_calls: Map.drop(next.helper_calls, ids)}, closed}
  end

  # Each call a helper makes is kept under the call it runs under until its
  # result, so a request it makes names the helper's step (`Approvals`).
  def native(s, %{
        "type" => "assistant",
        "parent_tool_use_id" => use,
        "message" => %{"content" => items}
      })
      when is_binary(use) and is_list(items) and length(items) <= 256,
      do: {:ok, %{s | helper_calls: under(s.helper_calls, items, use)}, []}

  def native(s, %{"parent_tool_use_id" => use}) when is_binary(use), do: {:ok, s, []}

  # Before the owner's message Claude's own words are a turn of its own,
  # which its init opens, or its first message or result when no init came.
  def native(%{stage: stage, own_turn: nil} = s, %{"type" => type} = m)
      when stage in [:opening, :bound] and type in ~w(assistant user result),
      do: native(%{s | own_turn: :running, placed: true}, m)

  def native(%{stage: stage, own_turn: :ended}, %{"type" => type})
      when stage in [:opening, :bound] and type in ~w(assistant user result),
      do: Driver.refused(:unexpected_turn, "#{type} after Claude's own turn in stage #{stage}")

  def native(
        s,
        %{
          "type" => "system",
          "subtype" => "task_started",
          "task_id" => task,
          "task_type" => "local_agent",
          "is_backgrounded" => true,
          "spawn_depth" => 1
        } = m
      )
      when is_binary(task) and map_size(s.helpers) < 64,
      do: Tasks.started(%{s | helpers: Map.put(s.helpers, task, m["tool_use_id"])}, m)

  # Any other task, a background shell for instance, keeps the session busy
  # until Claude Code reports its end.
  def native(s, %{"type" => "system", "subtype" => "task_started", "task_id" => task} = m)
      when is_binary(task),
      do: Tasks.started(s, m)

  # A helper's progress says how many calls it has made: the live view lays
  # it over the helper's item.
  def native(s, %{"type" => "system", "subtype" => "task_progress", "tool_use_id" => id} = m)
      when is_map_key(s.agents, id) do
    calls = get_in(m, ["usage", "tool_uses"])
    fields = %{"item_id" => id, "phase" => "started", "status" => "running"}
    shown = if is_integer(calls) and calls >= 0, do: Map.put(fields, "calls", calls), else: fields
    {:ok, s, [Driver.item("subagent", shown)]}
  end

  def native(s, %{"type" => "system", "subtype" => "task_notification", "task_id" => task} = m) do
    {:ok, ended, told} = Tasks.ended(%{s | helpers: Map.delete(s.helpers, task)}, task)
    use = m["tool_use_id"]

    if is_binary(use) and is_map_key(s.agents, use) do
      calls = get_in(m, ["usage", "tool_uses"])
      items = Items.helper_ended(use, m["status"], calls, DateTime.utc_now())
      {:ok, %{ended | agents: Map.delete(s.agents, use)}, Enum.map(items, &live/1) ++ told}
    else
      {:ok, ended, told}
    end
  end

  def native(s, %{"type" => "system", "subtype" => "api_retry"}),
    do: {:ok, s, [Driver.item("progress", %{"phase" => "retry"})]}

  # It says the whole list again, some seconds after it started and after it shortened a
  # session, whether another or not.
  def native(s, %{"type" => "system", "subtype" => "commands_changed"}),
    do: {:ok, s, [Driver.commands_changed()]}

  # What the turn counted against of the owner's plan, which Claude Code says in every turn.
  def native(s, %{"type" => "rate_limit_event", "rate_limit_info" => note}) when is_map(note),
    do: {:ok, s, Driver.usage_note(note)}

  # Claude ends a turn it was asked to stop with an error result
  # (`error_during_execution`), so the stop asked of it names the outcome.
  # An API error ends it typed by `failure/1`, in Claude Code's own words.
  def native(s, %{"type" => "result", "subtype" => kind, "session_id" => id} = m)
      when id == s.id do
    {code, words} = s.failure || {nil, nil}

    case failure(m) do
      {:decided, status} -> failed(s, status, words || said(m))
      :unchanged -> closed(s, kind, m, {code, words || said(m)})
    end
  end

  def native(s, %{
        "type" => "stream_event",
        "event" => %{"type" => "content_block_start", "content_block" => %{"type" => "thinking"}}
      }),
      do: {:ok, s, [Driver.item("progress", %{"phase" => "thinking"})]}

  # Each message shows as its transcript row shows in history, through the
  # one projection, so the live item is the item history gives.
  def native(s, %{"type" => "assistant", "message" => %{"content" => items}} = m)
      when is_list(items) and length(items) <= 256 do
    shown = items(Items.row(m, DateTime.utc_now()), :desktop, %{dir: s.dir})
    next = %{started(s, shown) | failure: kept(s.failure, m), unopened: false}
    {:ok, next, Enum.map(shown, &live/1)}
  end

  # Another Claude Code session's message, which reaches the agent while it
  # works and never through Fermix. Claude Code answers one that came while it
  # waited in a further turn, as it does an unread steer.
  def native(s, %{"type" => "user", "origin" => %{"kind" => "peer"}} = m) do
    shown = items(Items.row(m, DateTime.utc_now()), :desktop, %{dir: s.dir})
    opens? = shown != [] and is_binary(m["uuid"]) and opening?(s)
    {next, opened} = if opens?, do: turned(s, m["uuid"]), else: {s, []}
    {:ok, next, opened ++ Enum.map(shown, &live/1)}
  end

  # A step's result settles a request of its own nobody answered. A helper's
  # call answers twice: at once with `async_launched` when it runs in the
  # background, or with its end when the agent waited for it.
  def native(s, %{"type" => "user", "message" => %{"content" => items}} = m)
      when is_list(items) and length(items) <= 256 do
    ids = for %{"type" => "tool_result", "tool_use_id" => id} <- items, do: id
    {next, closed} = steps_ended(s, ids)
    shown = items(Items.row(m, DateTime.utc_now()), :desktop, %{dir: s.dir})
    background? = match?(%{"status" => "async_launched"}, m["tool_use_result"])
    answered = if background?, do: next, else: %{next | agents: Map.drop(next.agents, ids)}
    {:ok, answered, closed ++ Enum.map(shown, &live/1)}
  end

  def native(_, %{"type" => type, "message" => %{"content" => items}})
      when type in ["assistant", "user"] and is_list(items),
      do: {:error, :frame_limit}

  def native(s, %{
        "type" => "stream_event",
        "event" => %{"delta" => %{"type" => "text_delta", "text" => text}}
      })
      when is_binary(text) do
    {shown, _cut} = FermixCoding.Items.whole(text)
    {:ok, s, [Driver.item("reply", %{"phase" => "delta", "text" => shown})]}
  end

  def native(s, %{"type" => "system", "subtype" => "compact_boundary"} = m) do
    shown = items(Items.row(m, DateTime.utc_now()), :desktop, %{dir: s.dir})
    {:ok, compressed(s, shown), Enum.map(shown, &live/1)}
  end

  def native(s, %{"type" => _}), do: {:ok, s, []}
  def native(_, _), do: {:error, :invalid_native_frame}

  # How a turn begins, for the engine. History opens one at the message that started
  # it, and none at the command of a compaction: that turn is given no name.
  defp opens(%{compact: nil} = s),
    do: {:event, %{"type" => "started", "native_turn" => s.turn, "model" => s.reported}}

  defp opens(s), do: {:event, %{"type" => "started", "model" => s.reported}}

  # Whether a turn that was to shorten the session has what it was asked for, which is the
  # compaction alone. One that a turn of Claude's own shows before the command reached it
  # is another.
  defp compressed(%{compact: :asked, stage: :running} = s, shown) do
    if Enum.any?(shown, &(&1.kind == "compaction")), do: %{s | compact: :done}, else: s
  end

  defp compressed(s, _shown), do: s

  # Whether the files are as they were before the message. Claude Code calls it a success
  # too where it kept none of them for that message, and says so in its own words. It writes
  # through no link, and only counts the files that are one now.
  defp restored(s, %{"response" => %{"canRewind" => true, "skippedLinks" => links}})
       when is_integer(links) and links > 0,
       do: failed(s, :files_partly_restored, nil)

  defp restored(s, %{"subtype" => "success", "response" => %{"canRewind" => true}}),
    do: if(quiet?(s), do: refuse(s, 1), else: finish(s, "completed", nil))

  defp restored(s, %{"response" => %{"error" => words}}),
    do: failed(s, :files_not_restored, words)

  defp restored(s, answer), do: failed(s, :files_not_restored, answer["error"])

  # What Claude Code says of steer `id`: it holds it until the step it is on
  # ends, the agent has it, or it never will. One it puts back when it is
  # asked to stop is held already.
  defp heard(s, id, %{queued: false, ref: ref} = steer, "queued"),
    do: Driver.queued(put_in(s.steers[id], %{steer | queued: true}), "steer", ref)

  defp heard(s, id, %{ref: ref}, "started") do
    read = %{s | steers: Map.delete(s.steers, id)}

    if opening?(s),
      do: {:ok, %{read | openers: s.openers ++ [{id, ref}]}, []},
      else: Driver.accepted(read, "steer", ref)
  end

  defp heard(s, id, %{ref: ref}, "cancelled"),
    do: Driver.rejected(%{s | steers: Map.delete(s.steers, id)}, "steer", ref)

  defp heard(s, _id, _steer, _state), do: {:ok, s, []}

  # Claude Code runs the steers a turn ended before reading as one turn, and
  # its transcript keeps them in one row under the ID of the last. So that
  # turn has its name, and the engine hears of each steer, once the last is in
  # or the turn is asked to end.
  defp begun(%{openers: []} = s), do: {s, []}

  defp begun(%{openers: openers} = s) do
    {id, _ref} = List.last(openers)
    {next, opened} = turned(%{s | openers: []}, id)
    {next, opened ++ for({_id, ref} <- openers, do: {:event, Wire.acceptance("steer", ref)})}
  end

  # Whether a message read now opens a further turn: Claude Code ran none, or
  # one that has said nothing yet, before or after its init. Read later, it is
  # one more message of the turn that runs.
  defp opening?(s), do: s.stage == :held or s.unopened

  # History opens a turn at each message that started one. The live view, and
  # the engine's record of the session's newest turn, name it the same way,
  # though it is still this Fermix turn.
  defp turned(s, id) do
    event = %{"type" => "started", "native_turn" => id, "model" => s.reported}
    {%{s | turn: id, unopened: false}, [{:event, event}]}
  end

  # Claude Code's answer to `initialize`: its release, and the permission
  # mode it runs in, which is the one Fermix asked for when it asked one.
  defp bind(s, info) do
    reported = info["current_permission_mode"]
    mode = mode(reported)

    cond do
      not is_binary(info["claude_code_version"]) ->
        Driver.refused(:unexpected_turn, "initialize response names no version")

      is_nil(mode) or not (is_nil(s.mode) or mode == s.mode) ->
        Driver.refused(:incompatible, modes(s.mode, reported))

      true ->
        policy = %{"mode" => mode, "bash_sandbox" => info["sandbox_enabled"]}
        event = %{"type" => "bound", "native_id" => s.id, "effective" => policy}
        {:ok, %{s | stage: :bound, mode: mode, effective: policy}, [{:event, event}]}
    end
  end

  # What a turn's init reports that Fermix did not ask for: its permission
  # mode or its model, or nil when it reports both as asked.
  defp unfit(s, m) do
    cond do
      not (is_nil(s.mode) or mode(m["permissionMode"]) == s.mode) ->
        {:incompatible, modes(s.mode, m["permissionMode"])}

      not (is_nil(s.model) or s.model == m["model"]) ->
        {:incompatible, "model #{s.model} asked, #{Driver.named(m["model"])} reported"}

      true ->
        nil
    end
  end

  # Both modes in Fermix's words, a mode it has no word for as reported.
  defp modes(asked, reported),
    do:
      "permission mode #{asked || "any"} asked, #{mode(reported) || Driver.named(reported)} reported"

  # A result with no HTTP status: a success, a stop asked for, the API error
  # the main agent's message tagged, or a failure Claude Code did not type,
  # which is `native_error` in the result's own words.
  defp closed(s, kind, m, {code, words}) do
    cond do
      kind == "success" and m["is_error"] == false ->
        settle(s, m)

      s.stopped or m["stop_reason"] in ["interrupted", "cancelled"] ->
        finish(s, "interrupted", used(m))

      true ->
        failed(s, code || :native_error, words)
    end
  end

  # Claude Code reports a helper started in the background after its call
  # has answered, then answers the report in a turn of its own. The Fermix
  # turn waits for that answer while a helper runs or a report is queued,
  # for at most @follow_ups such turns, unless the owner asked to stop. A
  # steer not read yet is waited for the same way: Claude Code runs it as a
  # turn of its own, and counts it as queued only once it read its input.
  defp settle(%{own_turn: :running} = s, m), do: own_ended(s, m)

  # The session was not shortened: what the owner asked for did not happen, though the
  # result calls itself a success, and it has Claude Code's own words for why.
  defp settle(%{compact: :asked, stopped: true} = s, m), do: finish(s, "interrupted", used(m))

  defp settle(%{compact: :asked} = s, m) do
    {code, words} = s.failure || {:not_compacted, m["result"]}
    failed(s, code, words)
  end

  defp settle(s, m) do
    waiting = awaited?(s, m)

    cond do
      waiting and not s.stopped and s.held < @follow_ups -> hold(s, used(m))
      waiting or not quiet?(s) -> finish(s, "completed", used(m))
      true -> refuse(%{s | calls: %{}, usage: added(s.usage, used(m))}, 1)
    end
  end

  # Another Claude Code session's message that comes while Claude writes its
  # last words is not read in the turn and not counted as queued: it starts a
  # turn of its own right behind the result, and its sender was told it
  # arrived. So the turn stays open until Claude Code has answered twice that
  # it takes no more of them: it answers the first before it starts a turn that
  # waits, and the second after, or with nothing to start.
  defp refuse(s, left) do
    key = Driver.token()
    {:ok, %{s | stage: :closing, closing: {key, left}}, [inbound(key, "refuse")]}
  end

  # The turn that waited is still this Fermix turn, as one that answers a
  # helper's report is, and takes messages while it works. Past the bound it
  # takes none, so none can wait at its end.
  defp run_on(s, m) do
    {:ok, held, expiry} = hold(%{s | closing: nil}, nil)
    taking = if held.held < @follow_ups, do: [inbound(Driver.token(), "accept")], else: []
    with {:ok, next, actions} <- native(held, m), do: {:ok, next, expiry ++ taking ++ actions}
  end

  defp awaited?(s, m),
    do: map_size(s.helpers) > 0 or (m["queued_turn_count"] || 0) > 0 or s.steers != %{}

  # A turn Claude started on its own as the session opened has ended: the
  # owner's message, if it waits, goes in now as the Fermix turn's own. A
  # stop asked meanwhile ends the turn, and so does another turn of Claude's
  # own queued before the owner's message.
  defp own_ended(s, m) do
    queued = m["queued_turn_count"]

    cond do
      is_integer(queued) and queued > 0 ->
        Driver.refused(
          :unexpected_turn,
          "a second turn of Claude's own queued in stage #{s.stage}"
        )

      s.stopped ->
        finish(s, "interrupted", used(m))

      true ->
        ended = %{s | own_turn: :ended, failure: nil, calls: %{}}
        prompt_in(%{ended | usage: added(s.usage, used(m))})
    end
  end

  defp prompt_in(%{prompt: nil} = s), do: {:ok, s, []}
  defp prompt_in(%{prompt: {:files, id}} = s), do: restore(%{s | prompt: nil}, id)
  defp prompt_in(s), do: named(%{s | stage: :sent, prompt: nil}, [{:write, s.prompt}])

  # Nothing of the turn runs on: no task, question, stop, unanswered name or turn of
  # Claude's own.
  # The session can take the next send as it is, so the result says it may
  # stay loaded. A title Claude Code is still making takes a model call of
  # its own that can outlast a short turn and holds up no send, so the
  # session rests while it is made.
  defp quiet?(s),
    do:
      s.tasks == %{} and s.pending == %{} and s.own_turn != :running and not s.stopped and
        not unnamed?(s)

  defp rest(s) do
    done = {:event, %{"type" => "result", "outcome" => "completed", "idle" => true}}
    {:ok, %{s | stage: :idle, closing: nil, stops: %{}}, counts(s.usage) ++ [done]}
  end

  defp fresh(s),
    do: %{
      s
      | pending: %{},
        stopped: false,
        helpers: %{},
        tasks: %{},
        stops: %{},
        agents: %{},
        helper_calls: %{},
        held: 0,
        usage: nil,
        failure: nil,
        unopened: false,
        compact: nil,
        restoring: nil,
        steers: %{},
        openers: []
    }

  defp hold(s, usage) do
    held = s.held + 1
    expiry = {:after, @hold_ms, %{"type" => "hold_expired", "held" => held}}
    {:ok, %{s | stage: :held, held: held, usage: added(s.usage, usage)}, [expiry]}
  end

  defp finish(s, outcome, usage) do
    done = {:event, unnamed(s, %{"type" => "result", "outcome" => outcome})}
    ended = %{s | stage: :done, closing: nil, calls: %{}}
    {:ok, ended, counts(added(s.usage, usage)) ++ [done | withdrawn(s)]}
  end

  defp failed(s, code, words) do
    with {:ok, ended, events} <- Driver.failed(s, code, words),
         do: {:ok, ended, events ++ withdrawn(s)}
  end

  # Claude Code answers the steers it still holds as a turn ends, by a stop
  # too, in a turn of its own, for as long as it lives. So whatever ends the
  # turn takes them back, the oldest first and each once: a stop before it
  # interrupts, any other end behind its result, so that a CLI that reads
  # nothing more cannot cost it. What Claude Code says of each next is what
  # became of it (`heard/4`): the agent never reads it, or got it in the same
  # instant.
  defp withdrawn(%{stopped: true}), do: []

  defp withdrawn(s) do
    for {id, _steer} <- Enum.sort_by(s.steers, fn {_id, steer} -> steer.sent end),
        do: request(Driver.token(), "cancel_async_message", %{"message_uuid" => id})
  end

  # A turn that ends before Claude Code answered the name the engine gave
  # the session says so, for the engine's log: the session is not kept
  # loaded for it.
  defp unnamed(s, result),
    do: if(unnamed?(s), do: Map.put(result, "name", "unanswered"), else: result)

  defp unnamed?(s), do: match?({_key, "rename"}, s.naming)

  # Each result counts its own turn's tokens, and that of a command Claude Code runs itself
  # counts none, whatever the command used: that is not said as nothing.
  defp used(%{"local_command" => name}) when is_binary(name), do: nil
  defp used(m), do: m["usage"]

  defp added(nil, usage), do: usage
  defp added(usage, nil), do: usage

  defp added(earlier, usage) when is_map(earlier) and is_map(usage) do
    sum = fn key -> sum(earlier[key], usage[key]) end
    reasoning = ["output_tokens_details", "reasoning_tokens"]

    %{
      "input_tokens" => sum.("input_tokens"),
      "output_tokens" => sum.("output_tokens"),
      "cache_read_input_tokens" => sum.("cache_read_input_tokens"),
      "output_tokens_details" => %{
        "reasoning_tokens" => sum(get_in(earlier, reasoning), get_in(usage, reasoning))
      }
    }
  end

  defp sum(a, b) when is_integer(a) and is_integer(b), do: a + b
  defp sum(a, nil), do: a
  defp sum(nil, b), do: b
  defp sum(_, _), do: nil

  defp counts(%{"input_tokens" => input, "output_tokens" => output} = usage) do
    counts = %{
      "scope" => "turn",
      "input" => input,
      "output" => output,
      "cached" => usage["cache_read_input_tokens"],
      "reasoning" => get_in(usage, ["output_tokens_details", "reasoning_tokens"])
    }

    [Driver.item("usage", counts)]
  end

  defp counts(_), do: []

  # A helper's call starts a helper the live view follows until its end.
  defp started(s, shown) do
    Enum.reduce(shown, s, fn
      %{kind: "subagent", item_id: id} = item, acc
      when not is_map_key(item, :status) and map_size(acc.agents) < 64 ->
        put_in(acc.agents[id], true)

      _, acc ->
        acc
    end)
  end

  # Past 256 calls a helper made with no result yet, its next call is not
  # kept, and a request for it names that call, which no step shows.
  defp under(calls, items, parent) do
    Enum.reduce(items, calls, fn
      %{"type" => "tool_use", "id" => id}, acc when is_binary(id) and map_size(acc) < 256 ->
        Map.put(acc, id, parent)

      _, acc ->
        acc
    end)
  end

  # A step with its result waits for nothing more: neither a question about
  # it nor a call of Fermix's own tools it made.
  defp steps_ended(s, ids),
    do: Enum.reduce(ids, {SessionTools.forget(s, {:steps, ids}), []}, &helper_step/2)

  defp helper_step(id, {s, closed}) do
    {:ok, next, events} = Approvals.resolve(s, :use_id, id)
    {next, closed ++ events}
  end

  # A call is running from its start until its result names it; anything
  # else a message shows is final as it arrives.
  defp live(%{kind: kind} = item) do
    started? = kind in @calls and not is_map_key(item, :status)
    tags = if started?, do: %{phase: "started", status: "running"}, else: %{phase: "final"}
    Driver.projected(Map.merge(item, tags))
  end

  @doc """
  The one rule that types a Claude API error, for a Code session's turn and
  for a one-shot run alike, from Claude Code's structured signals only and
  never from its words: a result's HTTP status when Fermix has a word for it
  (`Driver.http_error/1`), else the tag of the main agent's latest message
  (`tagged/1`). A status Fermix has no word for (a 404, a 500) says less
  than the tag, so the tag stays. A message with no tag clears the failure;
  a frame that says nothing of one, a helper's own message among them,
  leaves it as it was.
  """
  @spec failure(map()) :: {:decided, atom() | nil} | :unchanged
  def failure(%{"parent_tool_use_id" => use}) when is_binary(use), do: :unchanged

  def failure(%{"type" => "result", "api_error_status" => status}) when is_integer(status) do
    case Driver.http_error(status) do
      :native_error -> :unchanged
      code -> {:decided, code}
    end
  end

  def failure(%{"type" => "assistant", "error" => tag}) when is_binary(tag),
    do: {:decided, tagged(tag)}

  def failure(%{"type" => "assistant"}), do: {:decided, nil}
  def failure(frame) when is_map(frame), do: :unchanged

  @doc "The failure word for one of Claude Code's API error tags."
  @spec tagged(String.t()) :: atom()
  def tagged(tag) when is_binary(tag), do: Map.get(@tags, tag, :native_error)

  @doc """
  What Claude Code said of an API error: the text of its tagged message, or
  an error result's own words. Never its stderr.
  """
  @spec said(map()) :: String.t() | nil
  def said(%{"type" => "assistant", "message" => %{"content" => body}}) when is_list(body) do
    case for(%{"type" => "text", "text" => text} <- body, is_binary(text), do: text) do
      [] -> nil
      texts -> Enum.join(texts, " ")
    end
  end

  def said(%{"type" => "result", "is_error" => true, "result" => text}) when is_binary(text),
    do: text

  def said(frame) when is_map(frame), do: nil

  # The failure the main agent's latest message leaves the turn, and its words.
  defp kept(failure, m) do
    case failure(m) do
      {:decided, nil} -> nil
      {:decided, code} -> {code, said(m)}
      :unchanged -> failure
    end
  end

  @spec mode(term()) :: String.t() | nil
  def mode("default"), do: "manual"
  def mode(value) when value in ["manual", "acceptEdits", "auto", "plan"], do: value
  def mode(_), do: nil
end
