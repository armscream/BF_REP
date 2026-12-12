// BF_REP/REP_Core.odin
//
// Server-authoritative replication model. This file owns the data declarations:
// which components replicate (Rep_Component), when they are sent (Rep_Policy),
// who receives them (Rep_Ownership), and the per-field state used to drive the
// policies. Transport and snapshots are separate concerns.

package BF_REP

import ECS "../BF_ECS"
import ode "../BF_ECS/ode_ecs/src"

Network_Entity_ID :: distinct u64
Client_ID :: distinct u32

// The server is not a client, but uses this sentinel where an owner/recipient
// is required.
CLIENT_SERVER :: Client_ID(0)

// Two authoritative modes run the same simulation and replication path. Local
// adds a renderer and a loopback host client; headless has neither.
Server_Mode :: enum u8 {
	Headless,
	Local,
}

Rep_Serializer_ID :: distinct u32
Rep_Channel :: enum {
	Unreliable,
	Unreliable_Sequenced,
	Reliable,
	Reliable_Ordered,
}
Rep_State_Flags :: bit_set[Rep_State_Flag]
Rep_State_Flag :: enum u8 {
	Created,
	Destroyed,
	Owner_Changed,
	Dirty,
	Sleeping,
}

// Per-component dirty flags tracked by the replicator. Indexed parallel
// to the components listed in a Rep_Component.
Rep_Component_Dirty_Flags :: bit_set[Rep_Component_Dirty_Flag]
Rep_Component_Dirty_Flag :: enum u8 {
	None,
	Value,
	Structure,
	Ownership,
}

// ================================
// CHANGE POLICIES
// ================================

// Who may receive a replicated component.
Rep_Ownership :: enum u8 {
	All,       // every interested client
	Owner_Only, // only the owning client
	Skip_Owner, // every interested client except the owner
}

// When a replicated component is sent. Quantization is independent of this.
Rep_Change_Policy :: enum u8 {
	Static,     // sent once on spawn/epoch, then never
	Dormant,    // sent on change with a rate floor, then sleeps
	Continuous, // every snapshot tick
}

// Per-entity declaration of which components replicate and how. Fixed capacity
// keeps the component trivially storable in an ECS table.
REP_MAX_COMPONENTS :: 8

Rep_Entry :: struct {
	component:        ECS.Component_ID,
	ownership:        Rep_Ownership,
	policy:           Rep_Change_Policy,
	priority:         u8,
	channel:          Rep_Channel,
	// Minimum ticks between sends for Dormant. 0 means "every change".
	rate_floor_ticks: u32,
}

Rep_Component :: struct {
	count:   u8,
	entries: [REP_MAX_COMPONENTS]Rep_Entry,
}

rep_component_add :: proc(component: ^Rep_Component, entry: Rep_Entry) -> bool {
	if component == nil do return false
	if entry.component == ECS.COMPONENT_INVALID do return false
	if component.count >= REP_MAX_COMPONENTS do return false
	if rep_component_find(component, entry.component) != nil do return false
	component.entries[component.count] = entry
	component.count += 1
	return true
}

rep_component_find :: proc(
	component: ^Rep_Component,
	id: ECS.Component_ID,
) -> ^Rep_Entry {
	if component == nil do return nil
	for i in 0 ..< int(component.count) {
		if component.entries[i].component == id {
			return &component.entries[i]
		}
	}
	return nil
}

rep_component_remove :: proc(component: ^Rep_Component, id: ECS.Component_ID) -> bool {
	if component == nil do return false
	for i in 0 ..< int(component.count) {
		if component.entries[i].component != id do continue
		for j in i ..< int(component.count) - 1 {
			component.entries[j] = component.entries[j + 1]
		}
		component.count -= 1
		return true
	}
	return false
}

// Per-entry policy timing state, owned by the server and kept parallel to the
// entity's Rep_Component entries.
Rep_Send_State :: struct {
	last_sent_tick: u64,
	sent_once:      bool,
}

// rep_should_send decides whether one entry goes out this tick. `changed` is
// the ECS change-detection result for the component.
rep_should_send :: proc(
	policy: Rep_Change_Policy,
	state: ^Rep_Send_State,
	tick: u64,
	changed: bool,
	rate_floor_ticks: u32,
) -> bool {
	switch policy {
	case .Static:
		return state == nil || !state.sent_once
	case .Dormant:
		if !changed do return false
		if state == nil || !state.sent_once do return true
		return tick >= state.last_sent_tick + u64(rate_floor_ticks)
	case .Continuous:
		return true
	}
	return false
}

rep_mark_sent :: proc(state: ^Rep_Send_State, tick: u64) {
	if state == nil do return
	state.last_sent_tick = tick
	state.sent_once = true
}

// ================================
// CHANGE GATHER
// ================================

// One changed component selected for a client. `revision` is the ECS revision
// observed when the change was recorded, so a delta can be tagged against the
// baseline that produced it.
Rep_Change :: struct {
	entity:    ECS.Entity,
	component: ECS.Component_ID,
	revision:  ECS.Component_Revision,
	entry:     Rep_Entry,
}

Rep_Owner_Query :: proc(entity: ECS.Entity, user_data: rawptr) -> Client_ID

// rep_gather_changes turns ECS dirty keys into per-entry changes for one client.
// It reads `keys` (normally `world_revision_dirty`), filters by ownership and
// the entity's Rep_Component declaration, and appends to `out`. The caller
// clears the dirty set after every consumer has read it.
rep_gather_changes :: proc(
	world: ^ECS.World,
	table: ^ode.Table(Rep_Component),
	keys: []ECS.Revision_Key,
	client: Client_ID,
	owner_of: Rep_Owner_Query = nil,
	owner_data: rawptr = nil,
	out: ^[dynamic]Rep_Change,
) -> int {
	if world == nil || table == nil || out == nil do return 0

	count := 0
	for key in keys {
		if key.component == ECS.COMPONENT_INVALID do continue
		entity := ECS.Entity {
			ix  = key.entity_ix,
			gen = key.entity_gen,
		}
		component := ode.table__get_component_by_entity(table, entity)
		if component == nil do continue
		entry := rep_component_find(component, key.component)
		if entry == nil do continue

		owner := CLIENT_SERVER
		if owner_of != nil do owner = owner_of(entity, owner_data)
		if !rep_ownership_allows(entry.ownership, owner, client) do continue

		append(out, Rep_Change {
			entity    = entity,
			component = key.component,
			revision  = ECS.world_revision_get(world, entity, key.component),
			entry     = entry^,
		})
		count += 1
	}
	return count
}

rep_ownership_allows :: proc(ownership: Rep_Ownership, owner, client: Client_ID) -> bool {
	switch ownership {
	case .All:
		return true
	case .Owner_Only:
		return owner == client
	case .Skip_Owner:
		return owner != client
	}
	return false
}

// ================================
// STATE
// ================================

// ================================
// INTEREST MANAGEMENT
// ================================
Interest_State :: struct {
	distance_of_interest: f32,
	owned_components:     [dynamic]ECS.Component_ID,
	subscribed_channels:  [dynamic]Rep_Channel,
}

Rep_State :: struct {
	network_id: Network_Entity_ID,
	owner:      Client_ID,
	flags:      Rep_State_Flags,
	last_rep_tick: u32,
	priority:      u8,
}

// Per client rep state as concerned by the server.
Rep_Client :: struct {
	client_ID: Client_ID,
	interest:  Interest_State,
	entities:  [dynamic]Client_Rep_Entity,
}

// An entity representation that the client has. This is server-side code.
Client_Rep_Entity :: struct {
	entity: ECS.Entity,
	state:  Rep_Entity_State,
}

// State of the entity's replication traffic to the client.
Rep_Entity_State :: struct {
	known:          bool,
	initialized:    bool,
	last_sent_tick: u32,
	component_state: [dynamic]Rep_Component_Dirty_Flags,
}
