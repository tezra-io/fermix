defmodule FermixCore.Management.Settings.Channels do
  @moduledoc """
  The `channels.<name>` sections and the `editors` section (M34 native setup §5.2).

  Every field inside a channel sub-page comes from here and nothing is
  enumerated by a front-end, so the two doors cannot disagree about what
  WhatsApp needs. A real enable toggle is part of every channel's section:
  pausing a channel is not the same as deleting its token, and until it existed
  the only way to turn one off was to remove the credential.
  """

  alias FermixCore.IMessage
  alias FermixCore.Management.Settings.Channels.Inventory
  alias FermixCore.Management.Settings.Row
  alias FermixCore.Management.Settings.Source
  alias FermixCore.Readiness

  @prefix "channels."
  @pane "channels"
  @editors_id "editors"

  @doc """
  Every channel section that exists on this host, plus editors.

  `opts` as `available/1`'s: a channel it leaves out has a section neither
  published nor readable.
  """
  @spec sections(keyword()) :: [%{id: String.t(), pane: String.t(), title: String.t()}]
  def sections(opts \\ []) when is_list(opts) do
    channel_sections =
      Enum.map(available(opts), fn channel ->
        %{id: section_id(channel), pane: @pane, title: Inventory.title(channel)}
      end)

    channel_sections ++ [%{id: @editors_id, pane: @pane, title: "Editors"}]
  end

  @doc "The section id for one channel."
  @spec section_id(atom()) :: String.t()
  def section_id(channel) when is_atom(channel), do: @prefix <> Atom.to_string(channel)

  @doc "Whether this module owns the named section on this host."
  @spec owns?(String.t(), keyword()) :: boolean()
  def owns?(section, opts \\ [])

  def owns?(@editors_id, _opts), do: true

  def owns?(@prefix <> name, opts) when is_list(opts),
    do: Enum.any?(available(opts), &(Atom.to_string(&1) == name))

  def owns?(_section, _opts), do: false

  @doc """
  The channels this home has, in publication order: the one answer the section
  index and `setup.state.get`'s channel rows both list, so no row is without
  its section.

  iMessage is among them where a Mac runs the home or belongs to it (M54 §12,
  M97 §6.4: its owner and guests are the home's, so a server holds them), and
  while it is switched on, so it can be switched off once the last Mac is
  gone. `macos?:` and `:computers` name the host and the home for a test.
  """
  @spec available(keyword()) :: [atom()]
  def available(opts \\ []) when is_list(opts) do
    home = Keyword.take(opts, [:macos?, :computers])

    Inventory.available_channels(
      Readiness.channel_enabled?(:imessage) or IMessage.for_home?(home)
    )
  end

  # The one line under a row that needs more than its label. Rows whose label
  # says everything carry none.
  @footers %{
    imessage_owner_user_id: "The address your iPhone sends iMessages from.",
    imessage_allowed_sender_ids: "Others who may message Fermix here.",
    slack_mode:
      "Socket Mode needs no public address: Fermix connects to Slack, so it suits a " <>
        "server with no open port.",
    slack_signing_secret: "Used by the webhook.",
    slack_app_token:
      "Used by Socket Mode. Create one in your Slack app with the `connections:write` scope."
  }

  @doc "The rows of one owned section."
  @spec rows(String.t(), Source.snapshot()) :: [Row.t()]
  def rows(@editors_id, snapshot) do
    [
      Row.new("acp_enabled", :toggle, "Accept editor connections",
        footer: "Lets an ACP editor talk to Fermix over the local socket.",
        value: Source.boolean(Source.channel(snapshot, :acp), :enabled, false),
        restart: Row.restart?(:acp)
      )
    ]
  end

  def rows(@prefix <> name, snapshot) do
    channel = String.to_existing_atom(name)
    channel_rows(channel, Source.channel(snapshot, channel), snapshot)
  end

  defp channel_rows(channel, block, snapshot) do
    restart = Row.restart?(:channels)

    credential_rows =
      Enum.map(Inventory.rows(channel), &row(channel, &1, block, snapshot, restart))

    credential_rows ++ [enabled_row(channel, block, restart)]
  end

  defp row(_channel, {key, _config_key, :secret, label}, _block, snapshot, restart) do
    Row.new(Atom.to_string(key), :secret, label,
      present: Source.secret_present?(snapshot, key),
      footer: footer(key),
      restart: restart
    )
  end

  defp row(channel, {key, config_key, :choice, label}, block, _snapshot, restart) do
    %{default: default, options: options} = Inventory.choice(channel, key)

    Row.new(Atom.to_string(key), :choice, label,
      value: Source.string(block, config_key, default),
      options: Enum.map(options, fn {value, text} -> Row.option(value, text) end),
      footer: footer(key),
      restart: restart
    )
  end

  defp row(_channel, {key, config_key, :text, label}, block, _snapshot, restart) do
    Row.new(Atom.to_string(key), :text, label,
      value: Source.string(block, config_key),
      footer: footer(key),
      restart: restart
    )
  end

  defp row(_channel, {key, config_key, :list, label}, block, _snapshot, restart) do
    Row.new(Atom.to_string(key), :list, label,
      value: Source.strings(block, config_key),
      footer: footer(key),
      restart: restart
    )
  end

  defp footer(key), do: Map.get(@footers, key)

  # The shipped default differs per channel (Telegram ships on), so the row reads
  # `Readiness`'s own defaults rather than a second copy of them: a channel that
  # readiness treats as enabled must render as enabled.
  defp enabled_row(channel, block, restart) do
    default = Keyword.fetch!(Readiness.channel_defaults(), channel)

    Row.new(Atom.to_string(Inventory.enabled_key(channel)), :toggle, Inventory.title(channel),
      value: Source.boolean(block, :enabled, default),
      restart: restart
    )
  end
end
