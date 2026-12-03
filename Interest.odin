// Engine/src/Modules/BF_REP/Interest.odin
//
// Server-side chunk-based interest management.
//
//   - Reuses the same world chunks the renderer extraction consumes
//     (BF_ECS `Chunk_Index` + `Chunk_State.Replicated`) for server
//     replication / interest management. No second ECS, no replication
//     DAG, no per-component metadata.
//   - Interest = `client_position` -> focused `Chunk_ID`
//               + `interest_radius`
//               -> set of `Chunk_ID`s the client should see
//               -> replicated entities (= entities in those chunks).
//
// This file is the data plane. It does not own sockets, does not
// write network packets, and does not push components through any
// serializer. A future BF_ENet extension / network layer reads
// the per-tick delta events (`added_chunks`, `removed_chunks`,
// `added_entities`, `removed_entities`) and turns them into wire
// traffic.
//
// Pipeline:
//
//   client tick:
//     1. server updates each client's position / radius
//     2. interest_manager_update(world, tick)
//          - reads world.chunk_index (state = .Replicated)
//          - intersects chunks against client spheres
//          - diffs against previous interested set
//          - resolves newly-added chunks -> replicated entities
//          - emits per-tick delta events
//     3. network layer drains delta events into packets
//     4. client receives packets -> world state replicated

package BF_REP

import "base:runtime"
import "core:math"
import mth "../../Core/BF_Math"
import ECS "../BF_ECS"

// ============================================================================
// Settings
// ============================================================================

// Hard cap on simultaneously tracked clients. The interest manager
// is a pure data structure with O(clients) work per update, so a
// small fixed upper bound is fine for v1. Callers that need more
// should scale the manager (multiple worlds / shards) rather than
// raise this.
DEFAULT_INTEREST_MANAGER_CLIENT_CAPACITY :: 256

Interest_Manager_Settings :: struct {
	// Maximum number of clients tracked by this manager. A non-
	// positive value picks DEFAULT_INTEREST_MANAGER_CLIENT_CAPACITY.
	client_capacity:     int,
	// Default interest radius for clients that don't override it
	// via interest_manager_set_radius. 0 means "not interested in
	// anything" (the manager still tracks the client, but the
	// intersected chunk set is empty until a positive radius is
	// supplied).
	default_radius:      f32,
	// Initial dense capacity for the per-tick delta event slices.
	// The manager grows these on demand; this is just a hint.
	initial_event_cap:    int,
}

INTEREST_MANAGER_DEFAULT_SETTINGS :: Interest_Manager_Settings {
	client_capacity  = DEFAULT_INTEREST_MANAGER_CLIENT_CAPACITY,
	default_radius   = 0,
	initial_event_cap = 32,
}

// ============================================================================
// Errors
// ============================================================================

Interest_Error :: enum {
	None,
	Bad_Input,        // nil manager / world / id
	No_World,         // world chunk index not initialized
	Full,             // client registry at capacity
	Not_Found,        // client id not registered
	Already_Exists,   // client id already registered
}

// ============================================================================
// Per-client replication state
// ============================================================================

// Server-side view of a single connected client. Mirrors the
// `Rep_Client` shape already declared in REP_Core.odin but adds
// the data the interest manager owns (focused chunk, intersected
// chunks, replicated entity set, last-seen tick).
Client_Interest_Record :: struct {
	client_ID:        Client_ID,
	// Client state, owned by the caller; the manager keeps a
	// reference for convenience (read-only). Lifetime is managed
	// by the caller; the manager does not free it.
	state:            ^Rep_Client,
	// Cached last position / radius (drives interest derivation).
	position:         mth.Vec3,
	radius:           f32,
	// Chunk the client's position currently maps to. Derived
	// from `position` at update time; CHUNK_INVALID if the grid
	// is disabled or the position maps to the origin cell.
	focused_chunk:    ECS.Chunk_ID,
	// Chunks the client is currently interested in. Cleared and
	// rebuilt every update tick.
	interested_chunks: [dynamic]ECS.Chunk_ID,
	// Entities the client should replicate, derived from the
	// interested chunk set. Cleared and rebuilt every update tick.
	interested_entities: [dynamic]Entity_Interest,
	// Last tick at which `update` was called for this client. 0
	// means "never updated".
	last_update_tick:  u64,
}

// Per-entity replication target for one client. The interesting
// fields the network layer needs are the chunk (so it knows which
// payload batch this entity belongs to) and the per-entity
// state from `REP_Core.odin`.
Entity_Interest :: struct {
	entity:           ECS.Entity,
	chunk:            ECS.Chunk_ID,
	known:            bool,
	initialized:      bool,
	last_sent_tick:   u64,
}

// ============================================================================
// Delta events (per-update, drained by the network layer)
// ============================================================================

// Chunk that became newly interested this tick for the given client.
Chunk_Interest_Event :: struct {
	client_ID: Client_ID,
	chunk:     ECS.Chunk_ID,
}

// Chunk that dropped out of interest this tick for the given client.
Chunk_Loss_Event :: struct {
	client_ID: Client_ID,
	chunk:     ECS.Chunk_ID,
}

// Entity that became newly replicated this tick for the given client.
Entity_Interest_Event :: struct {
	client_ID: Client_ID,
	entity:    ECS.Entity,
	chunk:     ECS.Chunk_ID,
}

// Entity that dropped out of interest this tick for the given client.
Entity_Loss_Event :: struct {
	client_ID: Client_ID,
	entity:    ECS.Entity,
	chunk:     ECS.Chunk_ID,
}

// ============================================================================
// Interest Manager
// ============================================================================

Interest_Manager :: struct {
	allocator:        runtime.Allocator,
	settings:         Interest_Manager_Settings,
	world:            ^ECS.World,
	// client_ID -> Client_Interest_Record dense index into `clients`.
	client_by_id:     map[Client_ID]int,
	clients:          [dynamic]Client_Interest_Record,
	// Per-tick delta events. Allocated lazily, drained / cleared by
	// the caller after each update via `interest_manager_clear_events`.
	added_chunks:     [dynamic]Chunk_Interest_Event,
	removed_chunks:   [dynamic]Chunk_Loss_Event,
	added_entities:   [dynamic]Entity_Interest_Event,
	removed_entities: [dynamic]Entity_Loss_Event,
	// Tick of the most recent successful update. 0 means "no
	// update has been performed yet".
	current_tick:     u64,
}

// ============================================================================
// Init / destroy
// ============================================================================

interest_manager_init :: proc(
	manager: ^Interest_Manager,
	world: ^ECS.World,
	settings: Interest_Manager_Settings = INTEREST_MANAGER_DEFAULT_SETTINGS,
	allocator: runtime.Allocator = context.allocator,
) -> bool {
	if manager == nil do return false
	if world == nil do return false
	if ECS.world_chunk_index(world) == nil do return false

	cap := settings.client_capacity
	if cap <= 0 do cap = DEFAULT_INTEREST_MANAGER_CLIENT_CAPACITY
	if cap < 0 do cap = 0

	ev_cap := settings.initial_event_cap
	if ev_cap < 0 do ev_cap = 0

	manager^ = {}
	manager.allocator = allocator
	manager.settings  = Interest_Manager_Settings {
		client_capacity  = cap,
		default_radius   = settings.default_radius,
		initial_event_cap = ev_cap,
	}
	manager.world         = world
	manager.client_by_id  = make(map[Client_ID]int, allocator)
	manager.clients       = make([dynamic]Client_Interest_Record, 0, cap, allocator)
	manager.added_chunks     = make([dynamic]Chunk_Interest_Event,  0, ev_cap, allocator)
	manager.removed_chunks   = make([dynamic]Chunk_Loss_Event,      0, ev_cap, allocator)
	manager.added_entities   = make([dynamic]Entity_Interest_Event, 0, ev_cap, allocator)
	manager.removed_entities = make([dynamic]Entity_Loss_Event,     0, ev_cap, allocator)
	manager.current_tick = 0
	return true
}

interest_manager_destroy :: proc(manager: ^Interest_Manager) {
	if manager == nil do return
	for &rec in manager.clients {
		delete(rec.interested_chunks)
		delete(rec.interested_entities)
	}
	delete(manager.clients)
	delete(manager.client_by_id)
	delete(manager.added_chunks)
	delete(manager.removed_chunks)
	delete(manager.added_entities)
	delete(manager.removed_entities)
	manager^ = {}
}

interest_manager_is_valid :: #force_inline proc(manager: ^Interest_Manager) -> bool {
	if manager == nil do return false
	if manager.world == nil do return false
	if manager.allocator.procedure == nil do return false
	return true
}

// ============================================================================
// Client registry
// ============================================================================

// Register a new client with the manager. Optional `state` pointer
// is stored (not freed) for the caller's convenience. The initial
// position is the origin; the radius is `settings.default_radius`
// (0 by default, which means "not interested" until the caller
// updates it).
interest_manager_register_client :: proc(
	manager: ^Interest_Manager,
	id: Client_ID,
	state: ^Rep_Client = nil,
) -> Interest_Error {
	if !interest_manager_is_valid(manager) do return .Bad_Input
	if id == Client_ID(0) do return .Bad_Input
	if id in manager.client_by_id do return .Already_Exists
	if len(manager.clients) >= manager.settings.client_capacity do return .Full

	dense := len(manager.clients)
	append(
		&manager.clients,
		Client_Interest_Record {
			client_ID           = id,
			state               = state,
			position            = {},
			radius              = manager.settings.default_radius,
			focused_chunk       = ECS.CHUNK_INVALID,
			interested_chunks   = make(
				[dynamic]ECS.Chunk_ID,
				0,
				8,
				manager.allocator,
			),
			interested_entities = make(
				[dynamic]Entity_Interest,
				0,
				16,
				manager.allocator,
			),
			last_update_tick    = 0,
		},
	)
	manager.client_by_id[id] = dense
	return .None
}

// Drop a client and free its per-client slices. The `Rep_Client`
// pointer is left to the caller.
interest_manager_unregister_client :: proc(
	manager: ^Interest_Manager,
	id: Client_ID,
) -> Interest_Error {
	if !interest_manager_is_valid(manager) do return .Bad_Input
	dense, ok := manager.client_by_id[id]
	if !ok do return .Not_Found

	rec := &manager.clients[dense]
	delete(rec.interested_chunks)
	delete(rec.interested_entities)

	last := len(manager.clients) - 1
	if dense != last {
		manager.clients[dense] = manager.clients[last]
		manager.client_by_id[manager.clients[dense].client_ID] = dense
	}
	pop(&manager.clients)
	delete_key(&manager.client_by_id, id)
	return .None
}

interest_manager_has_client :: #force_inline proc(
	manager: ^Interest_Manager,
	id: Client_ID,
) -> bool {
	if !interest_manager_is_valid(manager) do return false
	_, ok := manager.client_by_id[id]
	return ok
}

interest_manager_client_count :: #force_inline proc(manager: ^Interest_Manager) -> int {
	if !interest_manager_is_valid(manager) do return 0
	return len(manager.clients)
}

// Lookup a client record by id. Pointer stays valid until the
// client is unregistered.
interest_manager_find_client :: proc(
	manager: ^Interest_Manager,
	id: Client_ID,
) -> ^Client_Interest_Record {
	if !interest_manager_is_valid(manager) do return nil
	dense, ok := manager.client_by_id[id]
	if !ok do return nil
	return &manager.clients[dense]
}

// Per-client mutation

interest_manager_set_position :: proc(
	manager: ^Interest_Manager,
	id: Client_ID,
	position: mth.Vec3,
) -> Interest_Error {
	rec := interest_manager_find_client(manager, id)
	if rec == nil do return .Not_Found
	rec.position = position
	return .None
}

interest_manager_set_radius :: proc(
	manager: ^Interest_Manager,
	id: Client_ID,
	radius: f32,
) -> Interest_Error {
	if radius < 0 do return .Bad_Input
	rec := interest_manager_find_client(manager, id)
	if rec == nil do return .Not_Found
	rec.radius = radius
	return .None
}

// Update

// Recompute every client's interested chunk + entity set against
// the world's current chunks. Emits delta events for the network
// layer. `tick` is stored on each client (used to seed per-entity
// `last_sent_tick` and to gate callers that want per-tick throttling).
interest_manager_update :: proc(
	manager: ^Interest_Manager,
	tick: u64,
) -> Interest_Error {
	if !interest_manager_is_valid(manager) do return .Bad_Input

	// Clear any leftover events from a previous frame. This is a
	// safety net; the network layer is expected to drain + clear
	// events explicitly via `interest_manager_clear_events` after
	// consuming them, but a missed drain must not leak the prior
	// tick's delta into the new one.
	clear(&manager.added_chunks)
	clear(&manager.removed_chunks)
	clear(&manager.added_entities)
	clear(&manager.removed_entities)

	manager.current_tick = tick

	idx := ECS.world_chunk_index(manager.world)
	if idx == nil do return .No_World

	// Snapshot the replicated chunk set once per update tick. The
	// snapshot stays valid for the duration of the update because
	// callers that mutate the chunk index are expected to do so
	// *outside* the interest manager's update call.
	chunk_size := idx.settings.chunk_size
	replicated_chunks := ECS.chunk_index_collect_state(idx, .Replicated)
	defer delete(replicated_chunks)

	for &rec in manager.clients {
		interest_update_client(manager, &rec, replicated_chunks, chunk_size, tick)
	}
	return .None
}

// ============================================================================
// Per-client helpers
// ============================================================================

@(private = "file")
interest_update_client :: proc(
	manager: ^Interest_Manager,
	rec: ^Client_Interest_Record,
	replicated_chunks: []ECS.Chunk_ID,
	chunk_size: f32,
	tick: u64,
) {
	rec.focused_chunk    = ECS.chunk_calculate_from_position(rec.position, chunk_size)
	rec.last_update_tick = tick

	// Snapshot the prior tick's sets so we can diff against them
	// without aliasing the live slices. Both prior slices are owned
	// exclusively by this procedure from here on and freed via
	// defer-delete at the end.
	prev_chunks := rec.interested_chunks
	rec.interested_chunks = make(
		[dynamic]ECS.Chunk_ID,
		0,
		len(prev_chunks),
		manager.allocator,
	)
	defer delete(prev_chunks)

	prev_entities := rec.interested_entities
	rec.interested_entities = make(
		[dynamic]Entity_Interest,
		0,
		len(prev_entities),
		manager.allocator,
	)
	defer delete(prev_entities)

	prev_was_in: map[ECS.Chunk_ID]bool
	defer delete(prev_was_in)
	for c in prev_chunks do prev_was_in[c] = true

	// Build a lookup of which entities we were replicating last tick
	// so we can decide which ones to drop.
	prev_entity_was: map[ECS.Entity]bool
	defer delete(prev_entity_was)
	for ei in prev_entities do prev_entity_was[ei.entity] = true

	// Intersect replicated chunks against the client's sphere.
	r2 := rec.radius * rec.radius
	for cid in replicated_chunks {
		if !chunk_intersects_sphere(cid, chunk_size, rec.position, r2) do continue

		append(&rec.interested_chunks, cid)

		if !prev_was_in[cid] {
			append(&manager.added_chunks, Chunk_Interest_Event {
				client_ID = rec.client_ID,
				chunk     = cid,
			})
		}

		// Pull entities for this chunk. They become newly replicated
		// entities for this client unless they were already replicated
		// via a chunk that we kept interest in from the previous tick.
		entities := ECS.chunk_index_chunk_entities(
			ECS.world_chunk_index(manager.world),
			cid,
		)
		for entity in entities {
			// Avoid duplicates: an entity could in principle be
			// membered to two chunks (cross-boundary race), in which
			// case the chunk_index_set_entity_chunk helper would
			// have moved it; we still defend here.
			already := false
			for ei in rec.interested_entities {
				if ei.entity == entity {
					already = true
					break
				}
			}
			if already do continue

			was_known := prev_entity_was[entity]
			// `last_sent_tick` records the tick in which the interest
			// manager last observed this entity in the client's interest
			// set. The network layer overwrites it once it has actually
			// transmitted the entity state.
			append(
				&rec.interested_entities,
				Entity_Interest {
					entity         = entity,
					chunk          = cid,
					known          = was_known,
					initialized    = was_known,
					last_sent_tick = tick,
				},
			)

			if !was_known {
				append(&manager.added_entities, Entity_Interest_Event {
					client_ID = rec.client_ID,
					entity    = entity,
					chunk     = cid,
				})
			}
		}
	}

	// Anything previously in the interested-chunk list that we
	// didn't re-add this tick is dropped. Each drop produces a
	// removed-chunk event plus per-entity removed-entity events
	// for the entities we were tracking.
	for prev_cid in prev_chunks {
		still_in := false
		for cid in rec.interested_chunks {
			if cid == prev_cid {
				still_in = true
				break
			}
		}
		if still_in do continue

		append(&manager.removed_chunks, Chunk_Loss_Event {
			client_ID = rec.client_ID,
			chunk     = prev_cid,
		})
	}

	// Entity-level removal: anything we were replicating last tick
	// that no longer appears in the new interested set is dropped.
	for ei in prev_entities {
		still_in := false
		for cur in rec.interested_entities {
			if cur.entity == ei.entity {
				still_in = true
				break
			}
		}
		if still_in do continue
		append(&manager.removed_entities, Entity_Loss_Event {
			client_ID = rec.client_ID,
			entity    = ei.entity,
			chunk     = ei.chunk,
		})
	}
}

// Sphere-vs-chunk test using the chunk's bounding sphere.
// chunk_size must be > 0; r2 is the squared radius (caller
// precomputes it).
@(private = "file")
chunk_intersects_sphere :: proc(
	id: ECS.Chunk_ID,
	chunk_size: f32,
	center: mth.Vec3,
	r2: f32,
) -> bool {
	if chunk_size <= 0 do return false
	if r2 <= 0 do return false

	bounds := ECS.chunk_calculate_bounds(id, chunk_size)
	// Closest point on the AABB to the sphere center. If that point
	// lies within the sphere (squared distance <= squared radius),
	// the chunk intersects.
	closest := mth.Vec3 {
		math.clamp(center.x, bounds.min.x, bounds.max.x),
		math.clamp(center.y, bounds.min.y, bounds.max.y),
		math.clamp(center.z, bounds.min.z, bounds.max.z),
	}
	dx := center.x - closest.x
	dy := center.y - closest.y
	dz := center.z - closest.z
	d2 := dx * dx + dy * dy + dz * dz
	return d2 <= r2
}

// Event accessors

// Clear the per-tick delta events. Call after the network layer
// has finished consuming them.
interest_manager_clear_events :: proc(manager: ^Interest_Manager) {
	if manager == nil do return
	clear(&manager.added_chunks)
	clear(&manager.removed_chunks)
	clear(&manager.added_entities)
	clear(&manager.removed_entities)
}

interest_manager_added_chunks :: #force_inline proc(
	manager: ^Interest_Manager,
) -> []Chunk_Interest_Event {
	if manager == nil do return nil
	return manager.added_chunks[:]
}

interest_manager_removed_chunks :: #force_inline proc(
	manager: ^Interest_Manager,
) -> []Chunk_Loss_Event {
	if manager == nil do return nil
	return manager.removed_chunks[:]
}

interest_manager_added_entities :: #force_inline proc(
	manager: ^Interest_Manager,
) -> []Entity_Interest_Event {
	if manager == nil do return nil
	return manager.added_entities[:]
}

interest_manager_removed_entities :: #force_inline proc(
	manager: ^Interest_Manager,
) -> []Entity_Loss_Event {
	if manager == nil do return nil
	return manager.removed_entities[:]
}

interest_manager_current_tick :: #force_inline proc(
	manager: ^Interest_Manager,
) -> u64 {
	if manager == nil do return 0
	return manager.current_tick
}

// Per-client read-only accessors (for tests / debug UI)

interest_manager_client_interested_chunks :: proc(
	manager: ^Interest_Manager,
	id: Client_ID,
) -> []ECS.Chunk_ID {
	rec := interest_manager_find_client(manager, id)
	if rec == nil do return nil
	return rec.interested_chunks[:]
}

interest_manager_client_focused_chunk :: #force_inline proc(
	manager: ^Interest_Manager,
	id: Client_ID,
) -> ECS.Chunk_ID {
	rec := interest_manager_find_client(manager, id)
	if rec == nil do return ECS.CHUNK_INVALID
	return rec.focused_chunk
}

interest_manager_client_interested_entities :: proc(
	manager: ^Interest_Manager,
	id: Client_ID,
) -> []Entity_Interest {
	rec := interest_manager_find_client(manager, id)
	if rec == nil do return nil
	return rec.interested_entities[:]
}

// Iteration

Client_Visit_Proc :: proc(rec: ^Client_Interest_Record, user_data: rawptr) -> bool

interest_manager_for_each_client :: proc(
	manager: ^Interest_Manager,
	visit: Client_Visit_Proc,
	user_data: rawptr = nil,
) -> bool {
	if !interest_manager_is_valid(manager) || visit == nil do return false
	for &rec in manager.clients {
		if !visit(&rec, user_data) do return false
	}
	return true
}