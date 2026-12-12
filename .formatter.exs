[
  import_deps: [:phoenix],
  # The umbrella's own Elixir: the apps keep their own configs (`subdirectories`).
  inputs: ["{mix,.formatter,.credo}.exs", "{config,test,scripts,benchmark}/**/*.{ex,exs}"],
  subdirectories: ["apps/*"]
]
