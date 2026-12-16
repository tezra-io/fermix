defmodule FermixCoding.MixProject do
  use Mix.Project

  def project do
    [
      app: :fermix_coding,
      version: "0.22.1",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      elixirc_options: [warnings_as_errors: true],
      deps: [{:jason, "~> 1.4"}, {:fermix_nif, in_umbrella: true}]
    ]
  end

  # Loaded in the engine artifact. Only the private worker entry point starts
  # the execution tree. No dependency on core, any channel or SQLite.
  def application, do: [extra_applications: [:logger, :crypto]]
end
