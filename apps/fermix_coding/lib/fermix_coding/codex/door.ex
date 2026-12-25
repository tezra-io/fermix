defmodule FermixCoding.Codex.Door do
  @moduledoc """
  Fermix's own tools for a Codex session. Codex takes a tool server only as an
  address it calls itself, so the engine opens one on this computer and gives
  the session a key of its own to it. The key goes to Codex in the request that
  opens the thread and nowhere else: this session forgets it once the thread is
  open, and no error that quotes it is passed on.
  """
  alias FermixCoding.Driver

  @typedoc "The server Codex was given, its key until the thread is open, and whether it failed."
  @type t :: %{
          server: String.t(),
          url: String.t(),
          token: String.t() | nil,
          missing: boolean()
        }

  # The server is named in the path of a setting, whose parts a dot divides.
  @name ~r/\A[A-Za-z0-9_-]{1,64}\z/

  @doc "The door an `open` carries, nil when it carries none."
  @spec offer(map()) :: {:ok, t() | nil} | {:error, :invalid_control}
  def offer(%{"door" => %{"server" => server, "url" => url, "token" => token}})
      when is_binary(server) and is_binary(url) and url != "" and is_binary(token) and
             token != "" do
    if Regex.match?(@name, server),
      do: {:ok, %{server: server, url: url, token: token, missing: false}},
      else: {:error, :invalid_control}
  end

  def offer(%{"door" => _}), do: {:error, :invalid_control}
  def offer(open) when is_map(open), do: {:ok, nil}

  @doc """
  What the request that opens the thread says of the door. Codex keeps no
  such setting with the thread, so a start, a resume and a fork each say it.
  The engine checks what every call may do, so Codex asks the owner about none.

  Codex may hold a server's tools back until a model looks for them, and a
  small model then says that it has none. These are few, so they are shown.
  """
  @spec opening(t() | nil) :: map()
  def opening(nil), do: %{}

  def opening(%{server: server, url: url, token: token}) when is_binary(token) do
    entry = %{
      "url" => url,
      "http_headers" => %{"Authorization" => "Bearer " <> token},
      "default_tools_approval_mode" => "approve",
      "omit_tools_from" => ["deferred"]
    }

    %{"config" => %{("mcp_servers." <> server) => entry}}
  end

  @doc "The door once the thread is open: its key is Codex's alone."
  @spec opened(t() | nil) :: t() | nil
  def opened(nil), do: nil
  def opened(door), do: %{door | token: nil}

  @doc "Codex's words for a failure, or none when they quote the key."
  @spec words(t() | nil, term()) :: term()
  def words(%{token: token}, words) when is_binary(token) and is_binary(words),
    do: if(String.contains?(words, token), do: nil, else: words)

  def words(_door, words), do: words

  @doc """
  What Codex says of a server it starts for the thread. Only Fermix's own
  failing is told, once and in Fermix's words: the owner's servers are theirs,
  and a helper's thread starts servers of its own.
  """
  @spec heard(map(), map()) :: Driver.reply()
  def heard(
        %{door: %{server: name, missing: false}} = s,
        %{"name" => name, "status" => "failed"} = p
      ) do
    if is_nil(s.thread) or p["threadId"] in [nil, s.thread] do
      reason = "Codex could not connect to Fermix's tools."

      {:ok, put_in(s.door.missing, true),
       [{:event, %{"type" => "tools_unavailable", "reason" => reason}}]}
    else
      {:ok, s, []}
    end
  end

  def heard(s, _params), do: {:ok, s, []}
end
