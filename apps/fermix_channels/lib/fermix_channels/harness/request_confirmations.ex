defmodule FermixChannels.Harness.RequestConfirmations do
  @moduledoc """
  The channels' side of `FermixCore.Harness.RequestConfirmations`: the tokens with which a chat
  answers what a coding run of its own asks. They are kept and answered where every token for
  `/confirm` and `/deny` is (`Gateway.Commands.Sandbox`), as a kind of their own.

  The run's own process asks, not a turn, so who may answer comes from the chat that the run's
  row names. In the Fermix app and in the terminal that is whoever answers a card there
  (`OwnerInbox.answer_origin/1`), since their transports let nobody else in. In any other chat it
  is the owner whom the channel's settings name, who started the run: a coding run is for no
  guest. A chat that takes no commands, or has no such owner, gets none.

  Core finds this module through `config :fermix_core, :harness_request_confirmations`. A run
  may ask before the tokens have a place to be in, which `FermixChannels.Application` starts,
  and end after they have none any more.
  """

  @behaviour FermixCore.Harness.RequestConfirmations

  alias FermixChannels.Gateway.ChannelRegistry
  alias FermixChannels.Gateway.Commands.Sandbox
  alias FermixChannels.Gateway.Commands.Sandbox.Confirmations
  alias FermixCore.Config
  alias FermixCore.Delivery.OwnerInbox

  @impl true
  def open(%{run_id: id} = run, %{decision_id: _, digest: _} = request, window_ms) do
    with :ok <- running(),
         {:ok, origin} <- origin(run) do
      request = request |> Map.take([:decision_id, :digest]) |> Map.put(:run_id, id)
      Sandbox.store_pending_grant(%{run_request: request, ttl_ms: window_ms}, origin)
    end
  end

  @impl true
  def close(%{run_id: id}, requests, how) do
    case running() do
      :ok -> Sandbox.end_run_requests(id, requests, how)
      {:error, :not_running} -> :ok
    end
  end

  defp running, do: if(Confirmations.running?(), do: :ok, else: {:error, :not_running})

  defp origin(%{platform: platform, destination: chat} = run)
       when is_binary(platform) and is_binary(chat) do
    if ChannelRegistry.commands?(platform),
      do: origin(OwnerInbox.answered_in_app(platform, chat), run),
      else: {:error, :no_commands}
  end

  defp origin(_run), do: {:error, :no_chat}

  defp origin({:ok, app}, _run), do: {:ok, bound(app.platform, app.chat_id, nil, app.user_id)}

  defp origin(:error, %{platform: platform, destination: chat} = run) do
    with {:ok, person} <- person(platform, chat),
         do: {:ok, bound(platform, chat, run.thread, person)}
  end

  defp person("cli" = platform, chat) do
    case OwnerInbox.answer_origin(%{platform: platform, destination: chat}) do
      {:ok, typed} -> {:ok, typed.user_id}
      :error -> {:error, :no_owner}
    end
  end

  defp person(platform, _chat) do
    case owner(ChannelRegistry.channel_key(platform)) do
      owner when is_binary(owner) -> {:ok, owner}
      nil -> {:error, :no_owner}
    end
  end

  defp owner(nil), do: nil
  defp owner(key), do: Config.channel_explicit_owner_user_id(key)

  defp bound(channel, chat, thread, person),
    do: %{channel: channel, chat_id: chat, thread_ts: thread, user_id: person, resume: nil}
end
