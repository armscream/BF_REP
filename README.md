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

## Features

- Adds RPCs and Events.
- Replication component that can be added to an Entity, and allows the programmer to define which of that entity's components should be replicated, and their replication policies. This allows for essentially drag-and-drop replication, which simplifies the entire process significantly over other Engine's APIs. Dirty component tracking is automatic and will be collected into a command buffer throughout the frame.
- Replication Systems will flush replication command buffers in the Post-Update phase into a single packet by default, but their is an option to set the rep policy to IMMEDIATE, which will send that packet within that frame, - only recommended for things that need to be the lowest latency: i.e: Firing a weapon.
- Interest-based replication using the chunk/cell-based spatialization system, and other defines as well, this reduces unnecessary packets.

## Current State

- v0.0.1: server-side chunk-based interest management shipped.
  - See `Engine/src/Modules/BF_REP/Interest.odin` for the `Interest_Manager` data plane and `Engine/src/Modules/BF_REP/tests_interest.odin` for the 14-test suite (all green, zero leaks).
  - Rep_Rule / Rep_Serializer / RPCs are still stubbed; the network layer (BF_ENet extension) will drain the per-tick delta events and turn them into wire packets.

## License

- Just as all Core Modules, this module inherets Bifrost Engine's licensing agreement.