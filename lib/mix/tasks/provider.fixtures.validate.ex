defmodule Mix.Tasks.Provider.Fixtures.Validate do
  @moduledoc """
  Validates checked-in golden provider fixtures.

      mix provider.fixtures.validate [ROOT]
  """

  use Mix.Task

  @shortdoc "Validates checked-in golden provider fixtures"

  @impl true
  def run(args) do
    root = List.first(args) || Stateagent.ProviderFixture.root()

    case Stateagent.ProviderFixture.validate(root) do
      :ok ->
        Mix.shell().info("Provider fixtures valid: #{root}")

      {:error, errors} ->
        Enum.each(errors, &Mix.shell().error(Stateagent.ProviderFixture.format_error(&1)))
        Mix.raise("provider fixture validation failed with #{length(errors)} error(s)")
    end
  end
end
