%{
  configs: [
    %{
      name: "default",
      files: %{
        included: ["lib/", "test/"],
        excluded: [
          ~r"/_build/",
          ~r"/deps/",
          ~r"\.pb\.ex$",
          ~r"/lib/espex/proto/"
        ]
      },
      strict: true,
      color: true,
      checks: %{
        # `enabled:` would replace Credo's default checks instead of
        # adding to them, so only list what to turn off.
        disabled: [
          {Credo.Check.Design.AliasUsage, []},
          {Credo.Check.Design.TagTODO, []}
        ]
      }
    }
  ]
}
