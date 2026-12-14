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
	// Maximum simultaneous chunk subscriptions per client. 0 = uncapped.
	max_subscriptions_per_client: int,
}

INTEREST_MANAGER_DEFAULT_SETTINGS :: Interest_Manager_Settings {
	client_capacity  = DEFAULT_INTEREST_MANAGER_CLIENT_CAPACITY,
	default_radius   = 0,
	initial_event_cap = 32,
	max_subscriptions_per_client = 64,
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
	Denied,           // server rejected the interest request
	Not_Subscribed,   // no subscription for (client, chunk)
	Too_Many,         // per-client subscription cap reached
	Stale_Epoch,      // chunk epoch no longer matches the subscription baseline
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
	// Previous-tick snapshots kept as reusable buffers so geometric interest
	// updates do not allocate in steady state.
	prev_chunks:         [dynamic]ECS.Chunk_ID,
	prev_entities:       [dynamic]Entity_Interest,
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
// Chunk subscriptions
// ============================================================================

Chunk_Subscription_State :: enum u8 {
	Requested,    // accepted, snapshot not yet started
	Snapshotting, // snapshot pages are being streamed
	Active,       // snapshot complete, deltas flowing
}

Chunk_Subscription_Key :: struct {
	client: Client_ID,
	chunk:  ECS.Chunk_ID,
}

Chunk_Subscription :: struct {
	client:             Client_ID,
	chunk:              ECS.Chunk_ID,
	state:              Chunk_Subscription_State,
	epoch:              ECS.Chunk_Epoch,
	request_seq:        u64,
	// Client-acknowledged delta baseline sequence; 0 is the snapshot baseline.
	acked_seq:          u64,
	// Next delta sequence the server will assign.
	next_seq:           u64,
	last_sent_seq:      u64,
	resync_generation:  u64,
	last_activity_tick: u64,
}

Interest_Subscribe_Result :: enum u8 {
	New,
	Duplicate,
	Resend_Snapshot,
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
	// Subscription state machine indexes: (client, chunk) -> subscription,
	// client -> chunks, chunk -> subscribers.
	subscriptions:        map[Chunk_Subscription_Key]^Chunk_Subscription,
	client_subscriptions: map[Client_ID][dynamic]ECS.Chunk_ID,
	chunk_subscribers:    map[ECS.Chunk_ID][dynamic]Client_ID,
	// Per-tick chunk -> dirty component keys, routed from ECS dirty keys.
	// Lists are cleared and reused every refresh to avoid allocations.
	chunk_dirty:          map[ECS.Chunk_ID][dynamic]ECS.Revision_Key,
	// Reusable scratch snapshot of the world's replicated chunks.
	replicated_chunks:    [dynamic]ECS.Chunk_ID,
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
		max_subscriptions_per_client = settings.max_subscriptions_per_client,
	}
	manager.world         = world
	manager.client_by_id  = make(map[Client_ID]int, allocator)
	manager.clients       = make([dynamic]Client_Interest_Record, 0, cap, allocator)
	manager.added_chunks     = make([dynamic]Chunk_Interest_Event,  0, ev_cap, allocator)
	manager.removed_chunks   = make([dynamic]Chunk_Loss_Event,      0, ev_cap, allocator)
	manager.added_entities   = make([dynamic]Entity_Interest_Event, 0, ev_cap, allocator)
	manager.removed_entities = make([dynamic]Entity_Loss_Event,     0, ev_cap, allocator)
	manager.subscriptions = make(map[Chunk_Subscription_Key]^Chunk_Subscription, allocator)
	manager.client_subscriptions = make(map[Client_ID][dynamic]ECS.Chunk_ID, allocator)
	manager.chunk_subscribers = make(map[ECS.Chunk_ID][dynamic]Client_ID, allocator)
	manager.chunk_dirty = make(map[ECS.Chunk_ID][dynamic]ECS.Revision_Key, allocator)
	manager.replicated_chunks = make([dynamic]ECS.Chunk_ID, 0, 64, allocator)
	manager.current_tick = 0
	return true
}

interest_manager_destroy :: proc(manager: ^Interest_Manager) {
	if manager == nil do return
	for &rec in manager.clients {
		delete(rec.interested_chunks)
		delete(rec.interested_entities)
		delete(rec.prev_chunks)
		delete(rec.prev_entities)
	}
	for client in manager.client_subscriptions {
		list := manager.client_subscriptions[client]
		delete(list)
	}
	for chunk in manager.chunk_subscribers {
		list := manager.chunk_subscribers[chunk]
		delete(list)
	}
	for chunk in manager.chunk_dirty {
		list := manager.chunk_dirty[chunk]
		delete(list)
	}
	for _, sub in manager.subscriptions {
		free(sub, manager.allocator)
	}
	delete(manager.clients)
	delete(manager.client_by_id)
	delete(manager.added_chunks)
	delete(manager.removed_chunks)
	delete(manager.added_entities)
	delete(manager.removed_entities)
	delete(manager.subscriptions)
	delete(manager.client_subscriptions)
	delete(manager.chunk_subscribers)
	delete(manager.chunk_dirty)
	delete(manager.replicated_chunks)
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
			prev_chunks         = make([dynamic]ECS.Chunk_ID, 0, 8, manager.allocator),
			prev_entities       = make([dynamic]Entity_Interest, 0, 16, manager.allocator),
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

	// Release subscriptions before dropping the client record so the indexes
	// stay consistent.
	if chunks, has := manager.client_subscriptions[id]; has {
		for len(chunks) > 0 {
			interest_manager_release_chunk(manager, id, chunks[len(chunks) - 1])
			chunks = manager.client_subscriptions[id]
		}
	}
	if list, has := manager.client_subscriptions[id]; has {
		delete(list)
		delete_key(&manager.client_subscriptions, id)
	}

	rec := &manager.clients[dense]
	delete(rec.interested_chunks)
	delete(rec.interested_entities)
	delete(rec.prev_chunks)
	delete(rec.prev_entities)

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

	// Snapshot the replicated chunk set once per update tick into a reused
	// buffer. The snapshot stays valid for the duration of the update because
	// callers that mutate the chunk index are expected to do so *outside* the
	// interest manager's update call.
	chunk_size := idx.settings.chunk_size
	clear(&manager.replicated_chunks)
	for &rt in idx.runtimes {
		if .Replicated in rt.states do append(&manager.replicated_chunks, rt.id)
	}
	replicated_chunks := manager.replicated_chunks[:]

	for &rec in manager.clients {
		interest_update_client(manager, &rec, replicated_chunks, chunk_size, tick)
	}
	return .None
}

// ============================================================================
// Subscription state machine / indexes
// ============================================================================

interest_manager_find_subscription :: proc(
	manager: ^Interest_Manager,
	client: Client_ID,
	chunk: ECS.Chunk_ID,
) -> ^Chunk_Subscription {
	if !interest_manager_is_valid(manager) || chunk == ECS.CHUNK_INVALID do return nil
	key := Chunk_Subscription_Key{client = client, chunk = chunk}
	sub, ok := manager.subscriptions[key]
	if !ok do return nil
	return sub
}

interest_manager_subscribe_chunk :: proc(
	manager: ^Interest_Manager,
	client: Client_ID,
	chunk: ECS.Chunk_ID,
	current_epoch: ECS.Chunk_Epoch,
	epoch_hint: ECS.Chunk_Epoch,
	seq: u64,
) -> (result: Interest_Subscribe_Result, err: Interest_Error) {
	if !interest_manager_is_valid(manager) do return .Duplicate, .Bad_Input
	if chunk == ECS.CHUNK_INVALID || current_epoch == ECS.CHUNK_EPOCH_NONE {
		return .Duplicate, .Bad_Input
	}
	if _, has_client := manager.client_by_id[client]; !has_client {
		return .Duplicate, .Not_Found
	}

	key := Chunk_Subscription_Key{client = client, chunk = chunk}
	if existing := interest_manager_find_subscription(manager, client, chunk); existing != nil {
		stale_hint := epoch_hint != ECS.CHUNK_EPOCH_NONE && epoch_hint != current_epoch
		stale_sub := existing.epoch != current_epoch
		if stale_hint || stale_sub {
			existing.state = .Requested
			existing.epoch = current_epoch
			existing.request_seq = seq
			existing.acked_seq = 0
			existing.next_seq = 0
			existing.last_sent_seq = 0
			existing.resync_generation += 1
			return .Resend_Snapshot, .None
		}
		existing.request_seq = seq
		return .Duplicate, .None
	}

	if manager.settings.max_subscriptions_per_client > 0 {
		client_chunks := manager.client_subscriptions[client]
		if len(client_chunks) >= manager.settings.max_subscriptions_per_client {
			return .Duplicate, .Too_Many
		}
	}

	sub := new(Chunk_Subscription, manager.allocator)
	sub^ = Chunk_Subscription {
		client             = client,
		chunk              = chunk,
		state              = .Requested,
		epoch              = current_epoch,
		request_seq        = seq,
		resync_generation  = 1,
		last_activity_tick = manager.current_tick,
	}
	manager.subscriptions[key] = sub

	client_chunks := manager.client_subscriptions[client]
	if cap(client_chunks) == 0 {
		client_chunks = make([dynamic]ECS.Chunk_ID, 0, 8, manager.allocator)
	}
	append(&client_chunks, chunk)
	manager.client_subscriptions[client] = client_chunks

	subscribers := manager.chunk_subscribers[chunk]
	if cap(subscribers) == 0 {
		subscribers = make([dynamic]Client_ID, 0, 8, manager.allocator)
	}
	append(&subscribers, client)
	manager.chunk_subscribers[chunk] = subscribers
	return .New, .None
}

interest_manager_subscription_begin_snapshot :: proc(
	manager: ^Interest_Manager,
	client: Client_ID,
	chunk: ECS.Chunk_ID,
	epoch: ECS.Chunk_Epoch,
) -> bool {
	sub := interest_manager_find_subscription(manager, client, chunk)
	if sub == nil do return false
	sub.state = .Snapshotting
	sub.epoch = epoch
	sub.acked_seq = 0
	sub.next_seq = 0
	sub.last_sent_seq = 0
	sub.resync_generation += 1
	sub.last_activity_tick = manager.current_tick
	return true
}

interest_manager_subscription_activate :: proc(
	manager: ^Interest_Manager,
	client: Client_ID,
	chunk: ECS.Chunk_ID,
) -> bool {
	sub := interest_manager_find_subscription(manager, client, chunk)
	if sub == nil || sub.state == .Requested do return false
	sub.state = .Active
	return true
}

interest_manager_subscription_ack :: proc(
	manager: ^Interest_Manager,
	client: Client_ID,
	chunk: ECS.Chunk_ID,
	seq: u64,
) -> bool {
	sub := interest_manager_find_subscription(manager, client, chunk)
	if sub == nil do return false
	if seq > sub.next_seq do return false
	if seq > sub.acked_seq do sub.acked_seq = seq
	sub.last_activity_tick = manager.current_tick
	return true
}

interest_manager_release_chunk :: proc(
	manager: ^Interest_Manager,
	client: Client_ID,
	chunk: ECS.Chunk_ID,
) -> bool {
	if !interest_manager_is_valid(manager) || chunk == ECS.CHUNK_INVALID do return false
	key := Chunk_Subscription_Key{client = client, chunk = chunk}
	sub, exists := manager.subscriptions[key]
	if !exists do return false
	delete_key(&manager.subscriptions, key)
	free(sub, manager.allocator)

	if chunks, has := manager.client_subscriptions[client]; has {
		for i in 0 ..< len(chunks) {
			if chunks[i] != chunk do continue
			last := len(chunks) - 1
			if i != last do chunks[i] = chunks[last]
			pop(&chunks)
			break
		}
		manager.client_subscriptions[client] = chunks
	}
	if subscribers := manager.chunk_subscribers[chunk]; cap(subscribers) > 0 {
		for i in 0 ..< len(subscribers) {
			if subscribers[i] != client do continue
			last := len(subscribers) - 1
			if i != last do subscribers[i] = subscribers[last]
			pop(&subscribers)
			break
		}
		manager.chunk_subscribers[chunk] = subscribers
	}
	return true
}

// interest_manager_refresh_chunk_dirty routes the ECS dirty keys for this tick
// into the manager's per-chunk dirty index. Existing lists are cleared and
// reused, so steady-state updates do not allocate.
interest_manager_refresh_chunk_dirty :: proc(
	manager: ^Interest_Manager,
	keys: []ECS.Revision_Key,
) -> int {
	if !interest_manager_is_valid(manager) do return 0
	for chunk in manager.chunk_dirty {
		list := manager.chunk_dirty[chunk]
		clear(&list)
		manager.chunk_dirty[chunk] = list
	}

	idx := ECS.world_chunk_index(manager.world)
	if idx == nil do return 0
	routed := 0
	for key in keys {
		entity := ECS.Entity{ix = key.entity_ix, gen = key.entity_gen}
		chunk := ECS.chunk_index_entity_chunk(idx, entity)
		if chunk == ECS.CHUNK_INVALID do continue
		if _, subscribed := manager.chunk_subscribers[chunk]; !subscribed do continue
		list := manager.chunk_dirty[chunk]
		if cap(list) == 0 {
			list = make([dynamic]ECS.Revision_Key, 0, 8, manager.allocator)
		}
		append(&list, key)
		manager.chunk_dirty[chunk] = list
		routed += 1
	}
	return routed
}

interest_manager_chunk_dirty :: proc(
	manager: ^Interest_Manager,
	chunk: ECS.Chunk_ID,
) -> []ECS.Revision_Key {
	if manager == nil do return nil
	list, exists := manager.chunk_dirty[chunk]
	if !exists do return nil
	return list[:]
}

// ============================================================================
// Subscription queries
// ============================================================================

interest_manager_client_subscription_count :: #force_inline proc(
	manager: ^Interest_Manager,
	client: Client_ID,
) -> int {
	if manager == nil do return 0
	return len(manager.client_subscriptions[client])
}

interest_manager_client_subscriptions :: proc(
	manager: ^Interest_Manager,
	client: Client_ID,
) -> []ECS.Chunk_ID {
	if manager == nil do return nil
	return manager.client_subscriptions[client][:]
}

interest_manager_chunk_subscriber_count :: #force_inline proc(
	manager: ^Interest_Manager,
	chunk: ECS.Chunk_ID,
) -> int {
	if manager == nil do return 0
	return len(manager.chunk_subscribers[chunk])
}

interest_manager_chunk_subscribers :: proc(
	manager: ^Interest_Manager,
	chunk: ECS.Chunk_ID,
) -> []Client_ID {
	if manager == nil do return nil
	return manager.chunk_subscribers[chunk][:]
}

interest_manager_subscription_count :: #force_inline proc(manager: ^Interest_Manager) -> int {
	if manager == nil do return 0
	return len(manager.subscriptions)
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

	// Copy the prior tick's sets into reusable scratch buffers so we can diff
	// without allocating on the steady-state path.
	resize(&rec.prev_chunks, len(rec.interested_chunks))
	copy(rec.prev_chunks[:], rec.interested_chunks[:])
	resize(&rec.prev_entities, len(rec.interested_entities))
	copy(rec.prev_entities[:], rec.interested_entities[:])
	clear(&rec.interested_chunks)
	clear(&rec.interested_entities)

	idx := ECS.world_chunk_index(manager.world)

	// Intersect replicated chunks against the client's sphere.
	r2 := rec.radius * rec.radius
	for cid in replicated_chunks {
		if !chunk_intersects_sphere(cid, chunk_size, rec.position, r2) do continue

		append(&rec.interested_chunks, cid)

		if !interest_chunk_has(rec.prev_chunks[:], cid) {
			append(&manager.added_chunks, Chunk_Interest_Event {
				client_ID = rec.client_ID,
				chunk     = cid,
			})
		}

		// Pull entities for this chunk. They become newly replicated
		// entities for this client unless they were already replicated
		// via a chunk that we kept interest in from the previous tick.
		entities := ECS.chunk_index_chunk_entities(idx, cid)
		for entity in entities {
			if interest_entity_has(rec.interested_entities[:], entity) do continue

			was_known := interest_entity_has(rec.prev_entities[:], entity)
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
	// didn't re-add this tick is dropped.
	for prev_cid in rec.prev_chunks {
		if interest_chunk_has(rec.interested_chunks[:], prev_cid) do continue
		append(&manager.removed_chunks, Chunk_Loss_Event {
			client_ID = rec.client_ID,
			chunk     = prev_cid,
		})
	}

	// Entity-level removal: anything we were replicating last tick
	// that no longer appears in the new interested set is dropped.
	for ei in rec.prev_entities {
		if interest_entity_has(rec.interested_entities[:], ei.entity) do continue
		append(&manager.removed_entities, Entity_Loss_Event {
			client_ID = rec.client_ID,
			entity    = ei.entity,
			chunk     = ei.chunk,
		})
	}
}

@(private = "file")
interest_chunk_has :: #force_inline proc(chunks: []ECS.Chunk_ID, id: ECS.Chunk_ID) -> bool {
	for chunk in chunks {
		if chunk == id do return true
	}
	return false
}

@(private = "file")
interest_entity_has :: #force_inline proc(entities: []Entity_Interest, entity: ECS.Entity) -> bool {
	for ei in entities {
		if ei.entity == entity do return true
	}
	return false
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