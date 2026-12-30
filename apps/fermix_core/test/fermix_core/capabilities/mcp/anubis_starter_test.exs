defmodule FermixCore.Capabilities.MCP.AnubisStarterTest do
  use ExUnit.Case, async: true

  alias FermixCore.Capabilities.MCP.AnubisStarter
  alias FermixCore.Capabilities.MCP.Server, as: McpServer

  # Anubis keys its per-client ETS cache (`Anubis.Client.Cache`, the tool
  # validator table) by `client_info["name"]` and creates that table protected,
  # owned by whichever client process touches it first. A second stdio client
  # advertising the same name then crashes on the first `tools/list` reply
  # (`:ets.delete_all_objects/1` with insufficient access rights), which is how
  # the tesla helper failed discovery every 31 s beside the obsidian child.
  # The identity Fermix advertises must therefore be unique per server, and per
  # source: an operator server may share a plugin's name (M74 E3).
  describe "child_specs_for/2 stdio" do
    test "every server gets its own client identity, derived from its source" do
      tesla = client_info_for("tesla")
      obsidian = client_info_for("obsidian")

      assert tesla["name"] == "fermix-plugin-tesla"
      assert obsidian["name"] == "fermix-plugin-obsidian"
      refute tesla["name"] == obsidian["name"]
      assert is_binary(tesla["version"]) and tesla["version"] != ""
    end

    # The window alone decides how long a first start may take: a client that
    # gave up on its `initialize` sooner would never be ready after it.
    test "the client waits for its handshake longer than a first start may take" do
      assert client_options_for("tesla").timeout > McpServer.first_connection_ms()
    end
  end

  defp client_info_for(server_name), do: client_options_for(server_name).client_info

  defp client_options_for(server_name) do
    %{children: [client, _transport]} =
      AnubisStarter.Default.child_specs_for(
        %{
          name: server_name,
          source_id: {:plugin, server_name},
          transport: :stdio,
          command: "/bin/true",
          args: [],
          env: %{},
          env_secrets: [],
          pass_env: [],
          cwd: "/"
        },
        %{login_path: :unstarted_login_path}
      )

    %{start: {GenServer, :start_link, [_callbacks, options, _name]}} = client
    options
  end
end
