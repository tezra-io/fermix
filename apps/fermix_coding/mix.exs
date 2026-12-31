defmodule FermixCoding.MixProject do
  use Mix.Project

  def project do
    [
      app: :fermix_coding,
      version: "0.23.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      elixirc_options: [warnings_as_errors: true],
      deps: [{:jason, "~> 1.4"}, {:fermix_nif, in_umbrella: true}]
    ]
  end

  # The drivers of the test harnesses are modules of this application in the test build
  # alone, so a worker finds one there as it finds a real one.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  # Loaded in the engine artifact. Only the private worker entry point starts
  # the execution tree. No dependency on core, any channel or SQLite.
  def application, do: [extra_applications: [:logger, :crypto]]
end
