// BF_REP/Chunk_Subscription.odin
//
// Interest-driven chunk subscription. The client requests ECS chunks;
// the server authorizes each request, captures a verifiable snapshot of all
// durable replicated data in that chunk at its current Chunk_Epoch, streams it
// in ordered pages, then sends unreliable-sequenced deltas while the chunk is
// active. Mutations observed while a snapshot is in flight are queued and
// replayed after Snapshot_End.
//
// The session is transport-agnostic: messages are queued in an outbox that a
// BF_ENet/GNS layer will drain. The loopback client helper applies those
// messages through the same receive path.

package BF_REP

import "base:runtime"
import "core:mem"
import "core:time"
import ECS "../BF_ECS"
import ode "../BF_ECS/ode_ecs/src"

// ============================================================================
// Server settings and messages
// ============================================================================

Chunk_Authorize_Proc :: proc(
	client: Client_ID,
	chunk: ECS.Chunk_ID,
	user_data: rawptr,
) -> bool

Chunk_Server_Settings :: struct {
	// Maximum bytes of snapshot/delta data per snapshot page (default 1024).
	snapshot_page_bytes:     int,
	// Maximum snapshot pages emitted per subscription per update. 0 = uncapped.
	snapshot_pages_per_tick: u32,
	// Maximum wire bytes emitted to one client per update. 0 = uncapped.
	client_byte_budget:      int,
	// Base tick interval between chunk deltas (1 = every snapshot tick).
	delta_interval:          u32,
	// Upper bound for adaptive delta interval under backpressure.
	max_delta_interval:      u32,
	// Maximum request packets accepted from one client between updates.
	// 0 = uncapped.
	max_requests_per_tick:   u32,
	// When no authorize callback is installed, require the chunk to be
	// registered with the .Replicated state bit.
	require_replicated:      bool,
	authorize:               Chunk_Authorize_Proc,
	authorize_data:          rawptr,
}

CHUNK_SERVER_DEFAULT_SETTINGS :: Chunk_Server_Settings {
	snapshot_page_bytes     = 1024,
	snapshot_pages_per_tick = 0,
	client_byte_budget      = 0,
	delta_interval          = 1,
	max_delta_interval      = 8,
	max_requests_per_tick   = 0,
	require_replicated      = true,
}

Chunk_Server_Message_Kind :: enum u8 {
	Granted,
	Denied,
	EpochChanged,
	SnapshotBegin,
	SnapshotPage,
	SnapshotEnd,
	Delta,
	TerrainCommand,
	TerrainCheckpoint,
}

Chunk_Server_Message :: struct {
	client:       Client_ID,
	kind:         Chunk_Server_Message_Kind,
	chunk:        ECS.Chunk_ID,
	epoch:        ECS.Chunk_Epoch,
	seq:          u64,
	baseline_seq: u64,
	hash:         u64,
	page:         u32,
	pages:        u32,
	entity_count: u32,
	record_count: u32,
	byte_size:    u32,
	deny_reason:  Chunk_Deny_Reason,
	// Owned payload for SnapshotPage / Delta / TerrainCommand /
	// TerrainCheckpoint messages. Empty for control messages.
	bytes:        []u8,
}

REP_CHUNK_MESSAGE_OVERHEAD :: 32

chunk_message_wire_size :: proc(message: ^Chunk_Server_Message) -> int {
	if message == nil do return 0
	return REP_CHUNK_MESSAGE_OVERHEAD + len(message.bytes)
}

@(private = "file")
Chunk_Record_Key :: struct {
	entity:    ECS.Entity,
	component: ECS.Component_ID,
}

@(private = "file")
Chunk_Server_Client :: struct {
	id:                         Client_ID,
	send_states:                map[Rep_Send_Key]Rep_Send_State,
	last_request_seq:           u64,
	requests_this_update:       u32,
	request_tick:               u64,
	delta_interval:             u32,
	bytes_sent_this_update:     int,
	bytes_sent_last_update:     int,
	backpressured:              bool,
}

@(private = "file")
Chunk_Snapshot_State :: struct {
	active:       bool,
	chunk:        ECS.Chunk_ID,
	epoch:        ECS.Chunk_Epoch,
	entity_count: u32,
	record_count: u32,
	byte_size:    u32,
	hash:         u64,
	pages:        u32,
	next_page:    u32,
	begin_sent:   bool,
	stream:       [dynamic]u8,
}

@(private = "file")
Chunk_Subscription_Server_Data :: struct {
	snapshot:         Chunk_Snapshot_State,
	// Keys awaiting delivery (dirty mutations, including while snapshotting).
	pending_keys:     [dynamic]ECS.Revision_Key,
	// Last delta sequence each record was sent in, used for acked-baseline
	// resend and delta-vs-acked accounting.
	sent_seq:         map[Chunk_Record_Key]u64,
	last_delta_tick:  u64,
	has_delta_tick:   bool,
}

Rep_Chunk_Server :: struct {
	allocator:        runtime.Allocator,
	world:            ^ECS.World,
	table:            ^ode.Table(Rep_Component),
	codecs:           ^Rep_Codec_Registry,
	manager:          ^Interest_Manager,
	settings:         Chunk_Server_Settings,
	owner_of:         Rep_Owner_Query,
	owner_data:       rawptr,
	tick:             u64,
	clients:          map[Client_ID]^Chunk_Server_Client,
	sub_data:         map[Chunk_Subscription_Key]^Chunk_Subscription_Server_Data,
	outbox:           [dynamic]Chunk_Server_Message,
	scratch_payload:  [dynamic]u8,
	scratch_delta:    [dynamic]u8,
	scratch_keys:     [dynamic]Chunk_Record_Key,
	scratch_seen:     map[Chunk_Record_Key]bool,
	// Optional terrain deformation replication layer.
	terrain:          ^Rep_Terrain_Server,
	metrics:          Rep_Metrics,
}

rep_chunk_server_init :: proc(
	server: ^Rep_Chunk_Server,
	world: ^ECS.World,
	table: ^ode.Table(Rep_Component),
	codecs: ^Rep_Codec_Registry,
	manager: ^Interest_Manager,
	settings: Chunk_Server_Settings = CHUNK_SERVER_DEFAULT_SETTINGS,
	allocator := context.allocator,
) -> bool {
	if server == nil || world == nil || table == nil || codecs == nil do return false
	if !interest_manager_is_valid(manager) do return false
	if server.allocator.procedure != nil do return false
	server^ = {}
	server.allocator = allocator
	server.world = world
	server.table = table
	server.codecs = codecs
	server.manager = manager
	server.settings = settings
	if server.settings.snapshot_page_bytes <= 0 do server.settings.snapshot_page_bytes = 1024
	if server.settings.delta_interval == 0 do server.settings.delta_interval = 1
	if server.settings.max_delta_interval < server.settings.delta_interval {
		server.settings.max_delta_interval = server.settings.delta_interval
	}
	server.clients = make(map[Client_ID]^Chunk_Server_Client, allocator)
	server.sub_data = make(map[Chunk_Subscription_Key]^Chunk_Subscription_Server_Data, allocator)
	server.outbox = make([dynamic]Chunk_Server_Message, 0, 64, allocator)
	server.scratch_payload = make([dynamic]u8, 0, 256, allocator)
	server.scratch_delta = make([dynamic]u8, 0, 256, allocator)
	server.scratch_keys = make([dynamic]Chunk_Record_Key, 0, 32, allocator)
	server.scratch_seen = make(map[Chunk_Record_Key]bool, allocator)
	return true
}

@(private = "file")
chunk_sub_data_destroy :: proc(data: ^Chunk_Subscription_Server_Data, allocator: runtime.Allocator) {
	if data == nil do return
	delete(data.snapshot.stream)
	delete(data.pending_keys)
	delete(data.sent_seq)
	free(data, allocator)
}

rep_chunk_server_destroy :: proc(server: ^Rep_Chunk_Server) {
	if server == nil do return
	for &message in server.outbox {
		if message.bytes != nil do delete(message.bytes, server.allocator)
	}
	delete(server.outbox)
	for _, client in server.clients {
		delete(client.send_states)
		free(client, server.allocator)
	}
	delete(server.clients)
	for _, data in server.sub_data {
		chunk_sub_data_destroy(data, server.allocator)
	}
	delete(server.sub_data)
	delete(server.scratch_payload)
	delete(server.scratch_delta)
	delete(server.scratch_keys)
	delete(server.scratch_seen)
	server^ = {}
}

// Drain accessors.
rep_chunk_server_outbox :: #force_inline proc(server: ^Rep_Chunk_Server) -> []Chunk_Server_Message {
	if server == nil do return nil
	return server.outbox[:]
}

rep_chunk_server_clear_outbox :: proc(server: ^Rep_Chunk_Server) {
	if server == nil do return
	for &message in server.outbox {
		if message.bytes != nil do delete(message.bytes, server.allocator)
	}
	clear(&server.outbox)
}

@(private = "file")
chunk_server_find_client :: proc(server: ^Rep_Chunk_Server, id: Client_ID) -> ^Chunk_Server_Client {
	if server == nil do return nil
	client, exists := server.clients[id]
	if !exists do return nil
	return client
}

@(private = "file")
chunk_server_ensure_client :: proc(server: ^Rep_Chunk_Server, id: Client_ID) -> ^Chunk_Server_Client {
	if server == nil || id == CLIENT_SERVER do return nil
	if existing := chunk_server_find_client(server, id); existing != nil do return existing
	client := new(Chunk_Server_Client, server.allocator)
	client^ = Chunk_Server_Client {
		id             = id,
		send_states    = make(map[Rep_Send_Key]Rep_Send_State, server.allocator),
		delta_interval = server.settings.delta_interval,
	}
	server.clients[id] = client
	return client
}

@(private = "file")
chunk_server_find_sub_data :: proc(
	server: ^Rep_Chunk_Server,
	key: Chunk_Subscription_Key,
) -> ^Chunk_Subscription_Server_Data {
	if server == nil do return nil
	data, exists := server.sub_data[key]
	if !exists do return nil
	return data
}

@(private = "file")
chunk_server_ensure_sub_data :: proc(
	server: ^Rep_Chunk_Server,
	key: Chunk_Subscription_Key,
) -> ^Chunk_Subscription_Server_Data {
	if existing := chunk_server_find_sub_data(server, key); existing != nil do return existing
	data := new(Chunk_Subscription_Server_Data, server.allocator)
	data^ = Chunk_Subscription_Server_Data {
		pending_keys = make([dynamic]ECS.Revision_Key, 0, 8, server.allocator),
		sent_seq     = make(map[Chunk_Record_Key]u64, server.allocator),
	}
	server.sub_data[key] = data
	return data
}

@(private = "file")
chunk_server_emit :: proc(
	server: ^Rep_Chunk_Server,
	client: ^Chunk_Server_Client,
	message: Chunk_Server_Message,
) -> bool {
	if server == nil || client == nil do return false
	wire_size := REP_CHUNK_MESSAGE_OVERHEAD + len(message.bytes)
	budget := server.settings.client_byte_budget
	if budget > 0 && client.bytes_sent_this_update + wire_size > budget {
		client.backpressured = true
		return false
	}
	out := message
	if len(message.bytes) > 0 {
		owned := make([]u8, len(message.bytes), server.allocator)
		copy(owned, message.bytes)
		out.bytes = owned
	} else {
		out.bytes = nil
	}
	append(&server.outbox, out)
	client.bytes_sent_this_update += wire_size
	server.metrics.messages_out += 1
	server.metrics.bytes_out += u64(wire_size)
	return true
}

@(private = "file")
chunk_server_emit_denied :: proc(
	server: ^Rep_Chunk_Server,
	client: ^Chunk_Server_Client,
	chunk: ECS.Chunk_ID,
	reason: Chunk_Deny_Reason,
	seq: u64,
) {
	if server == nil || client == nil do return
	_ = chunk_server_emit(server, client, Chunk_Server_Message {
		client      = client.id,
		kind        = .Denied,
		chunk       = chunk,
		deny_reason = reason,
		seq         = seq,
	})
}

@(private = "file")
chunk_server_append_unique_key :: proc(
	list: ^[dynamic]ECS.Revision_Key,
	key: ECS.Revision_Key,
) {
	if list == nil do return
	for existing in list {
		if existing == key do return
	}
	append(list, key)
}

@(private = "file")
chunk_server_authorize :: proc(
	server: ^Rep_Chunk_Server,
	client: Client_ID,
	chunk: ECS.Chunk_ID,
) -> (allowed: bool, reason: Chunk_Deny_Reason) {
	if server == nil || chunk == ECS.CHUNK_INVALID do return false, .Bad_Request
	idx := ECS.world_chunk_index(server.world)
	if idx == nil do return false, .Unknown_Chunk
	rt := ECS.chunk_index_get(idx, chunk)
	if rt == nil do return false, .Unknown_Chunk
	if server.settings.authorize != nil {
		if !server.settings.authorize(client, chunk, server.settings.authorize_data) {
			return false, .Not_Authorized
		}
		return true, .None
	}
	if server.settings.require_replicated && !(.Replicated in rt.states) {
		return false, .Not_Authorized
	}
	return true, .None
}

@(private = "file")
chunk_server_reset_send_states_for_chunk :: proc(
	server: ^Rep_Chunk_Server,
	client: ^Chunk_Server_Client,
	chunk: ECS.Chunk_ID,
) {
	if server == nil || client == nil do return
	idx := ECS.world_chunk_index(server.world)
	if idx == nil do return
	for entity in ECS.chunk_index_chunk_entities(idx, chunk) {
		declaration := ode.table__get_component_by_entity(server.table, entity)
		if declaration == nil do continue
		for i in 0 ..< int(declaration.count) {
			key := Rep_Send_Key {
				client    = client.id,
				entity    = entity,
				component = declaration.entries[i].component,
			}
			delete_key(&client.send_states, key)
		}
	}
}

@(private = "file")
chunk_server_reset_sub_data :: proc(
	server: ^Rep_Chunk_Server,
	data: ^Chunk_Subscription_Server_Data,
) {
	if server == nil || data == nil do return
	snapshot := &data.snapshot
	clear(&snapshot.stream)
	snapshot.active = false
	snapshot.chunk = ECS.CHUNK_INVALID
	snapshot.epoch = ECS.CHUNK_EPOCH_NONE
	snapshot.entity_count = 0
	snapshot.record_count = 0
	snapshot.byte_size = 0
	snapshot.hash = 0
	snapshot.pages = 0
	snapshot.next_page = 0
	snapshot.begin_sent = false
	clear(&data.pending_keys)
	clear(&data.sent_seq)
	data.last_delta_tick = 0
	data.has_delta_tick = false
}

@(private = "file")
chunk_server_capture_snapshot :: proc(
	server: ^Rep_Chunk_Server,
	client: Client_ID,
	chunk: ECS.Chunk_ID,
	epoch: ECS.Chunk_Epoch,
	data: ^Chunk_Subscription_Server_Data,
) -> bool {
	if server == nil || data == nil do return false
	start := time.tick_now()
	defer {
		elapsed := time.duration_nanoseconds(time.tick_since(start))
		if elapsed > 0 do server.metrics.serialize_ns += u64(elapsed)
		server.metrics.serialize_calls += 1
	}
	snapshot := &data.snapshot
	clear(&snapshot.stream)
	snapshot.chunk = chunk
	snapshot.epoch = epoch
	snapshot.entity_count = 0
	snapshot.record_count = 0
	snapshot.next_page = 0
	snapshot.begin_sent = false

	idx := ECS.world_chunk_index(server.world)
	if idx == nil do return false

	for entity in ECS.chunk_index_chunk_entities(idx, chunk) {
		declaration := ode.table__get_component_by_entity(server.table, entity)
		if declaration == nil do continue
		owner := CLIENT_SERVER
		if server.owner_of != nil do owner = server.owner_of(entity, server.owner_data)
		had_record := false
		for i in 0 ..< int(declaration.count) {
			entry := declaration.entries[i]
			if !rep_ownership_allows(entry.ownership, owner, client) do continue
			codec, found := rep_codec_find(server.codecs, entry.component)
			if !found do return false
			clear(&server.scratch_payload)
			if !codec.encode(server.world, entity, &server.scratch_payload, codec.user_data) {
				return false
			}
			if !rep_chunk_append_record(
				&snapshot.stream,
				entity,
				entry.component,
				server.scratch_payload[:],
			) {
				return false
			}
			snapshot.record_count += 1
			had_record = true
		}
		if had_record do snapshot.entity_count += 1
	}

	if server.terrain != nil {
		if !rep_terrain_server_capture_chunk(
			server.terrain, chunk, &snapshot.stream, &snapshot.record_count,
		) {
			return false
		}
	}

	snapshot.byte_size = u32(len(snapshot.stream))
	snapshot.hash = rep_chunk_snapshot_hash(
		chunk,
		epoch,
		snapshot.entity_count,
		snapshot.record_count,
		snapshot.stream[:],
	)
	page_bytes := max(1, server.settings.snapshot_page_bytes)
	page_count := (len(snapshot.stream) + page_bytes - 1) / page_bytes
	if page_count < 1 do page_count = 1
	snapshot.pages = u32(page_count)
	snapshot.active = true
	return true
}

@(private = "file")
chunk_server_start_snapshot :: proc(
	server: ^Rep_Chunk_Server,
	client: Client_ID,
	sub: ^Chunk_Subscription,
	data: ^Chunk_Subscription_Server_Data,
	chunk: ECS.Chunk_ID,
	epoch: ECS.Chunk_Epoch,
) -> bool {
	if server == nil || sub == nil || data == nil do return false
	if !interest_manager_subscription_begin_snapshot(server.manager, client, chunk, epoch) {
		return false
	}
	chunk_server_reset_sub_data(server, data)
	if client_rec := chunk_server_ensure_client(server, client); client_rec != nil {
		chunk_server_reset_send_states_for_chunk(server, client_rec, chunk)
	}
	if !chunk_server_capture_snapshot(server, client, chunk, epoch, data) {
		return false
	}
	return true
}

rep_chunk_server_release_chunk :: proc(
	server: ^Rep_Chunk_Server,
	client: Client_ID,
	chunk: ECS.Chunk_ID,
) -> bool {
	if server == nil || chunk == ECS.CHUNK_INVALID do return false
	if !interest_manager_release_chunk(server.manager, client, chunk) do return false
	key := Chunk_Subscription_Key{client = client, chunk = chunk}
	if data, exists := server.sub_data[key]; exists {
		delete_key(&server.sub_data, key)
		chunk_sub_data_destroy(data, server.allocator)
	}
	return true
}

// rep_chunk_server_handle_request processes a client Request_Chunks packet:
// releases first, then authorizes and grants each requested chunk. Duplicate
// requests are idempotent; stale epoch hints force a fresh snapshot.
rep_chunk_server_handle_request :: proc(
	server: ^Rep_Chunk_Server,
	client: Client_ID,
	request: ^Chunk_Request,
) -> bool {
	if server == nil || request == nil do return false
	if !interest_manager_has_client(server.manager, client) do return false
	client_rec := chunk_server_ensure_client(server, client)
	if client_rec == nil do return false

	if client_rec.request_tick != server.tick {
		client_rec.request_tick = server.tick
		client_rec.requests_this_update = 0
	}
	client_rec.requests_this_update += 1
	if request.seq > client_rec.last_request_seq do client_rec.last_request_seq = request.seq

	if server.settings.max_requests_per_tick > 0 &&
	   client_rec.requests_this_update > server.settings.max_requests_per_tick {
		for chunk in request.chunks {
			chunk_server_emit_denied(server, client_rec, chunk, .Rate_Limited, request.seq)
		}
		return true
	}

	for chunk in request.release {
		_ = rep_chunk_server_release_chunk(server, client, chunk)
	}

	idx := ECS.world_chunk_index(server.world)
	if idx == nil do return true

	for i in 0 ..< len(request.chunks) {
		chunk := request.chunks[i]
		epoch_hint := ECS.CHUNK_EPOCH_NONE
		if i < len(request.epoch_hints) do epoch_hint = request.epoch_hints[i]

		allowed, reason := chunk_server_authorize(server, client, chunk)
		if !allowed {
			chunk_server_emit_denied(server, client_rec, chunk, reason, request.seq)
			continue
		}
		current_epoch := ECS.chunk_index_epoch(idx, chunk)
		if current_epoch == ECS.CHUNK_EPOCH_NONE {
			chunk_server_emit_denied(server, client_rec, chunk, .Unknown_Chunk, request.seq)
			continue
		}

		result, err := interest_manager_subscribe_chunk(
			server.manager, client, chunk, current_epoch, epoch_hint, request.seq,
		)
		if err == .Too_Many {
			chunk_server_emit_denied(server, client_rec, chunk, .Too_Many_Subscriptions, request.seq)
			continue
		}
		if err != .None {
			return false
		}

		switch result {
		case .Duplicate:
			// Idempotent: a repeated request for an active/snapshotting
			// subscription produces no duplicate grant or snapshot.
		case .New, .Resend_Snapshot:
			key := Chunk_Subscription_Key{client = client, chunk = chunk}
			data := chunk_server_ensure_sub_data(server, key)
			sub := interest_manager_find_subscription(server.manager, client, chunk)
			if sub == nil || data == nil do return false
			if !chunk_server_start_snapshot(server, client, sub, data, chunk, current_epoch) {
				return false
			}
			_ = chunk_server_emit(server, client_rec, Chunk_Server_Message {
				client = client,
				kind   = .Granted,
				chunk  = chunk,
				epoch  = current_epoch,
				seq    = request.seq,
			})
		}
	}
	return true
}

@(private = "file")
chunk_server_remaining_budget :: proc(
	server: ^Rep_Chunk_Server,
	client: ^Chunk_Server_Client,
) -> int {
	if server == nil || client == nil || server.settings.client_byte_budget <= 0 do return -1
	remaining := server.settings.client_byte_budget - client.bytes_sent_this_update
	if remaining < 0 do return 0
	return remaining
}

@(private = "file")
chunk_server_encode_candidate :: proc(
	server: ^Rep_Chunk_Server,
	client: ^Chunk_Server_Client,
	entity: ECS.Entity,
	component: ECS.Component_ID,
	key: Chunk_Record_Key,
	data: ^Chunk_Subscription_Server_Data,
	seq: u64,
) -> bool {
	if server == nil || client == nil || data == nil do return false
	codec, found := rep_codec_find(server.codecs, component)
	if !found do return false
	clear(&server.scratch_payload)
	encode_start := time.tick_now()
	encoded := codec.encode(server.world, entity, &server.scratch_payload, codec.user_data)
	encode_elapsed := time.duration_nanoseconds(time.tick_since(encode_start))
	if encode_elapsed > 0 do server.metrics.serialize_ns += u64(encode_elapsed)
	server.metrics.serialize_calls += 1
	if !encoded do return false

	record_size := REP_CHUNK_RECORD_HEADER_BYTES + len(server.scratch_payload)
	remaining := chunk_server_remaining_budget(server, client)
	if remaining >= 0 && REP_CHUNK_MESSAGE_OVERHEAD + len(server.scratch_delta) + record_size > remaining {
		client.backpressured = true
		return false
	}
	if !rep_chunk_append_record(&server.scratch_delta, entity, component, server.scratch_payload[:]) {
		return false
	}
	server.metrics.records_out += 1
	data.sent_seq[key] = seq
	server.scratch_seen[key] = true
	return true
}

@(private = "file")
chunk_server_emit_delta :: proc(
	server: ^Rep_Chunk_Server,
	client: ^Chunk_Server_Client,
	sub: ^Chunk_Subscription,
	data: ^Chunk_Subscription_Server_Data,
	tick: u64,
) -> int {
	if server == nil || client == nil || sub == nil || data == nil do return 0
	start := time.tick_now()
	defer {
		elapsed := time.duration_nanoseconds(time.tick_since(start))
		if elapsed > 0 do server.metrics.serialize_ns += u64(elapsed)
		server.metrics.serialize_calls += 1
	}

	if data.has_delta_tick && tick < data.last_delta_tick + u64(client.delta_interval) {
		return 0
	}
	remaining := chunk_server_remaining_budget(server, client)
	if remaining >= 0 && remaining < REP_CHUNK_MESSAGE_OVERHEAD + REP_CHUNK_RECORD_HEADER_BYTES {
		client.backpressured = true
		return 0
	}

	clear(&server.scratch_delta)
	clear(&server.scratch_seen)
	new_seq := sub.next_seq + 1

	idx := ECS.world_chunk_index(server.world)
	if idx == nil do return 0

	// 1. Drain pending dirty keys through policy/ownership and budget.
	write := 0
	for i in 0 ..< len(data.pending_keys) {
		revision_key := data.pending_keys[i]
		entity := ECS.Entity{ix = revision_key.entity_ix, gen = revision_key.entity_gen}
		if ECS.chunk_index_entity_chunk(idx, entity) != sub.chunk do continue
		declaration := ode.table__get_component_by_entity(server.table, entity)
		if declaration == nil do continue
		entry := rep_component_find(declaration, revision_key.component)
		if entry == nil do continue
		owner := CLIENT_SERVER
		if server.owner_of != nil do owner = server.owner_of(entity, server.owner_data)
		if !rep_ownership_allows(entry.ownership, owner, sub.client) do continue
		if entry.policy == .Static do continue

		key := Chunk_Record_Key{entity = entity, component = entry.component}
		if server.scratch_seen[key] do continue

		send_key := Rep_Send_Key {
			client    = sub.client,
			entity    = entity,
			component = entry.component,
		}
		state, has_state := client.send_states[send_key]
		if !has_state do state = {}
		if entry.policy == .Dormant {
			if !rep_should_send(.Dormant, &state, tick, true, entry.rate_floor_ticks) {
				data.pending_keys[write] = revision_key
				write += 1
				continue
			}
		}

		if chunk_server_encode_candidate(server, client, entity, entry.component, key, data, new_seq) {
			rep_mark_sent(&state, tick)
			client.send_states[send_key] = state
		} else {
			// Keep the key for retry on the next delta tick.
			data.pending_keys[write] = revision_key
			write += 1
		}
	}
	resize(&data.pending_keys, write)

	// 2. Continuous entries replicate every due delta tick, dirty or not.
	for entity in ECS.chunk_index_chunk_entities(idx, sub.chunk) {
		declaration := ode.table__get_component_by_entity(server.table, entity)
		if declaration == nil do continue
		owner := CLIENT_SERVER
		if server.owner_of != nil do owner = server.owner_of(entity, server.owner_data)
		for i in 0 ..< int(declaration.count) {
			entry := declaration.entries[i]
			if entry.policy != .Continuous do continue
			if !rep_ownership_allows(entry.ownership, owner, sub.client) do continue
			key := Chunk_Record_Key{entity = entity, component = entry.component}
			if server.scratch_seen[key] do continue
			if chunk_server_encode_candidate(server, client, entity, entry.component, key, data, new_seq) {
				send_key := Rep_Send_Key {
					client    = sub.client,
					entity    = entity,
					component = entry.component,
				}
				state := client.send_states[send_key]
				rep_mark_sent(&state, tick)
				client.send_states[send_key] = state
			}
		}
	}

	// 3. Re-include unacknowledged records so a lost delta is recovered
	// against the client's last acked baseline.
	clear(&server.scratch_keys)
	for key, sent in data.sent_seq {
		if sent > sub.acked_seq do append(&server.scratch_keys, key)
	}
	for key in server.scratch_keys {
		if server.scratch_seen[key] do continue
		entity := key.entity
		if ECS.chunk_index_entity_chunk(idx, entity) != sub.chunk do continue
		declaration := ode.table__get_component_by_entity(server.table, entity)
		if declaration == nil do continue
		entry := rep_component_find(declaration, key.component)
		if entry == nil || entry.policy == .Static do continue
		owner := CLIENT_SERVER
		if server.owner_of != nil do owner = server.owner_of(entity, server.owner_data)
		if !rep_ownership_allows(entry.ownership, owner, sub.client) do continue
		if chunk_server_encode_candidate(server, client, entity, key.component, key, data, new_seq) {
			send_key := Rep_Send_Key {
				client    = sub.client,
				entity    = entity,
				component = key.component,
			}
			state := client.send_states[send_key]
			rep_mark_sent(&state, tick)
			client.send_states[send_key] = state
		}
	}

	if len(server.scratch_delta) == 0 do return 0

	baseline := sub.acked_seq
	message := Chunk_Server_Message {
		client       = sub.client,
		kind         = .Delta,
		chunk        = sub.chunk,
		epoch        = sub.epoch,
		seq          = new_seq,
		baseline_seq = baseline,
		bytes        = server.scratch_delta[:],
	}
	if !chunk_server_emit(server, client, message) do return 0

	sub.next_seq = new_seq
	sub.last_sent_seq = new_seq
	data.last_delta_tick = tick
	data.has_delta_tick = true
	return 1
}

// rep_chunk_server_update runs one fixed update tick: detect chunk epoch
// changes, queue dirty keys, stream snapshot pages within budget/page limits,
// and emit active chunk deltas.
rep_chunk_server_update :: proc(
	server: ^Rep_Chunk_Server,
	tick: u64,
) -> (messages: int, ok: bool) {
	if server == nil || server.world == nil || server.table == nil ||
	   server.codecs == nil || server.manager == nil {
		return 0, false
	}
	server.tick = tick
	server.metrics.ticks += 1
	idx := ECS.world_chunk_index(server.world)
	if idx == nil do return 0, false

	// Terrain command events, checkpoints and compaction run before
	// chunk epoch detection so a compaction bump resyncs subscribers this tick.
	if server.terrain != nil {
		terrain_start := time.tick_now()
		terrain_messages, terrain_ok := rep_terrain_server_update(server.terrain, tick)
		terrain_elapsed := time.duration_nanoseconds(time.tick_since(terrain_start))
		if terrain_elapsed > 0 do server.metrics.serialize_ns += u64(terrain_elapsed)
		server.metrics.serialize_calls += 1
		messages += terrain_messages
		if !terrain_ok do ok = false
	}

	// Route this tick's ECS dirty keys into the chunk -> dirty index.
	ECS_keys := ECS.world_revision_dirty(server.world)
	gather_start := time.tick_now()
	interest_manager_refresh_chunk_dirty(server.manager, ECS_keys)
	gather_elapsed := time.duration_nanoseconds(time.tick_since(gather_start))
	if gather_elapsed > 0 do server.metrics.gather_ns += u64(gather_elapsed)
	server.metrics.gather_calls += 1

	// Detect chunk epoch changes and force a resync for every subscriber.
	for key, sub in server.manager.subscriptions {
		epoch := ECS.chunk_index_epoch(idx, key.chunk)
		if epoch == ECS.CHUNK_EPOCH_NONE || sub.epoch == epoch do continue
		client_rec := chunk_server_ensure_client(server, key.client)
		if client_rec == nil do return messages, false
		emitted := chunk_server_emit(server, client_rec, Chunk_Server_Message {
			client = key.client,
			kind   = .EpochChanged,
			chunk  = key.chunk,
			epoch  = epoch,
		})
		if !emitted do continue
		messages += 1
		data := chunk_server_ensure_sub_data(server, key)
		if data == nil do return messages, false
		if !chunk_server_start_snapshot(server, key.client, sub, data, key.chunk, epoch) {
			return messages, false
		}
	}

	for key, sub in server.manager.subscriptions {
		client_rec := chunk_server_ensure_client(server, key.client)
		if client_rec == nil do return messages, false
		data := chunk_server_ensure_sub_data(server, key)
		if data == nil do return messages, false

		for revision_key in interest_manager_chunk_dirty(server.manager, key.chunk) {
			chunk_server_append_unique_key(&data.pending_keys, revision_key)
		}

		switch sub.state {
		case .Requested:
			if !chunk_server_start_snapshot(server, key.client, sub, data, key.chunk, sub.epoch) {
				return messages, false
			}
			// Fall through to snapshot sending on the next tick; this keeps
			// state transitions explicit and predictable.
		case .Snapshotting:
			snapshot := &data.snapshot
			if !snapshot.active do continue
			if !snapshot.begin_sent {
				emitted := chunk_server_emit(server, client_rec, Chunk_Server_Message {
					client       = key.client,
					kind         = .SnapshotBegin,
					chunk        = key.chunk,
					epoch        = snapshot.epoch,
					hash         = snapshot.hash,
					page         = 0,
					pages        = snapshot.pages,
					entity_count = snapshot.entity_count,
					record_count = snapshot.record_count,
					byte_size    = snapshot.byte_size,
				})
				if !emitted do continue
				snapshot.begin_sent = true
				messages += 1
			}

			page_bytes := max(1, server.settings.snapshot_page_bytes)
			pages_sent: u32 = 0
			for snapshot.next_page < snapshot.pages {
				if server.settings.snapshot_pages_per_tick > 0 &&
				   pages_sent >= server.settings.snapshot_pages_per_tick {
					break
				}
				start := int(snapshot.next_page) * page_bytes
				if start >= len(snapshot.stream) {
					// Empty or exact-multiple final page: emit an empty page.
					start = min(start, len(snapshot.stream))
				}
				end := min(start + page_bytes, len(snapshot.stream))
				page_slice := snapshot.stream[start:end]
				emitted := chunk_server_emit(server, client_rec, Chunk_Server_Message {
					client = key.client,
					kind   = .SnapshotPage,
					chunk  = key.chunk,
					epoch  = snapshot.epoch,
					page   = snapshot.next_page,
					pages  = snapshot.pages,
					bytes  = page_slice,
				})
				if !emitted do break
				snapshot.next_page += 1
				pages_sent += 1
				messages += 1
			}
			if snapshot.next_page < snapshot.pages do continue

			emitted_end := chunk_server_emit(server, client_rec, Chunk_Server_Message {
				client = key.client,
				kind   = .SnapshotEnd,
				chunk  = key.chunk,
				epoch  = snapshot.epoch,
				hash   = snapshot.hash,
			})
			if !emitted_end do continue
			messages += 1
			snapshot.active = false
			clear(&snapshot.stream)
			_ = interest_manager_subscription_activate(server.manager, key.client, key.chunk)
			data.last_delta_tick = tick
			data.has_delta_tick = false
			// Replay queued mutations immediately after Snapshot_End if budget
			// and the delta cadence allow it.
			delta_messages := chunk_server_emit_delta(server, client_rec, sub, data, tick)
			messages += delta_messages
		case .Active:
			delta_messages := chunk_server_emit_delta(server, client_rec, sub, data, tick)
			messages += delta_messages
		}
	}

	// Finish per-client update counters and adapt delta cadence to pressure.
	for _, client in server.clients {
		client.bytes_sent_last_update = client.bytes_sent_this_update
		if client.bytes_sent_last_update > server.metrics.peak_client_bytes {
			server.metrics.peak_client_bytes = client.bytes_sent_last_update
		}
		base_interval := max(1, server.settings.delta_interval)
		max_interval := max(base_interval, server.settings.max_delta_interval)
		if client.backpressured {
			next := client.delta_interval * 2
			if next < base_interval do next = base_interval
			if next > max_interval do next = max_interval
			client.delta_interval = next
		} else if client.delta_interval > base_interval {
			client.delta_interval -= 1
			if client.delta_interval < base_interval do client.delta_interval = base_interval
		}
		client.bytes_sent_this_update = 0
		client.backpressured = false
		client.requests_this_update = 0
		client.request_tick = server.tick
	}

	return messages, true
}

// rep_chunk_server_ack applies a client's acknowledged per-chunk delta baseline.
rep_chunk_server_ack :: proc(
	server: ^Rep_Chunk_Server,
	client: Client_ID,
	chunk: ECS.Chunk_ID,
	seq: u64,
) -> bool {
	if server == nil do return false
	if !interest_manager_subscription_ack(server.manager, client, chunk, seq) do return false
	key := Chunk_Subscription_Key{client = client, chunk = chunk}
	data := chunk_server_find_sub_data(server, key)
	if data == nil do return true
	sub := interest_manager_find_subscription(server.manager, client, chunk)
	if sub == nil do return true

	clear(&server.scratch_keys)
	for record_key, sent in data.sent_seq {
		if sent <= sub.acked_seq do append(&server.scratch_keys, record_key)
	}
	for record_key in server.scratch_keys {
		delete_key(&data.sent_seq, record_key)
	}
	return true
}

// Queries used by transport/tests.
rep_chunk_server_client_bytes_last_update :: proc(
	server: ^Rep_Chunk_Server,
	client: Client_ID,
) -> int {
	client_rec := chunk_server_find_client(server, client)
	if client_rec == nil do return 0
	return client_rec.bytes_sent_last_update
}

rep_chunk_server_client_delta_interval :: proc(
	server: ^Rep_Chunk_Server,
	client: Client_ID,
) -> u32 {
	client_rec := chunk_server_find_client(server, client)
	if client_rec == nil do return 0
	return client_rec.delta_interval
}

// ============================================================================
// Client receive path
// ============================================================================

Chunk_Client_Error :: enum {
	None,
	Bad_Input,
	Denied,
	Unknown_Subscription,
	Out_Of_Order,
	Hash_Mismatch,
	Bad_Snapshot,
	Stale_Baseline,
	Epoch_Mismatch,
	Decode_Failed,
}

@(private = "file")
Client_Chunk_Subscription :: struct {
	chunk:             ECS.Chunk_ID,
	epoch:             ECS.Chunk_Epoch,
	assembling:        bool,
	// awaiting_snapshot is true from Grant/EpochChanged until SnapshotEnd so
	// live terrain commands are deferred behind the snapshot checkpoint.
	awaiting_snapshot: bool,
	expected:          Snapshot_Begin,
	assemble:          [dynamic]u8,
	next_page:         u32,
	last_seq:          u64,
}

Rep_Chunk_Client :: struct {
	allocator:     runtime.Allocator,
	state:         ^Rep_Client_State,
	registry:      ^Rep_Codec_Registry,
	subscriptions: map[ECS.Chunk_ID]^Client_Chunk_Subscription,
	interpolator:  Rep_Interpolator,
	current_tick:  u64,
	has_tick:      bool,
	// Owned-entity prediction aborts on unsubscribe / epoch change.
	prediction:    ^Rep_Prediction_Client,
	// Terrain deformation apply/checkpoint sink.
	terrain:       ^Rep_Terrain_Client,
}

rep_chunk_client_init :: proc(
	client: ^Rep_Chunk_Client,
	state: ^Rep_Client_State,
	registry: ^Rep_Codec_Registry,
	allocator := context.allocator,
) -> bool {
	if client == nil || state == nil || state.world == nil || registry == nil do return false
	if client.allocator.procedure != nil do return false
	client^ = {}
	client.allocator = allocator
	client.state = state
	client.registry = registry
	client.subscriptions = make(map[ECS.Chunk_ID]^Client_Chunk_Subscription, allocator)
	if !rep_interpolator_init(&client.interpolator, allocator) do return false
	return true
}

rep_chunk_client_destroy :: proc(client: ^Rep_Chunk_Client) {
	if client == nil do return
	for _, sub in client.subscriptions {
		delete(sub.assemble)
		free(sub, client.allocator)
	}
	delete(client.subscriptions)
	rep_interpolator_destroy(&client.interpolator)
	client^ = {}
}

rep_chunk_client_set_time :: proc(client: ^Rep_Chunk_Client, tick: u64) {
	if client == nil do return
	client.current_tick = tick
	client.has_tick = true
}

rep_chunk_client_set_prediction :: proc(
	client: ^Rep_Chunk_Client,
	prediction: ^Rep_Prediction_Client,
) -> bool {
	if client == nil do return false
	client.prediction = prediction
	return true
}

rep_chunk_client_set_terrain :: proc(
	client: ^Rep_Chunk_Client,
	terrain: ^Rep_Terrain_Client,
) -> bool {
	if client == nil do return false
	client.terrain = terrain
	return true
}

rep_chunk_server_set_terrain :: proc(
	server: ^Rep_Chunk_Server,
	terrain: ^Rep_Terrain_Server,
) -> bool {
	if server == nil do return false
	server.terrain = terrain
	return true
}

@(private = "file")
chunk_client_abort_prediction_for_chunk :: proc(
	client: ^Rep_Chunk_Client,
	chunk: ECS.Chunk_ID,
) {
	if client == nil || client.prediction == nil || client.state == nil do return
	list := client.state.chunk_entities[chunk]
	for entity in list {
		_ = rep_prediction_client_abort_local_entity(client.prediction, entity)
	}
}

@(private = "file")
chunk_client_find_sub :: proc(
	client: ^Rep_Chunk_Client,
	chunk: ECS.Chunk_ID,
) -> ^Client_Chunk_Subscription {
	if client == nil || chunk == ECS.CHUNK_INVALID do return nil
	sub, exists := client.subscriptions[chunk]
	if !exists do return nil
	return sub
}

@(private = "file")
chunk_client_ensure_sub :: proc(
	client: ^Rep_Chunk_Client,
	chunk: ECS.Chunk_ID,
) -> ^Client_Chunk_Subscription {
	if existing := chunk_client_find_sub(client, chunk); existing != nil do return existing
	sub := new(Client_Chunk_Subscription, client.allocator)
	sub^ = Client_Chunk_Subscription {
		chunk    = chunk,
		assemble = make([dynamic]u8, 0, 256, client.allocator),
	}
	client.subscriptions[chunk] = sub
	return sub
}

@(private = "file")
chunk_client_any_chunk_has :: proc(state: ^Rep_Client_State, entity: ECS.Entity) -> bool {
	if state == nil do return false
	for chunk in state.chunk_entities {
		list := state.chunk_entities[chunk]
		for existing in list {
			if existing == entity do return true
		}
	}
	return false
}

@(private = "file")
chunk_client_remove_entity_from_other_chunks :: proc(
	state: ^Rep_Client_State,
	keep_chunk: ECS.Chunk_ID,
	entity: ECS.Entity,
) {
	if state == nil do return
	for chunk in state.chunk_entities {
		if chunk == keep_chunk do continue
		list := state.chunk_entities[chunk]
		write := 0
		for existing in list {
			if existing == entity do continue
			list[write] = existing
			write += 1
		}
		if write != len(list) {
			resize(&list, write)
			state.chunk_entities[chunk] = list
		}
	}
}

@(private = "file")
chunk_client_claim_entity :: proc(
	state: ^Rep_Client_State,
	chunk: ECS.Chunk_ID,
	entity: ECS.Entity,
) {
	if state == nil do return
	chunk_client_remove_entity_from_other_chunks(state, chunk, entity)
	list := state.chunk_entities[chunk]
	for existing in list {
		if existing == entity do return
	}
	if cap(list) == 0 {
		list = make([dynamic]ECS.Entity, 0, 16, state.allocator)
	}
	append(&list, entity)
	state.chunk_entities[chunk] = list
}

@(private = "file")
chunk_client_destroy_entity :: proc(state: ^Rep_Client_State, entity: ECS.Entity) {
	if state == nil || entity == ECS.ENTITY_INVALID do return
	mapped_key: ECS.Entity
	has_mapping := false
	for server_entity, client_entity in state.entities {
		if client_entity == entity {
			mapped_key = server_entity
			has_mapping = true
		}
	}
	if has_mapping do delete_key(&state.entities, mapped_key)
	destroyed := entity
	_ = ECS.world_destroy_entity(state.world, &destroyed)
}

// chunk_client_apply_stream decodes a record stream into the client world.
// For snapshots the caller passes `new_list` so membership can be reconciled;
// for deltas new entities are claimed directly into `chunk`.
@(private = "file")
chunk_client_apply_stream :: proc(
	client: ^Rep_Chunk_Client,
	chunk: ECS.Chunk_ID,
	stream: []u8,
	new_list: ^[dynamic]ECS.Entity,
) -> (records: int, ok: bool) {
	if client == nil || client.state == nil || client.state.world == nil ||
	   client.registry == nil {
		return 0, false
	}
	state := client.state
	transform_id := ECS.component_id(ECS.Transform, &state.world.registry)
	offset := 0
	for offset < len(stream) {
		record, decoded := rep_chunk_decode_record(stream, &offset)
		if !decoded do return records, false
		if record.component == REP_CHUNK_COMPONENT_TERRAIN_PAGE {
			if client.terrain == nil do return records, false
			if !rep_terrain_client_apply_checkpoint(client.terrain, record.payload) {
				return records, false
			}
			records += 1
			continue
		}
		codec, found := rep_codec_find(client.registry, record.component)
		if !found do return records, false

		entity, exists := state.entities[record.entity]
		if !exists {
			entity = ECS.world_create_entity(state.world)
			if entity == ECS.ENTITY_INVALID do return records, false
			state.entities[record.entity] = entity
		}

		old_local: ECS.Transform_Local
		had_transform := false
		if client.has_tick && record.component == transform_id {
			old := ode.table__get_component_by_entity(&state.world.builtin.transform, entity)
			if old != nil {
				old_local = old.local
				had_transform = true
			}
		}

		if !codec.decode(state.world, entity, record.payload, codec.user_data) {
			return records, false
		}
		ECS.world_revision_touch(state.world, entity, record.component)

		if had_transform && client.has_tick && record.component == transform_id {
			updated := ode.table__get_component_by_entity(&state.world.builtin.transform, entity)
			if updated != nil {
				start_tick := u64(0)
				if client.current_tick > 0 do start_tick = client.current_tick - 1
				_ = rep_interpolator_track(
					&client.interpolator,
					entity,
					old_local,
					updated.local,
					start_tick,
					client.current_tick,
				)
			}
		}

		if new_list != nil {
			found_in_list := false
			for existing in new_list^ {
				if existing == entity {
					found_in_list = true
					break
				}
			}
			if !found_in_list do append(new_list, entity)
		} else {
			chunk_client_claim_entity(state, chunk, entity)
		}
		records += 1
	}
	return records, true
}

@(private = "file")
chunk_client_reconcile_snapshot_entities :: proc(
	state: ^Rep_Client_State,
	chunk: ECS.Chunk_ID,
	new_list: [dynamic]ECS.Entity,
) {
	if state == nil do return
	old_list := state.chunk_entities[chunk]
	state.chunk_entities[chunk] = new_list

	for entity in new_list {
		chunk_client_remove_entity_from_other_chunks(state, chunk, entity)
	}
	for old_entity in old_list {
		found_in_new := false
		for new_entity in new_list {
			if new_entity == old_entity {
				found_in_new = true
				break
			}
		}
		if found_in_new do continue
		if chunk_client_any_chunk_has(state, old_entity) do continue
		chunk_client_destroy_entity(state, old_entity)
	}
	delete(old_list)
}

rep_chunk_client_apply_message :: proc(
	client: ^Rep_Chunk_Client,
	message: ^Chunk_Server_Message,
) -> Chunk_Client_Error {
	if client == nil || message == nil do return .Bad_Input
	chunk := message.chunk

	switch message.kind {
	case .Granted:
		sub := chunk_client_ensure_sub(client, chunk)
		if sub == nil do return .Bad_Input
		sub.epoch = message.epoch
		sub.awaiting_snapshot = true
		return .None

	case .Denied:
		return .Denied

	case .EpochChanged:
		chunk_client_abort_prediction_for_chunk(client, chunk)
		sub := chunk_client_ensure_sub(client, chunk)
		if sub == nil do return .Bad_Input
		sub.epoch = message.epoch
		sub.last_seq = 0
		sub.assembling = false
		sub.awaiting_snapshot = true
		sub.next_page = 0
		clear(&sub.assemble)
		rep_terrain_client_clear_deferred(client.terrain, chunk)
		return .None

	case .SnapshotBegin:
		sub := chunk_client_ensure_sub(client, chunk)
		if sub == nil do return .Bad_Input
		if sub.epoch != ECS.CHUNK_EPOCH_NONE && message.epoch != ECS.CHUNK_EPOCH_NONE &&
		   sub.epoch != message.epoch {
			// The server resynced at a newer epoch; abort prediction before
			// adopting the new baseline.
			chunk_client_abort_prediction_for_chunk(client, chunk)
		}
		sub.epoch = message.epoch
		sub.expected = Snapshot_Begin {
			chunk        = message.chunk,
			epoch        = message.epoch,
			entity_count = message.entity_count,
			record_count = message.record_count,
			byte_size    = message.byte_size,
			hash         = message.hash,
			page         = message.page,
			pages        = message.pages,
		}
		sub.assembling = true
		sub.awaiting_snapshot = true
		sub.next_page = 0
		clear(&sub.assemble)
		return .None

	case .SnapshotPage:
		sub := chunk_client_find_sub(client, chunk)
		if sub == nil || !sub.assembling do return .Unknown_Subscription
		if message.epoch != sub.expected.epoch do return .Epoch_Mismatch
		if message.page != sub.next_page do return .Out_Of_Order
		if len(sub.assemble) + len(message.bytes) > int(sub.expected.byte_size) {
			return .Bad_Snapshot
		}
		append(&sub.assemble, ..message.bytes)
		sub.next_page += 1
		return .None

	case .SnapshotEnd:
		sub := chunk_client_find_sub(client, chunk)
		if sub == nil || !sub.assembling do return .Unknown_Subscription
		if message.epoch != sub.expected.epoch do return .Epoch_Mismatch
		if sub.next_page != sub.expected.pages do return .Bad_Snapshot
		if len(sub.assemble) != int(sub.expected.byte_size) do return .Bad_Snapshot
		computed := rep_chunk_snapshot_hash(
			sub.expected.chunk,
			sub.expected.epoch,
			sub.expected.entity_count,
			sub.expected.record_count,
			sub.assemble[:],
		)
		if computed != sub.expected.hash || computed != message.hash do return .Hash_Mismatch

		new_list := make([dynamic]ECS.Entity, 0, int(sub.expected.entity_count), client.allocator)
		records, decoded := chunk_client_apply_stream(client, chunk, sub.assemble[:], &new_list)
		if !decoded || records != int(sub.expected.record_count) ||
		   len(new_list) != int(sub.expected.entity_count) {
			delete(new_list)
			return .Decode_Failed
		}
		chunk_client_reconcile_snapshot_entities(client.state, chunk, new_list)
		sub.assembling = false
		sub.awaiting_snapshot = false
		sub.last_seq = 0
		sub.epoch = message.epoch
		clear(&sub.assemble)
		if !rep_terrain_client_flush_deferred(client.terrain, chunk) {
			return .Decode_Failed
		}
		return .None

	case .Delta:
		sub := chunk_client_find_sub(client, chunk)
		if sub == nil do return .Unknown_Subscription
		if message.epoch != sub.epoch do return .Epoch_Mismatch
		if message.seq <= sub.last_seq do return .Out_Of_Order
		if message.baseline_seq > sub.last_seq do return .Stale_Baseline
		_, decoded := chunk_client_apply_stream(client, chunk, message.bytes[:], nil)
		if !decoded do return .Decode_Failed
		sub.last_seq = message.seq
		return .None

	case .TerrainCommand:
		sub := chunk_client_find_sub(client, chunk)
		if sub == nil do return .Unknown_Subscription
		if message.epoch != sub.epoch do return .Epoch_Mismatch
		if client.terrain == nil do return .Decode_Failed
		if sub.awaiting_snapshot || sub.assembling {
			if !rep_terrain_client_queue_commands(client.terrain, chunk, message.bytes[:]) {
				return .Decode_Failed
			}
			return .None
		}
		if !rep_terrain_client_apply_commands(client.terrain, message.bytes[:]) {
			return .Decode_Failed
		}
		return .None

	case .TerrainCheckpoint:
		sub := chunk_client_find_sub(client, chunk)
		if sub == nil do return .Unknown_Subscription
		if message.epoch != sub.epoch do return .Epoch_Mismatch
		if client.terrain == nil do return .Decode_Failed
		if sub.awaiting_snapshot || sub.assembling {
			// The snapshot that is in flight carries a fresher checkpoint.
			return .None
		}
		if !rep_terrain_client_apply_checkpoint(client.terrain, message.bytes[:]) {
			return .Decode_Failed
		}
		return .None
	}
	return .None
}

rep_chunk_client_last_seq :: proc(
	client: ^Rep_Chunk_Client,
	chunk: ECS.Chunk_ID,
) -> (seq: u64, ok: bool) {
	sub := chunk_client_find_sub(client, chunk)
	if sub == nil do return 0, false
	return sub.last_seq, true
}

rep_chunk_client_subscription_epoch :: proc(
	client: ^Rep_Chunk_Client,
	chunk: ECS.Chunk_ID,
) -> (epoch: ECS.Chunk_Epoch, ok: bool) {
	sub := chunk_client_find_sub(client, chunk)
	if sub == nil do return ECS.CHUNK_EPOCH_NONE, false
	return sub.epoch, true
}

rep_chunk_client_chunk_entities :: proc(
	client: ^Rep_Chunk_Client,
	chunk: ECS.Chunk_ID,
) -> []ECS.Entity {
	if client == nil || client.state == nil do return nil
	list := client.state.chunk_entities[chunk]
	return list[:]
}

// rep_chunk_client_release removes a chunk baseline from the receive side and
// destroys its client entities unless another client chunk still claims them.
rep_chunk_client_release :: proc(
	client: ^Rep_Chunk_Client,
	chunk: ECS.Chunk_ID,
) -> (destroyed: int, ok: bool) {
	if client == nil || client.state == nil || chunk == ECS.CHUNK_INVALID do return 0, false
	sub := chunk_client_find_sub(client, chunk)
	if sub == nil do return 0, false

	list := client.state.chunk_entities[chunk]
	if client.prediction != nil {
		for entity in list {
			_ = rep_prediction_client_abort_local_entity(client.prediction, entity)
		}
	}
	rep_terrain_client_clear_deferred(client.terrain, chunk)
	delete_key(&client.state.chunk_entities, chunk)
	for entity in list {
		if chunk_client_any_chunk_has(client.state, entity) do continue
		chunk_client_destroy_entity(client.state, entity)
		rep_interpolator_remove(&client.interpolator, entity)
		destroyed += 1
	}
	delete(list)

	delete_key(&client.subscriptions, chunk)
	delete(sub.assemble)
	free(sub, client.allocator)
	return destroyed, true
}

// Helper for loopback tests/transports: drains the server outbox into the
// client, returning the number of applied messages and the first error.
rep_chunk_client_apply_outbox :: proc(
	client: ^Rep_Chunk_Client,
	server: ^Rep_Chunk_Server,
) -> (applied: int, first_error: Chunk_Client_Error) {
	if client == nil || server == nil do return 0, .Bad_Input
	for i in 0 ..< len(server.outbox) {
		message := &server.outbox[i]
		err := rep_chunk_client_apply_message(client, message)
		if err != .None && first_error == .None do first_error = err
		if err == .None do applied += 1
	}
	return applied, first_error
}

// Package-level helpers used by the terrain deformation layer to share the
// chunk server's outbox, byte budget and client accounting.
rep_chunk_server_emit_message :: proc(
	server: ^Rep_Chunk_Server,
	client: Client_ID,
	message: Chunk_Server_Message,
) -> bool {
	if server == nil do return false
	rec := chunk_server_ensure_client(server, client)
	if rec == nil do return false
	return chunk_server_emit(server, rec, message)
}

rep_chunk_server_client_bytes_this_update :: proc(
	server: ^Rep_Chunk_Server,
	client: Client_ID,
) -> int {
	rec := chunk_server_find_client(server, client)
	if rec == nil do return 0
	return rec.bytes_sent_this_update
}
