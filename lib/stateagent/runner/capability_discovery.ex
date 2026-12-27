defmodule Stateagent.Runner.CapabilityDiscovery do
  @moduledoc """
  Shared degradation policy for volatile runner capability probes.

  A successful probe returns a fresh provider-neutral snapshot. When refresh
  fails, callers may supply `:previous_capabilities`; its exact values and
  original observation time are retained as `:stale`. Without a previous
  snapshot, the runner-specific fallback decides whether a curated catalog is
  trustworthy or the runner must remain explicitly unknown/unavailable.
  """

  alias Stateagent.Runner.Capabilities

  @type loader :: (DateTime.t() -> {:ok, Capabilities.t()} | {:error, term()})
  @type fallback :: (term(), DateTime.t() -> {:ok, Capabilities.t()})

  @doc "Loads a fresh snapshot or applies the explicit stale/fallback policy."
  @spec load(String.t(), keyword(), loader(), fallback()) ::
          {:ok, Capabilities.t()} | {:error, term()}
  def load(runner_id, opts, loader, fallback)
      when is_binary(runner_id) and is_list(opts) and is_function(loader, 1) and
             is_function(fallback, 2) do
    observed_at = Keyword.get_lazy(opts, :observed_at, &DateTime.utc_now/0)

    case loader.(observed_at) do
      {:ok, %Capabilities{runner_id: ^runner_id, availability: :available} = capabilities} ->
        {:ok, capabilities}

      {:ok, %Capabilities{runner_id: other}} ->
        degrade(runner_id, opts, {:runner_id_mismatch, runner_id, other}, observed_at, fallback)

      {:ok, other} ->
        degrade(runner_id, opts, {:invalid_capabilities, other}, observed_at, fallback)

      {:error, reason} ->
        degrade(runner_id, opts, reason, observed_at, fallback)
    end
  end

  defp degrade(runner_id, opts, reason, observed_at, fallback) do
    if unavailable_reason?(reason) do
      fallback.(reason, observed_at)
    else
      case Keyword.get(opts, :previous_capabilities) do
        %Capabilities{runner_id: ^runner_id, availability: availability} = previous
        when availability in [:available, :stale] ->
          stale = Capabilities.mark_stale(previous, {:refresh_failed, reason})

          source = %{
            stale.source
            | metadata:
                Map.merge(stale.source.metadata, %{
                  refresh_attempted_at: observed_at,
                  refresh_error: reason
                })
          }

          {:ok, %{stale | source: source}}

        _other ->
          fallback.(reason, observed_at)
      end
    end
  end

  defp unavailable_reason?({:executable_not_found, _executable}), do: true
  defp unavailable_reason?(_reason), do: false
end
