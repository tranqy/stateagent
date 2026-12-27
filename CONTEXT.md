# Stateagent

An event-sourced agent runtime: supervised agent sessions over an append-only event spine, with an Observatory web UI as the window onto it.

## Language

### Personas & orchestration

**Persona**:
A persisted, named agent template — prompt content plus a composition flag (`:layer` onto the harness default, or `:replace` it) and default constraints (tool allowlist, permission mode). Optional at session start: a session has one or it doesn't. A session snapshots its persona at start; persona edits never affect running sessions. An explicit per-call system-prompt override outranks the persona.
_Avoid_: template, fixture, profile

**Orchestration pattern**:
The knob that decides how an agent drives other agents — autonomous delegator, prompt-feeder, serial pipeline. Its own axis, independent of persona.
_Avoid_: mode (overloaded with delegation modes), strategy

**Prompt-feeder**:
An orchestration pattern where a dispatch emits a human-relayable prompt block instead of launching a child session. A mode of the delegation machine, not a persona behavior.
_Avoid_: relay, PM mode

**Serial pipeline**:
An orchestration pattern where child sessions run in a chain, each receiving the previous child's output.
_Avoid_: workflow, chain (as a noun)
