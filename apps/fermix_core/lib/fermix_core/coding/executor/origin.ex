defmodule FermixCore.Coding.Executor.Origin do
  @moduledoc """
  The GitHub project that a folder's repository belongs to. It is a fact about the folder,
  read from what Git's own settings there say of the remote named `origin`, and never
  something the owner sets.

  A remote's address can hold the owner's password or token. Its host and path are taken out
  here and nothing else of it leaves this module, not even with a fault. An address Fermix
  cannot read, or one of another host, says nothing, whatever a part of it looks like.
  """
  alias FermixCore.Coding.Executor.Checkout

  @host "github.com"
  # `https://user:token@host:port/path`, whose user part ends at the last `@` before the path,
  # and `user@host:path`, both as Git takes them.
  @url ~r"\A(?:https?|ssh|git)://(?:[^/]*@)?([a-z0-9.-]+)(?::[0-9]+)?/(.+)\z"is
  @short ~r"\A(?:[^/:@]+@)?([a-z0-9.-]+):/?(.+)\z"is
  # An owner's name and a project's, no longer than GitHub lets either be, which is shorter
  # than its tokens are.
  @path ~r"\A([a-z0-9_-]{1,39})/([a-z0-9._-]{1,100}?)(?:\.git)?/?\z"i

  @doc """
  The host and path of the project of the checkout at `root`, nil where it has no remote
  `origin` or that one is not on GitHub. Git fetches from the first of several addresses, so
  that one tells. The settings are read as `Checkout.git/3` reads the rest of a checkout.
  """
  @spec project(String.t(), keyword()) :: {:ok, String.t() | nil} | {:error, term()}
  def project(root, opts) when is_binary(root) and is_list(opts) do
    case Checkout.run_git(root, ~w(config --null --get-all remote.origin.url), opts) do
      {:ok, addresses} -> {:ok, addresses |> String.split(<<0>>) |> hd() |> named()}
      # Git has nothing by that name.
      {:error, {:exit, 1}} -> {:ok, nil}
      {:error, {:exit, _code}} -> {:error, :invalid_git_directory}
      {:error, reason} -> {:error, reason}
    end
  end

  defp named(address) do
    with [_, host, path] <- Regex.run(@url, address) || Regex.run(@short, address),
         @host <- String.downcase(host),
         [_, owner, name] when name not in [".", "..", ".git"] <- Regex.run(@path, path) do
      Enum.join([@host, owner, name], "/")
    else
      _not_one -> nil
    end
  end
end
