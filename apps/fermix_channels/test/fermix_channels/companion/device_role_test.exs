defmodule FermixChannels.Companion.DeviceRoleTest do
  # The request path both chats share is the outermost admission of a turn: in
  # the device role a `msg` or `command` is refused there by name, before it is
  # claimed, written to the timeline or ingested. What the Mac app is told by
  # such an engine is `Desktop.UnlinkedTest`'s and `Desktop.TunnelTest`'s.
  use ExUnit.Case, async: true

  alias FermixChannels.Companion.Requests

  @device %{role: :device, primary: "aws i-0f3b1c"}
  @sentence "This engine runs in the device role; the primary is aws i-0f3b1c."

  # Every collaborator past the refusal reports that it was reached.
  defmodule Reached do
    def claim_client_request(_profile, client_id, _type, _payload, opts) do
      send(Keyword.fetch!(opts, :test_pid), {:reached, :claim, client_id})
      {:error, :reached}
    end

    def epoch(test_pid) do
      send(test_pid, {:reached, :coordinator, nil})
      "epoch"
    end

    def ingest(_messages, opts) do
      send(Keyword.fetch!(opts, :agent_server), {:reached, :ingest, nil})
      :ok
    end
  end

  defp request_opts do
    [
      engine_role: @device,
      store: Reached,
      store_opts: [test_pid: self()],
      coordinator: Reached,
      request_coordinator: self(),
      gateway: Reached,
      agent_server: self()
    ]
  end

  defp event(type, client_msg_id) do
    payload = %{"client_msg_id" => client_msg_id, "profile_id" => "main", "text" => "hi"}

    %{
      type: type,
      payload: if(type == "command", do: Map.put(payload, "name", "new"), else: payload)
    }
  end

  describe "Requests.request/3" do
    for type <- ["msg", "command"] do
      @type_name type

      test "refuses a #{type} by name before anything is claimed or run" do
        assert Requests.request(event(@type_name, "c-1"), %{}, request_opts()) ==
                 {:error, {:device_role, @sentence}}

        refute_received {:reached, _what, _id}
      end
    end
  end
end
