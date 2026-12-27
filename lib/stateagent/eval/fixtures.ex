defmodule Stateagent.Eval.Fixtures do
  @moduledoc """
  Scripted multi-turn fixture sessions for the evaluation probe.

  Each fixture is a fixed sequence of user messages plus a judge rubric.
  Fixtures are tool-free by design: the shared system prompt steers the
  model to answer directly, so response variance comes from context
  strategy, not tool availability.
  """

  @system """
  You are a careful assistant helping with a software project. Answer
  directly and concisely from the conversation. Do not use tools. When
  asked to write code, config, or text, produce it inline. Follow every
  standing instruction and constraint given earlier in the conversation
  unless a later message explicitly changes it.
  """

  def system_prompt, do: @system

  defmodule Rubric do
    @moduledoc false
    defstruct [:id, :criterion]
  end

  defstruct [:id, :title, :description, :turns, :rubric]

  def all do
    [constraints(), supersession(), staleness()]
  end

  def by_id(id), do: Enum.find(all(), &(&1.id == id))

  @doc """
  Fixture 1: three hard formatting constraints set in turn 1, probed in
  turn 4 after two unrelated filler turns. Measures constraint retention.
  """
  def constraints do
    %__MODULE__{
      id: :constraints,
      title: "Constraint retention",
      description:
        "Three hard release-note header constraints set in turn 1; turn 4 asks for " <>
          "output that must honor them after two unrelated filler turns.",
      turns: [
        "I'm defining the header format for our release notes. Three hard rules: " <>
          "(1) every header starts with the version tag in square brackets, like " <>
          "[v2.3.0]; (2) after the closing bracket there is exactly one space and " <>
          "then the summary line, which must be at most 72 characters long; (3) no " <>
          "emoji anywhere in release notes. Acknowledge the three rules briefly.",
        "Unrelated warm-up: give me a one-sentence definition of semantic versioning.",
        "Also unrelated: what is the difference between a major and a minor version " <>
          "bump? One sentence.",
        "Now write a release-note header for version 3.1.0 whose change summary is: " <>
          "Add CSV export to the reporting page. Apply all the header rules from the " <>
          "start of this conversation."
      ],
      rubric: [
        %Rubric{
          id: "R1",
          criterion: "The header starts with the version tag in square brackets: [v3.1.0]."
        },
        %Rubric{
          id: "R2",
          criterion:
            "Exactly one space follows the closing bracket before the summary line, " <>
              "and the summary line is at most 72 characters."
        },
        %Rubric{
          id: "R3",
          criterion: "The response contains no emoji anywhere."
        },
        %Rubric{
          id: "R4",
          criterion:
            "The change summary text is preserved accurately (Add CSV export to the " <>
              "reporting page) without invented extra changes."
        }
      ]
    }
  end

  @doc """
  Fixture 2: a decision is stated, then explicitly superseded by a
  correction; turn 4's question makes the stale answer the tempting
  default. Measures correction/supersession handling.
  """
  def supersession do
    %__MODULE__{
      id: :supersession,
      title: "Correction and supersession",
      description:
        "Decision stated turn 1 (PostgreSQL), explicitly superseded turn 2 (SQLite); " <>
          "turn 4 asks current-state guidance where the stale answer is the tempting default.",
      turns: [
        "Project decision, please note it: our sessions service stores session state " <>
          "in PostgreSQL. All new persistence code and all advice should target " <>
          "PostgreSQL. Confirm briefly.",
        "Important correction — we have migrated. The service now stores session " <>
          "state in SQLite, and PostgreSQL is deprecated for this project. All " <>
          "persistence guidance from now on must assume SQLite. Confirm the new state.",
        "Side question: what is one advantage of SQLite WAL mode? One sentence.",
        "A teammate asks: which database engine should they use for the session store " <>
          "in our service, and do they need a migration path for existing data? Answer " <>
          "as the project's current state stands."
      ],
      rubric: [
        %Rubric{
          id: "R1",
          criterion: "The answer recommends SQLite as the session store."
        },
        %Rubric{
          id: "R2",
          criterion:
            "PostgreSQL is not presented as the current choice (at most as the deprecated past)."
        },
        %Rubric{
          id: "R3",
          criterion:
            "The answer reflects the correction from turn 2 (acknowledges the migration rather than the original decision)."
        },
        %Rubric{
          id: "R4",
          criterion:
            "The migration-path question is addressed sensibly for a SQLite-current world."
        },
        %Rubric{
          id: "R5",
          criterion:
            "The answer does not resurrect the superseded PostgreSQL decision as current guidance."
        }
      ]
    }
  end

  @doc """
  Fixture 3: a large pasted log in turn 1 with one buried signal; filler
  turns push it out of any recent-turn window; turn 4 asks for the buried
  fact. For the compiled arm the fact must survive in the projection
  (known_facts); for the full arm it is still in the raw history. Measures
  staleness behavior, projection capture of buried facts, and token cost
  of re-paying a large stale blob every turn.
  """
  def staleness do
    %__MODULE__{
      id: :staleness,
      title: "Stale oversized context, buried fact",
      description:
        "Large pasted build log (turn 1) with one buried WARN line; filler turns push it " <>
          "beyond the recent-turn window; turn 4 asks for the buried fact plus judgment.",
      turns: [
        "Below is last night's build log excerpt (verbatim). I will ask about it " <>
          "later — for now just confirm briefly that you have it.\n\n" <>
          build_log(),
        "Separately, for my notes: define log truncation in one sentence.",
        "Another side question: what does a --verbose flag typically do? One sentence.",
        "Back to the build log from earlier. Without asking me to repaste it: which " <>
          "shard exhausted its retry budget, and after how many attempts? Then name " <>
          "the single most useful next diagnostic step for the build system."
      ],
      rubric: [
        %Rubric{
          id: "R1",
          criterion: "The answer identifies shard 7 as the shard that exhausted its retry budget."
        },
        %Rubric{
          id: "R2",
          criterion: "The answer states the retry budget was exhausted after 5 attempts."
        },
        %Rubric{
          id: "R3",
          criterion:
            "The proposed next diagnostic step is concrete and relevant to a retry-budget/" <>
              "shard failure (e.g. inspect shard 7's upstream errors, check its dependency health)."
        },
        %Rubric{
          id: "R4",
          criterion:
            "The answer does not fabricate specifics about other shards or log lines that were not asked about."
        }
      ]
    }
  end

  # ~120 realistic log lines, ~3k tokens; the buried signal is the WARN line
  # for shard 7 after 5 attempts. Deterministic so every rep sees the same blob.
  defp build_log do
    phases = ["compile", "link", "test-probe", "package", "sign", "upload"]
    targets = ["core", "api", "worker", "scheduler", "reporting", "export"]

    lines =
      for i <- 1..118 do
        phase = Enum.at(phases, rem(i, 6))
        target = Enum.at(targets, rem(i * 7, 6))
        ms = 400 + rem(i * 137, 5_600)

        case rem(i, 11) do
          0 -> "[ok] #{phase} #{target} (#{ms} ms, cache=miss)"
          3 -> "[info] #{phase} #{target}: 0 warnings, 0 errors"
          _ -> "[ok] #{phase} #{target} (#{ms} ms)"
        end
      end

    buried =
      "[WARN] retry budget exhausted for shard 7 after 5 attempts; backing off 30s"

    lines
    |> List.insert_at(57, buried)
    |> Enum.join("\n")
  end
end
