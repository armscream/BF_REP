# BF_REP v0.0.1 - Bifrost Replication Module

BF_REP provides the replication framework for Bifrost Engine, it is intended to be used in conjunction with BF_ECS and BF_ENET which is the backend for the netcode (may be a module, or more likely an extension to this module).

## Installation

- To install BF_REP, simply clone the repository into your project's `modules` directory.
- In your project's directory, run ./rune manifest to generate a manifest file for this module, if you don't have one already.
- Add the following to your project's manifest file <project.toml> in the modules section:
[[modules]]
name = "BF_REP"
enabled = true
required = true
version = { major = 0, minor = 0, patch = 1 }
- Run ./rune run <DEBUG/RELEASE/EDITOR>

## Dependencies
- BF_DAG
- BF_ECS
- BF_ENet

## Features

- Adds RPCs and Events.
- Replication component that can be added to an Entity, and allows the programmer to define which of that entity's components should be replicated, and their replication policies. This allows for essentially drag-and-drop replication, which simplifies the entire process significantly over other Engine's APIs. Dirty component tracking is automatic and will be collected into a command buffer throughout the frame.
- Replication Systems will flush replication command buffers in the Post-Update phase into a single packet by default, but their is an option to set the rep policy to IMMEDIATE, which will send that packet within that frame, - only recommended for things that need to be the lowest latency: i.e: Firing a weapon.
- Interest-based replication using the chunk/cell-based spatialization system, and other defines as well, this reduces unnecessary packets.

## Current State

- v0.0.1: BF_REP core, chunk subscription, prediction/reconciliation/lag
  compensation, terrain deformation networking and the BF_ENet transport bridge
  are wired into the engine process:
  - `Interest.odin`: allocation-free geometric interest update, chunk
    subscription state machine, client/ chunk indexes and per-chunk dirty index.
  - `Chunk_Protocol.odin` + `Chunk_Subscription.odin`: request/grant/snapshot
    pagination with hash verification, epoch resync, bit-packed deltas with
    acked baselines, per-client byte budgets and adaptive delta cadence.
  - `Wire.odin`: compact wire codec for `Chunk_Request`, chunk acks/interest,
    `Chunk_Server_Message` (control/snapshot/delta) and `Rep_Packet`.
  - `Net_Session.odin`: BF_ENet server/client sessions that map connections to
    `Client_ID`s, route requests/acks/interest into the server state machines,
    drain chunk outboxes and `Rep_Server` packets onto the wire, apply received
    messages through the normal receive path, and ack deltas. Supports the
    LOCAL loopback client path without sockets.
  - `Session.odin`: `BF_REP.Session` service + `.PostUpdate` game-domain
    `BF_REP.SessionTick` system. On the first game frame it autostarts a
    HEADLESS server (server builds) or LOCAL listen server with a loopback
    host client (game builds), registering `Rep_Component` and the Transform
    codec on the engine ECS world and ticking at a fixed 60 Hz.
  - `Interpolation.odin`: client snapshot interpolation.
  - `Prediction.odin`: fixed-tick quantized input commands with last-N
    redundancy, shared deterministic mover hook, server-authoritative input
    application/validation, per-sequence prediction ring, rewind/replay on
    owned-state mismatch and fixed-window visual smoothing; `Rep_Packet`
    snapshots carry last processed input seq and quantized owned state.
  - `Lag_Compensation.odin`: server tick history, interpolation to client
    time, temporary other-entity rewind for instant traces with exact restore
    and optional deterministic physics world snapshot hooks.
  - `Wire.odin`/`Net_Session.odin`: `Input_Packet` wire kind, prediction
    snapshot records, client input send and prediction reconcile on received
    `Rep_Packet`.
  - `Chunk_Subscription.odin`: prediction aborts on chunk release and epoch
    changes; terrain page checkpoints ride chunk snapshot streams and command
    batches/checkpoint resends share the chunk outbox and byte budget.
  - `Terrain_Deform.odin`: quantized brush command batches coalesced per
    client/region/tick, reliable-ordered scoped to chunk subscribers, per-page
    i16 delta checkpoints with sequence, periodic checkpoint resends,
    compaction that persists pages and bumps chunk epochs, and per-client
    deformation budgets that drop cosmetic dabs first.
  - `Replay.odin`: deterministic replay recorder/player for ticks, input
    packets and terrain brush commands (versioned little-endian log reusing the
    wire codecs), plus FNV-1a state digests for replicated world state,
    prediction authority and terrain deformation pages. `Metrics.odin` records
    gather/serialize timings, wire bytes and per-client peak bandwidth with a
    budget check used by tests and CI.
  - Hardening: finite/range validation for brush commands and checkpoints in
    `Terrain_Deform.odin`, NaN/Inf guards in quantization, deterministic fuzzing
    of all wire/terrain/replay decoders and brush argument combinations, and
    soak tests for latency/loss prediction rollback, terrain compaction and
    restart/persistence, and network migration/reconnect under faults.
  - Tests: `tests_rep_core.odin`, `tests_chunk_subscription.odin`,
    `tests_interest_streamer.odin`, `tests_net_session.odin`,
    `tests_prediction.odin`, `tests_terrain_deform.odin` and
    `tests_hardening.odin` (50 green).

## License

- Just as all Core Modules, this module inherets Bifrost Engine's licensing agreement.