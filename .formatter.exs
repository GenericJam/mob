[
  plugins: [Mob.Formatter],
  inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"],
  # StreamData's property macros (`import_deps` would need it in :dev too).
  locals_without_parens: [all: :*, check: 1, check: 2, property: 1, property: 2]
]
