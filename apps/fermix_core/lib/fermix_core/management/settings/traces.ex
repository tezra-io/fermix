defmodule FermixCore.Management.Settings.Traces do
  @moduledoc """
  The `traces` section: Traces, under the `memory` pane right after Memory,
  with one switch, Keep every trace (`trace_retention_keep_all`). It projects
  `[fermix_core.trace_retention] keep_all` (`Trace.RetentionConfig`) and
  writes through the setup wizard's answer of the same name.

  Off, the default, `FermixCore.Trace` holds the store to the bounds
  `Trace.Retention.limits/0` states; on, a retention pass removes nothing and
  the store grows until the owner deletes days. The footer states those bounds
  from `limits/0`, so it cannot drift from them. Trace reads the switch at
  every pass, so the row asks for no restart.

  **On an Always On server** Trace also writes the text of prompts and replies
  apart and removes it after about a day (`Trace.body_keys/0`); the switch keeps
  that too, and the footer says so there. Whether this engine is one is
  `Home.AlwaysOn.here?/1`, the rule `FermixCore.Application` applies when it
  starts Trace; `server_primary?:` in `opts` says which for a test. The section
  is the home's, no machine section (`Management.Placement`), so a linked
  computer shows the server's.
  """

  alias FermixCore.Home.AlwaysOn
  alias FermixCore.Management.Settings.Row
  alias FermixCore.Management.Settings.Source
  alias FermixCore.Trace.Retention
  alias FermixCore.Trace.RetentionConfig

  @section %{id: "traces", pane: "memory", title: "Traces"}
  @gib 1_073_741_824

  @doc "The one section this module owns."
  @spec sections() :: [%{id: String.t(), pane: String.t(), title: String.t()}]
  def sections, do: [@section]

  @doc "Whether this module owns the named section."
  @spec owns?(String.t()) :: boolean()
  def owns?(section) when is_binary(section), do: section == @section.id

  @doc "The rows of the owned section."
  @spec rows(String.t(), Source.snapshot(), keyword()) :: [Row.t()]
  def rows("traces", snapshot, opts) when is_map(snapshot) and is_list(opts) do
    [
      Row.new("trace_retention_keep_all", :toggle, "Keep every trace",
        footer: footer(Retention.limits(), server?(opts)),
        value: snapshot |> Source.core(:trace_retention) |> RetentionConfig.keep_all?(),
        restart: Row.restart?(:trace_retention)
      )
    ]
  end

  defp footer(limits, server?) do
    bounds =
      "Off, Fermix keeps #{limits.max_age_days} days of traces and at most " <>
        "#{div(limits.max_bytes, @gib)} GiB. On, it removes none, and they grow until you delete them."

    if server?,
      do:
        bounds <>
          " On this server that includes the text of prompts and replies, which otherwise goes " <>
          "after #{about_days(limits.body_max_age_days)}.",
      else: bounds
  end

  defp about_days(1), do: "about a day"
  defp about_days(days) when is_integer(days) and days > 1, do: "about #{days} days"

  defp server?(opts), do: Keyword.get_lazy(opts, :server_primary?, fn -> AlwaysOn.here?() end)
end
