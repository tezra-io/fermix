defmodule FermixChannels.Bench.AdapterRunner do
  @moduledoc false

  require Logger

  alias FermixChannels.Bench.Runner
  alias FermixChannels.Bench.Teardown
  alias FermixChannels.Bench.Turn
  alias FermixChannels.Channels.Discord
  alias FermixChannels.Channels.IMessage
  alias FermixChannels.Channels.Signal
  alias FermixChannels.Channels.Slack
  alias FermixChannels.Channels.Telegram
  alias FermixChannels.Channels.WhatsApp
  alias FermixChannels.CLI
  alias FermixChannels.Gateway.Idempotency
  alias FermixChannels.Gateway.Queue
  alias FermixCore.Agents.MainAgent
  alias FermixCore.Bench.MockProvider
  alias FermixCore.Bench.Recorder
  alias FermixCore.Capabilities.Capability
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Memory.ConversationStore

  @http_stub :fermix_bench_http
  @agent_adapter_opts [bench_script: :text, model: "bench-mock"]
  @adapter_samples 200
  @media_samples 50
  @e2e_samples 200
  # CLI has no channel-owned media transport, so there is no cli_send_media scenario.
  @scenario_specs %{
    "telegram_parse_inbound" => %{channel: :telegram, kind: :parse, samples: @adapter_samples},
    "telegram_send_short_text" => %{
      channel: :telegram,
      kind: :send_short_text,
      samples: @adapter_samples
    },
    "telegram_send_long_text_split" => %{
      channel: :telegram,
      kind: :send_long_text_split,
      samples: @adapter_samples
    },
    "telegram_send_media" => %{channel: :telegram, kind: :send_media, samples: @media_samples},
    "telegram_e2e_text" => %{channel: :telegram, kind: :e2e, samples: @e2e_samples},
    "discord_parse_inbound" => %{channel: :discord, kind: :parse, samples: @adapter_samples},
    "discord_send_short_text" => %{
      channel: :discord,
      kind: :send_short_text,
      samples: @adapter_samples
    },
    "discord_send_media" => %{channel: :discord, kind: :send_media, samples: @media_samples},
    "discord_e2e_text" => %{channel: :discord, kind: :e2e, samples: @e2e_samples},
    "slack_parse_inbound" => %{channel: :slack, kind: :parse, samples: @adapter_samples},
    "slack_send_short_text" => %{
      channel: :slack,
      kind: :send_short_text,
      samples: @adapter_samples
    },
    "slack_send_media" => %{channel: :slack, kind: :send_media, samples: @media_samples},
    "slack_e2e_text" => %{channel: :slack, kind: :e2e, samples: @e2e_samples},
    "whatsapp_parse_inbound" => %{channel: :whatsapp, kind: :parse, samples: @adapter_samples},
    "whatsapp_send_short_text" => %{
      channel: :whatsapp,
      kind: :send_short_text,
      samples: @adapter_samples
    },
    "whatsapp_send_media" => %{channel: :whatsapp, kind: :send_media, samples: @media_samples},
    "whatsapp_e2e_text" => %{channel: :whatsapp, kind: :e2e, samples: @e2e_samples},
    "signal_parse_inbound" => %{channel: :signal, kind: :parse, samples: @adapter_samples},
    "signal_send_short_text" => %{
      channel: :signal,
      kind: :send_short_text,
      samples: @adapter_samples
    },
    "signal_send_media" => %{channel: :signal, kind: :send_media, samples: @media_samples},
    "signal_e2e_text" => %{channel: :signal, kind: :e2e, samples: @e2e_samples},
    "imessage_parse_inbound" => %{channel: :imessage, kind: :parse, samples: @adapter_samples},
    "imessage_send_short_text" => %{
      channel: :imessage,
      kind: :send_short_text,
      samples: @adapter_samples
    },
    "imessage_send_long_text_split" => %{
      channel: :imessage,
      kind: :send_long_text_split,
      samples: @adapter_samples
    },
    "imessage_send_media" => %{channel: :imessage, kind: :send_media, samples: @media_samples},
    "imessage_e2e_text" => %{channel: :imessage, kind: :e2e, samples: @e2e_samples},
    "cli_parse_inbound" => %{channel: :cli, kind: :parse, samples: @adapter_samples},
    "cli_send_short_text" => %{channel: :cli, kind: :send_short_text, samples: @adapter_samples},
    "cli_e2e_text" => %{channel: :cli, kind: :e2e, samples: @e2e_samples},
    "webhook_ingress_idempotency" => %{
      channel: :slack,
      kind: :webhook_idempotency,
      samples: @adapter_samples
    }
  }

  defmodule SignalClient do
    @moduledoc false

    def send_message(_account, _recipient, _text, _opts), do: :ok
    def send_attachment(_account, _recipient, _caption, _path, _opts), do: :ok
  end

  # The Fermix Messages helper for the bench: every send is recorded, and the
  # server it is addressed by is the home whose outbox the adapter stages into.
  defmodule IMessageHelper do
    @moduledoc false
    @behaviour FermixChannels.Channels.IMessage.Helper

    @impl true
    def call(_home, method, _params, _timeout, _turn) when method in ["send.text", "send.file"] do
      rowid = System.unique_integer([:positive])
      {:ok, %{"disposition" => "recorded", "guid" => "bench-#{rowid}", "rowid" => rowid}}
    end

    @impl true
    def attach(_home, _pid),
      do: {:error, {:helper_unavailable, "the bench helper has no subscription", %{}}}

    @impl true
    def home(home), do: {:ok, home}
  end

  @imessage_policy %{
    posture: :dedicated_account,
    owner: "+15551234567",
    handles: ["+15551234567"]
  }

  @spec list_scenarios() :: [String.t()]
  def list_scenarios do
    @scenario_specs |> Map.keys() |> Enum.sort()
  end

  @spec scenario?(String.t()) :: boolean()
  def scenario?(name) when is_binary(name), do: Map.has_key?(@scenario_specs, name)

  @doc """
  Runs channel scenario `name` and returns its report. `opts` are the
  runner's (`clock:` and `tmp_dir:` resolved), `recorder_opts` what its
  recorder records; the scenario adds how its stages split (`splits/1`).
  """
  @spec run!(String.t(), keyword(), keyword()) :: map()
  def run!(name, opts, recorder_opts)
      when is_binary(name) and is_list(opts) and is_list(recorder_opts) do
    spec = Map.fetch!(@scenario_specs, name)
    samples = Keyword.get(opts, :samples) || Map.fetch!(spec, :samples)
    warmup = Keyword.get(opts, :warmup, 20)
    before_snapshot = runtime_snapshot()

    recorder_opts = Keyword.put(recorder_opts, :splits, splits(spec))

    result =
      with_env(name, spec, opts, fn env ->
        run_samples(spec, env, samples, warmup, recorder_opts)
      end)

    %{
      messages_dispatched: samples,
      messages_processed: result.processed,
      wall_time_us: result.window_us,
      throughput_messages_per_second: throughput(result.processed, result.window_us),
      setup: result.setup,
      shape: shape(spec),
      stages: result.stages,
      provider_adapters: result.provider_adapters,
      memory: memory_delta(before_snapshot, runtime_snapshot())
    }
  end

  # The samples each stage records per sample of a scenario: what its report
  # is validated against. The counts are the channels' own: Telegram and
  # iMessage render their text, an iMessage media send stages its caption as a
  # message of its own, and `long_markdown/1` splits into ten Telegram messages
  # and five iMessage ones. A channel message is recorded by its direction and,
  # where a sample sends more than one, by which send of the sample it is
  # (`splits/1`). An end-to-end turn is a shared text turn
  # (`Runner.turn_shape/1`) between the channel's parse and its send, and
  # records the one clock it can read: its reply's.
  defp shape(%{kind: :parse}), do: %{"channel_parse" => 1, "channel_message.inbound" => 1}

  defp shape(%{kind: :send_short_text, channel: channel}),
    do: rendered(channel, %{"channel_message.outbound" => 1})

  defp shape(%{kind: :send_long_text_split} = spec),
    do: rendered(spec.channel, sends(split_parts(spec)))

  defp shape(%{kind: :send_media, channel: :imessage}),
    do: Map.merge(sends(2), %{"channel_render" => 1, "outbound_media_claim" => 1})

  defp shape(%{kind: :send_media}),
    do: %{"channel_message.outbound" => 1, "outbound_media_claim" => 1}

  defp shape(%{kind: :e2e, channel: channel}) do
    :text
    |> Runner.turn_shape()
    |> Map.merge(%{
      "channel_parse" => 1,
      "channel_message.inbound" => 1,
      "channel_message.outbound" => 1,
      "receipt_to_reply" => 1
    })
    |> then(&rendered(channel, &1))
  end

  defp shape(%{kind: :webhook_idempotency}), do: %{"idempotency_check" => 1}

  defp sends(count), do: Map.new(1..count//1, &{"channel_message.outbound.#{&1}", 1})

  defp split_parts(%{channel: :telegram}), do: 10
  defp split_parts(%{channel: :imessage}), do: 5

  defp rendered(channel, shape) when channel in [:telegram, :imessage],
    do: Map.put(shape, "channel_render", 1)

  defp rendered(_channel, shape), do: shape

  @by_direction [{:by, :direction}]

  # A sample's sends run one after another in the benchmark's own process.
  defp splits(%{kind: :webhook_idempotency}), do: %{}

  defp splits(%{kind: :send_long_text_split} = spec),
    do: %{"channel_message" => @by_direction ++ [{:nth, split_parts(spec), :process}]}

  defp splits(%{kind: :send_media, channel: :imessage}),
    do: %{"channel_message" => @by_direction ++ [{:nth, 2, :process}]}

  defp splits(%{kind: :e2e}),
    do: Map.put(Runner.turn_splits(:text), "channel_message", @by_direction)

  defp splits(_spec), do: %{"channel_message" => @by_direction}

  # The warmup takes indexes 1..warmup and the measured samples the ones after
  # it, so no index repeats within a pass (`Runner` numbers its samples the
  # same way). A sample's identity is minted from its index and the pass's
  # `run_id` (`sample_id/2`). The window, read on the runner's clock, holds the
  # measured samples and nothing else.
  defp run_samples(spec, env, samples, warmup, recorder_opts) do
    Enum.each(1..warmup//1, &run_sample!(spec, env, &1))

    {:ok, recorder} = Recorder.start(recorder_opts)

    try do
      started = env.clock.()

      processed =
        Enum.reduce((warmup + 1)..(warmup + samples)//1, 0, fn index, count ->
          record_clocks(recorder, run_sample!(spec, env, index))
          count + 1
        end)

      %{
        processed: processed,
        window_us: env.clock.() - started,
        stages: Recorder.summaries(recorder),
        provider_adapters: provider_adapters(recorder),
        setup: env.setup
      }
    after
      Recorder.stop(recorder)
    end
  end

  defp provider_adapters(recorder) do
    recorder |> Recorder.labels() |> Map.get("provider_call", []) |> Enum.map(&to_string/1)
  end

  defp record_clocks(recorder, %{reply_us: reply_us}),
    do: Recorder.record(recorder, "receipt_to_reply", reply_us)

  defp record_clocks(_recorder, :ok), do: :ok

  defp run_sample!(%{kind: :parse, channel: channel}, _env, index) do
    {:ok, _messages} = parse_message(channel, index)
    :ok
  end

  defp run_sample!(%{kind: :send_short_text, channel: channel}, env, index) do
    :ok = send_text(channel, reply_target(channel), "bench short #{index}", env)
  end

  defp run_sample!(%{kind: :send_long_text_split, channel: :telegram}, env, index) do
    :ok = send_text(:telegram, "123", long_markdown(index), env)
  end

  defp run_sample!(%{kind: :send_long_text_split, channel: :imessage}, env, index) do
    :ok = send_text(:imessage, reply_target(:imessage), long_markdown(index), env)
  end

  defp run_sample!(%{kind: :send_media, channel: channel}, env, index) do
    :ok = send_media(channel, reply_target(channel), media_part(env, index), env)
  end

  # The turn runs through the channel's own adapter module, which attaches no
  # turn-result callback, so it ends at its task's exit (`Turn.await!/3`) and
  # its reply is the one clock it has.
  defp run_sample!(%{kind: :e2e, channel: channel}, env, index) do
    {:ok, [message]} = parse_message(channel, index)
    turn = Turn.dispatch!(env, message)
    %{reply_us: _reply_us} = Turn.await!(env, turn, %{reply: env.reply, outcome: :none})
  end

  defp run_sample!(%{kind: :webhook_idempotency, channel: channel}, env, index) do
    :fresh = Idempotency.check_and_record(channel, "bench-webhook-#{sample_id(env, index)}")
    :ok
  end

  # The channels' configuration is restored, and whatever of the environment
  # started is stopped, on every path: a start that fails part way included.
  defp with_env(name, spec, opts, fun) when is_function(fun, 1) do
    # This mutates Application env for channel adapters; adapter scenarios must
    # stay sequential at this layer.
    old_env = snapshot_channel_env()

    try do
      Req.Test.set_req_test_to_shared()
      stub_http()
      env = build_env!(name, spec, opts)

      try do
        fun.(env)
      after
        stop_env(env)
      end
    after
      restore_channel_env(old_env)
    end
  end

  # Its processes start while the caller traps exits, as `Runner`'s do: one
  # whose start fails returns its failure rather than exiting the caller
  # through the link, and each step that raises stops every earlier one.
  defp build_env!(name, spec, opts) do
    put_bench_channel_env()

    env = %{
      name: name,
      clock: Keyword.fetch!(opts, :clock),
      tmp_dir: Keyword.fetch!(opts, :tmp_dir),
      run_id: System.unique_integer([:positive]),
      media_path: nil,
      imessage_home: nil,
      pids: [],
      setup: %{
        environments_started: 0,
        history_conversations_seeded: 0,
        history_messages_seeded: 0
      }
    }

    trapping = Process.flag(:trap_exit, true)

    try do
      env
      |> Teardown.step!(&%{&1 | media_path: write_media_file!(&1.tmp_dir)}, &stop_env/1)
      |> Teardown.step!(&%{&1 | imessage_home: make_imessage_home!(&1.tmp_dir)}, &stop_env/1)
      |> start_agent_env!(spec, Keyword.get(opts, :provider, MockProvider))
    after
      Process.flag(:trap_exit, trapping)
    end
  end

  defp start_agent_env!(env, %{kind: :e2e, channel: channel}, provider) do
    names = agent_names()

    names
    |> agent_starts(provider)
    |> Enum.reduce(env, fn {what, start}, acc ->
      Teardown.step!(acc, &start_one!(&1, what, start), &stop_env/1)
    end)
    |> Map.merge(%{
      conversation_store: names.conversation_store,
      queue: names.queue,
      channel: adapter_module(channel),
      send: fn message, part -> deliver(channel, message.reply_target, part, env) end,
      reply: {:text, MockProvider.final_text(@agent_adapter_opts)},
      setup: %{env.setup | environments_started: 1}
    })
  end

  defp start_agent_env!(env, _spec, _provider), do: env

  defp agent_names do
    unique = System.unique_integer([:positive])

    %{
      task_supervisor: :"adapter_bench_task_supervisor_#{unique}",
      conversation_store: :"adapter_bench_conversation_store_#{unique}",
      capability_registry: :"adapter_bench_capability_registry_#{unique}",
      agent: :"adapter_bench_main_agent_#{unique}",
      queue: :"adapter_bench_gateway_queue_#{unique}"
    }
  end

  # In start order.
  defp agent_starts(names, provider) do
    [
      {"task supervisor", fn -> Task.Supervisor.start_link(name: names.task_supervisor) end},
      {"conversation store",
       fn -> ConversationStore.start_link(name: names.conversation_store, repo: nil) end},
      {"capability registry", fn -> start_registry(names.capability_registry) end},
      {"agent",
       fn ->
         MainAgent.start_link(
           name: names.agent,
           provider: provider,
           capability_registry: names.capability_registry,
           conversation_store: names.conversation_store,
           task_supervisor: names.task_supervisor,
           extraction_enabled: false,
           memory_repo: nil,
           adapter_opts: @agent_adapter_opts
         )
       end},
      {"queue",
       fn ->
         Queue.start_link(
           name: names.queue,
           main_agent: names.agent,
           conversation_store: names.conversation_store,
           task_supervisor: names.task_supervisor
         )
       end}
    ]
  end

  defp start_one!(env, what, start) do
    case start.() do
      {:ok, pid} -> %{env | pids: [pid | env.pids]}
      other -> raise "the benchmark could not start its #{what}: #{inspect(other)}"
    end
  end

  # The registry is stopped here if registering into it fails: it is not yet
  # among the environment's processes.
  defp start_registry(name) do
    with {:ok, pid} <- CapabilityRegistry.start_link(name: name) do
      case CapabilityRegistry.register(name, bench_capability()) do
        :ok ->
          {:ok, pid}

        error ->
          Teardown.stop_pid(pid)
          {:error, {:capability_not_registered, error}}
      end
    end
  end

  # Stops whatever of the environment started, newest first. Never raises, so
  # it never replaces the failure that ended a run; what it could not remove
  # is logged.
  defp stop_env(env) do
    Enum.each(env.pids, &Teardown.stop_pid/1)
    if env.media_path, do: remove_media_file(env.media_path)
    if env.imessage_home, do: remove_imessage_home(env.imessage_home)
    :ok
  end

  defp remove_media_file(path) do
    case File.rm(path) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("bench media file not removed: #{path}: #{inspect(reason)}")
    end
  end

  defp put_bench_channel_env do
    Application.put_env(:fermix_channels, :telegram,
      bot_token: "telegram-token",
      owner_user_id: "111",
      allowed_user_ids: ["111"],
      req_options: [plug: {Req.Test, @http_stub}]
    )

    Application.put_env(:fermix_channels, :discord,
      enabled: true,
      bot_token: "discord-token",
      bot_user_id: "999",
      owner_user_id: "111",
      allowed_user_ids: ["111"],
      req_options: [plug: {Req.Test, @http_stub}]
    )

    Application.put_env(:fermix_channels, :slack,
      enabled: true,
      bot_token: "slack-token",
      signing_secret: "secret",
      owner_user_id: "U12345",
      allowed_user_ids: ["U12345"],
      req_options: [plug: {Req.Test, @http_stub}]
    )

    Application.put_env(:fermix_channels, :whatsapp,
      enabled: true,
      access_token: "whatsapp-token",
      phone_number_id: "123456789",
      owner_user_id: "15551234567",
      allowed_sender_ids: ["15551234567"],
      req_options: [plug: {Req.Test, @http_stub}]
    )

    Application.put_env(:fermix_channels, :signal,
      enabled: true,
      account: "+15550001111",
      owner_user_id: "+15551234567",
      allowed_sender_ids: ["+15551234567"],
      client: SignalClient,
      client_opts: []
    )

    Application.put_env(:fermix_channels, :imessage, enabled: true, owner_user_id: "+15551234567")
  end

  defp snapshot_channel_env do
    Map.new([:telegram, :discord, :slack, :whatsapp, :signal, :imessage], fn channel ->
      {channel, Application.get_env(:fermix_channels, channel)}
    end)
  end

  defp restore_channel_env(old_env) do
    Enum.each(old_env, fn
      {channel, nil} -> Application.delete_env(:fermix_channels, channel)
      {channel, config} -> Application.put_env(:fermix_channels, channel, config)
    end)
  end

  defp stub_http do
    Req.Test.stub(@http_stub, fn conn ->
      Req.Test.json(conn, response_body(conn.request_path))
    end)
  end

  defp response_body("/api/files.getUploadURLExternal"),
    do: %{"ok" => true, "upload_url" => "https://slack-upload.test/upload", "file_id" => "F1"}

  defp response_body("/api/files.completeUploadExternal"), do: %{"ok" => true}
  defp response_body("/api/chat.postMessage"), do: %{"ok" => true}
  defp response_body("/upload"), do: %{"ok" => true}
  defp response_body(_path), do: %{"ok" => true, "id" => "media-1"}

  defp parse_message(:telegram, index), do: Telegram.parse_update(telegram_update(index))
  defp parse_message(:discord, index), do: Discord.parse_gateway_event(discord_event(index))
  defp parse_message(:slack, index), do: Slack.parse_webhook(slack_payload(index))
  defp parse_message(:whatsapp, index), do: WhatsApp.parse_webhook(whatsapp_payload(index))
  defp parse_message(:signal, index), do: Signal.parse_receive_entry(signal_entry(index))
  defp parse_message(:cli, index), do: CLI.parse_input("hello cli #{index}")

  defp parse_message(:imessage, index),
    do: {:ok, IMessage.parse_batch([imessage_row(index)], @imessage_policy, %{})}

  # One reply part through the channel's own send. One-tap approval degrades
  # to the prompt text (which carries `/confirm`).
  defp deliver(channel, target, {:text, text}, env), do: send_text(channel, target, text, env)

  defp deliver(channel, target, {:media, media_part}, env),
    do: send_media(channel, target, media_part, env)

  defp deliver(_channel, _target, {:react, _emoji}, _env), do: {:error, :reaction_unsupported}

  defp deliver(channel, target, {:approval_prompt, text, _token}, env),
    do: send_text(channel, target, text, env)

  defp send_text(:telegram, target, text, _env), do: Telegram.send_message(target, text)
  defp send_text(:discord, target, text, _env), do: Discord.send_message(target, text)
  defp send_text(:slack, target, text, _env), do: Slack.send_message(target, text)
  defp send_text(:whatsapp, target, text, _env), do: WhatsApp.send_message(target, text)
  defp send_text(:signal, target, text, _env), do: Signal.send_message(target, text)
  defp send_text(:cli, target, text, _env), do: CLI.send_message(target, text)

  defp send_text(:imessage, target, text, env),
    do: IMessage.send_message(target, text, helper: IMessageHelper, server: env.imessage_home)

  defp send_media(:telegram, target, media_part, _env),
    do: Telegram.send_media(target, media_part)

  defp send_media(:discord, target, media_part, _env), do: Discord.send_media(target, media_part)
  defp send_media(:slack, target, media_part, _env), do: Slack.send_media(target, media_part)

  defp send_media(:whatsapp, target, media_part, _env),
    do: WhatsApp.send_media(target, media_part)

  defp send_media(:signal, target, media_part, _env), do: Signal.send_media(target, media_part)

  defp send_media(:imessage, target, media_part, env),
    do: IMessage.send_media(target, media_part, helper: IMessageHelper, server: env.imessage_home)

  defp adapter_module(:telegram), do: Telegram
  defp adapter_module(:discord), do: Discord
  defp adapter_module(:slack), do: Slack
  defp adapter_module(:whatsapp), do: WhatsApp
  defp adapter_module(:signal), do: Signal
  defp adapter_module(:cli), do: CLI
  defp adapter_module(:imessage), do: IMessage

  defp reply_target(:telegram), do: "123"
  defp reply_target(:discord), do: "dm-channel-1"
  defp reply_target(:slack), do: "D12345"
  defp reply_target(:whatsapp), do: "15551234567"
  defp reply_target(:signal), do: "+15551234567"
  defp reply_target(:cli), do: "cli"
  defp reply_target(:imessage), do: "+15551234567"

  # One sample's identity in this VM: an id the webhook store records, the
  # media a send claims. `run_id` is minted for each pass, so a later pass
  # (`--runs`) never repeats an earlier one's, and the index never repeats
  # within a pass (`run_samples/5`). A repeat is refused as a duplicate event,
  # or skipped as media already sent while still counted as a sample.
  defp sample_id(env, index), do: "#{env.run_id}-#{index}"

  defp media_part(env, index) do
    %{
      kind: :image,
      path: env.media_path,
      filename: "bench-#{sample_id(env, index)}.png",
      mime_type: "image/png",
      caption: "bench media #{sample_id(env, index)}"
    }
  end

  defp long_markdown(index) do
    paragraph = "**bench #{index}** [link](https://example.com) text\n"
    String.duplicate(paragraph, 450)
  end

  defp bench_capability do
    Capability.new(%{
      name: "bench_echo",
      description: "Benchmark capability",
      parameters: %{type: "object", properties: %{"text" => %{type: "string"}}},
      kind: :builtin,
      executor: {FermixCore.Bench.Tools, :echo, []},
      policy_class: :read_only,
      metadata: %{category: :bench}
    })
  end

  defp telegram_update(index) do
    %{
      "message" => %{
        "message_id" => index,
        "text" => "hello telegram #{index}",
        "chat" => %{"id" => 123},
        "from" => %{"id" => 111, "username" => "alice"}
      }
    }
  end

  defp discord_event(index) do
    %{
      "t" => "MESSAGE_CREATE",
      "d" => %{
        "id" => "message-#{index}",
        "channel_id" => "dm-channel-1",
        "content" => "hello discord #{index}",
        "guild_id" => nil,
        "author" => %{"id" => "111", "username" => "alice", "bot" => false},
        "attachments" => []
      }
    }
  end

  defp slack_payload(index) do
    %{
      "type" => "event_callback",
      "team_id" => "T12345",
      "event" => %{
        "type" => "message",
        "channel" => "D12345",
        "channel_type" => "im",
        "user" => "U12345",
        "username" => "Alice",
        "text" => "hello slack #{index}",
        "ts" => "1714000000.#{String.pad_leading(to_string(index), 6, "0")}"
      }
    }
  end

  defp whatsapp_payload(index) do
    %{
      "entry" => [
        %{
          "changes" => [
            %{
              "value" => %{
                "metadata" => %{"phone_number_id" => "123456789"},
                "contacts" => [%{"wa_id" => "15551234567", "profile" => %{"name" => "Alice"}}],
                "messages" => [
                  %{
                    "from" => "15551234567",
                    "id" => "wamid.#{index}",
                    "timestamp" => "1714000000",
                    "type" => "text",
                    "text" => %{"body" => "hello whatsapp #{index}"}
                  }
                ]
              }
            }
          ]
        }
      ]
    }
  end

  defp signal_entry(index) do
    %{
      "envelope" => %{
        "sourceNumber" => "+15551234567",
        "sourceName" => "Alice",
        "timestamp" => 1_714_000_000_000 + index,
        "dataMessage" => %{
          "timestamp" => 1_714_000_000_000 + index,
          "message" => "hello signal #{index}"
        }
      }
    }
  end

  defp imessage_row(index) do
    %{
      "rowid" => index,
      "guid" => "bench-imessage-#{System.unique_integer([:positive])}-#{index}",
      "chat" => %{"identifier" => "+15551234567", "service" => "iMessage", "group" => false},
      "sender" => %{"handle" => "+15551234567", "service" => "iMessage", "is_me" => false},
      "date" => "2026-10-03T12:00:00Z",
      "text" => "hello imessage #{index}",
      "decode_error" => nil,
      "reply_to_guid" => nil,
      "attachments" => [],
      "reaction" => nil
    }
  end

  defp make_imessage_home!(tmp_dir) do
    home = Path.join(tmp_dir, "fermix-bench-imessage-#{System.unique_integer([:positive])}")
    File.mkdir!(home)
    home
  end

  # The adapter removes each staged outbox entry itself, so what is left is
  # the three directories it created; they are removed one by one, never as a
  # tree.
  defp remove_imessage_home(home) do
    [Path.join([home, "imessage", "outbox"]), Path.join(home, "imessage"), home]
    |> Enum.each(fn dir ->
      case File.rmdir(dir) do
        result when result in [:ok, {:error, :enoent}] ->
          :ok

        {:error, reason} ->
          Logger.warning("bench iMessage home not removed: #{dir}: #{inspect(reason)}")
      end
    end)
  end

  defp write_media_file!(tmp_dir) do
    path = Path.join(tmp_dir, "fermix-bench-media-#{System.unique_integer([:positive])}.png")
    File.write!(path, <<0::8>>)
    path
  end

  defp throughput(_processed, 0), do: 0.0

  defp throughput(processed, wall_time_us),
    do: Float.round(processed * 1_000_000 / wall_time_us, 2)

  defp runtime_snapshot do
    %{
      beam_total_bytes: :erlang.memory(:total),
      ets_bytes: ets_bytes(),
      process_count: :erlang.system_info(:process_count)
    }
  end

  defp memory_delta(before, after_snapshot) do
    %{
      beam_total_before_bytes: before.beam_total_bytes,
      beam_total_after_bytes: after_snapshot.beam_total_bytes,
      ets_growth_bytes: after_snapshot.ets_bytes - before.ets_bytes,
      process_count_before: before.process_count,
      process_count_after: after_snapshot.process_count
    }
  end

  defp ets_bytes do
    word_size = :erlang.system_info(:wordsize)

    :ets.all()
    |> Enum.reduce(0, fn table, total ->
      total + (:ets.info(table, :memory) || 0) * word_size
    end)
  end
end
