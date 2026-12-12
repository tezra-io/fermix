defmodule FermixCore.ApplicationTraceDirTest do
  @moduledoc """
  `FermixCore.Application.trace_dir/0` is the one answer to "where are the
  traces", for the Trace child and for every reader of its rows, and Trace
  takes only an absolute folder. async: false: it sets the app's trace config,
  which it restores.
  """
  use ExUnit.Case, async: false

  alias FermixCore.Application, as: CoreApplication

  setup do
    saved = Application.fetch_env(:fermix_core, :trace)

    on_exit(fn ->
      case saved do
        {:ok, value} -> Application.put_env(:fermix_core, :trace, value)
        :error -> Application.delete_env(:fermix_core, :trace)
      end
    end)
  end

  test "a folder written relative, or under ~, is answered absolute" do
    for written <- ["traces/relative", "~/fermix-traces-#{System.unique_integer([:positive])}"] do
      Application.put_env(:fermix_core, :trace, base_dir: written)

      assert CoreApplication.trace_dir() == Path.expand(written)
      assert Path.type(CoreApplication.trace_dir()) == :absolute
    end
  end
end
