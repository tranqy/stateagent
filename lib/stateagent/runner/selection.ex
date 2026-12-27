defmodule Stateagent.Runner.Selection do
  @moduledoc """
  Requested, effective, and fallback selection resolved against one snapshot.

  An explicit request is always validated as-is. If it is unsupported, stale,
  unknown, or unavailable, resolution fails and does not try a fallback. A
  fallback is considered only when no explicit request exists; the first
  non-`nil` fallback is authoritative and also fails closed if invalid.
  """

  alias Stateagent.Runner.Capabilities
  alias Stateagent.Runner.Capabilities.Model
  alias Stateagent.Runner.Capabilities.PermissionMode
  alias Stateagent.Runner.SelectionError

  @sources [:session_override, :runner_default, :harness_default, :provider_default]

  @enforce_keys [:kind, :effective, :source]
  defstruct [:kind, :requested, :effective, :source, :fallback]

  @type source ::
          :session_override | :runner_default | :harness_default | :provider_default
  @type choice :: %{required(:id) => String.t(), required(:source) => source()}
  @type t :: %__MODULE__{
          kind: Capabilities.kind(),
          requested: choice() | nil,
          effective: Model.t() | PermissionMode.t(),
          source: source(),
          fallback: choice() | nil
        }

  @doc "Creates an ordered selection candidate for `resolve/4`."
  @spec choice(String.t(), source()) :: choice()
  def choice(id, source) when is_binary(id) and source in @sources,
    do: %{id: id, source: source}

  @doc "Resolves an explicit request or, only when absent, the first configured fallback."
  @spec resolve(Capabilities.t(), Capabilities.kind(), choice() | nil, [choice() | nil]) ::
          {:ok, t()} | {:error, SelectionError.t()}
  def resolve(capabilities, kind, requested, fallbacks \\ [])

  def resolve(%Capabilities{} = capabilities, kind, nil, fallbacks) when is_list(fallbacks) do
    case Enum.find(fallbacks, &(!is_nil(&1))) do
      nil ->
        {:error,
         SelectionError.build(:selection_required,
           kind: kind,
           runner_id: capabilities.runner_id,
           available: [],
           details: %{}
         )}

      fallback ->
        with {:ok, choice} <- validate_choice(capabilities, kind, fallback),
             {:ok, effective} <-
               Capabilities.validate_selection(capabilities, kind, choice.id) do
          {:ok,
           %__MODULE__{
             kind: kind,
             requested: nil,
             effective: effective,
             source: choice.source,
             fallback: choice
           }}
        end
    end
  end

  def resolve(%Capabilities{} = capabilities, kind, requested, _fallbacks) do
    with {:ok, choice} <- validate_choice(capabilities, kind, requested),
         {:ok, effective} <- Capabilities.validate_selection(capabilities, kind, choice.id) do
      {:ok,
       %__MODULE__{
         kind: kind,
         requested: choice,
         effective: effective,
         source: choice.source,
         fallback: nil
       }}
    end
  end

  @doc "Returns the exact provider value for the owning adapter, without normalization."
  @spec provider_value(t()) :: term()
  def provider_value(%__MODULE__{effective: effective}), do: effective.provider_value

  defp validate_choice(_capabilities, _kind, %{id: id, source: source} = choice)
       when is_binary(id) and source in @sources,
       do: {:ok, choice}

  defp validate_choice(capabilities, kind, value) do
    {:error,
     SelectionError.build(:invalid_selection,
       kind: kind,
       runner_id: capabilities.runner_id,
       requested: nil,
       available: [],
       details: %{value: value}
     )}
  end
end
