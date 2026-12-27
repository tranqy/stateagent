defmodule Stateagent.Agent.OrchestrationMode do
  @moduledoc """
  Prompt contracts and configuration defaults for orchestration modes.

  Version one deliberately changes prompt composition and delegation budget
  defaults only. Dispatch, child lifecycle, and failure handling remain owned
  by the existing delegation tool and lifecycle modules.

  A serial pipeline may declare its stage count with
  `:pipeline_stage_count`. When the operator did not set a `max_budget`
  ceiling, that count becomes the delegation budget. An explicit ceiling
  remains authoritative.
  """

  @type pattern :: :autonomous_delegator | :prompt_feeder | :serial_pipeline
  @type injection :: %{mode: :layer | :replace, prompt: String.t()}

  @doc "Appends the selected mode's behavioral contract to a resolved system prompt."
  @spec compose(String.t() | nil, pattern()) :: String.t() | nil
  def compose(nil, _pattern), do: nil
  def compose(prompt, :autonomous_delegator) when is_binary(prompt), do: prompt

  def compose(prompt, pattern) when is_binary(prompt) do
    case instructions(pattern) do
      nil -> prompt
      instructions -> prompt <> "\n\n" <> instructions
    end
  end

  @doc "Returns the prompt contract for a non-default orchestration mode."
  @spec instructions(pattern()) :: String.t() | nil
  def instructions(:autonomous_delegator), do: nil

  def instructions(:serial_pipeline) do
    """
    Orchestration mode: serial pipeline
    - Before dispatching, declare an ordered, finite stage list. Use its stage count as max_budget unless the operator configured a lower ceiling.
    - Run exactly one stage at a time. Give each child one bounded objective and expected output.
    - Use each completed stage's bounded result to condition the next stage's objective. Do not launch stages concurrently.
    - FAIL FAST: if a stage errors, stop the pipeline. Do not dispatch any remaining stages. Report the bounded error honestly together with the stages already completed.
    """
    |> String.trim()
  end

  def instructions(:prompt_feeder) do
    """
    Orchestration mode: prompt feeder
    - Treat each operator turn as initiation of one relay. Preserve the exact operator message verbatim; prefix only bounded relevant context when packaging the child objective.
    - Auto-dispatch exactly one one-shot child for the turn. Child tool use remains permission-gated.
    - Keep this strict rhythm: child terminal -> report -> idle. Relay one bounded child result to the operator, then stop.
    - If the child errors, report the error honestly. Do not retry or dispatch a replacement automatically.
    - `/mode` is a reserved local meta-command for switching or stopping the pattern. Do not relay it as child work.
    """
    |> String.trim()
  end

  @doc "Composes mode instructions into an external runner's persona injection channel."
  @spec runner_injection(keyword(), injection() | nil) :: injection() | nil
  def runner_injection(opts, persona_injection) when is_list(opts) do
    case Keyword.get(opts, :system) do
      false -> nil
      system when is_binary(system) -> nil
      _absent -> compose_injection(persona_injection, Keyword.get(opts, :orchestration_pattern))
    end
  end

  defp compose_injection(persona_injection, pattern) do
    case {persona_injection, instructions(pattern || :autonomous_delegator)} do
      {nil, nil} ->
        nil

      {nil, mode_prompt} ->
        %{mode: :layer, prompt: mode_prompt}

      {persona, nil} ->
        persona

      {%{mode: mode, prompt: persona_prompt}, mode_prompt} ->
        %{mode: mode, prompt: persona_prompt <> "\n\n" <> mode_prompt}
    end
  end

  @doc "Applies mode-specific delegation limits without overriding operator limits."
  @spec delegation_limits(pattern(), map(), term()) :: map()
  def delegation_limits(:serial_pipeline, limits, stage_count)
      when is_map(limits) and is_integer(stage_count) and stage_count > 0 do
    if Map.has_key?(limits, :max_budget) or Map.has_key?(limits, "max_budget") do
      limits
    else
      Map.put(limits, :max_budget, stage_count)
    end
  end

  def delegation_limits(_pattern, limits, _stage_count) when is_map(limits), do: limits
end
