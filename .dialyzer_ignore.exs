# Targeted dialyzer suppressions.
#
# Every entry is a triaged false positive, not a blanket escape hatch.
# Keep this list minimal: a warning that becomes fixable should be fixed
# and removed from here.
[
  # Ecto.Multi's internal `%MapSet{map: :sets.set(_)}` is opaque to
  # dialyzer, so the idiomatic `Multi.new() |> Multi.insert(...)` chain
  # trips `call_without_opaque`. The chain is correct as written.
  {"lib/stateagent/browser/artifacts.ex", :call_without_opaque}
]
