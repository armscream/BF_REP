// BF_REP/Replay.odin
//
// Deterministic replay recorder and state digests. A replay is an ordered log of
// simulation ticks, client input packets and terrain brush commands; encoding is
// explicit little-endian and reuses the wire codecs for the payloads. The state
// digests hash authoritative server state through the same codecs so two runs
// (or platforms) can be compared without relying on memory layout or map order.

package BF_REP

import "base:runtime"
import "core:slice"
import ECS "../BF_ECS"
import ode "../BF_ECS/ode_ecs/src"

// ============================================================================
// Deterministic state digest
// ============================================================================

REP_STATE_DIGEST_OFFSET :: u64(14695981039346656037)
REP_STATE_DIGEST_PRIME  :: u64(1099511628211)

Rep_State_Digest :: struct {
	hash: u64,
}

rep_state_digest_init :: proc() -> Rep_State_Digest {
	return Rep_State_Digest{hash = REP_STATE_DIGEST_OFFSET}
}

rep_state_digest_bytes :: proc(digest: ^Rep_State_Digest, data: []u8) {
	if digest == nil do return
	h := digest.hash
	for b in data {
		h ~= u64(b)
		h *= REP_STATE_DIGEST_PRIME
	}
	digest.hash = h
}

@(private = "file")
rep_state_digest_u64 :: proc(digest: ^Rep_State_Digest, value: u64) {
	if digest == nil do return
	h := digest.hash
	for i in 0 ..< 8 {
		h ~= (value >> (u64(i) * 8)) & 0xFF
		h *= REP_STATE_DIGEST_PRIME
	}
	digest.hash = h
}

@(private = "file")
rep_state_digest_u32 :: proc(digest: ^Rep_State_Digest, value: u32) {
	rep_state_digest_u64(digest, u64(value))
}

@(private = "file")
rep_state_digest_f32 :: proc(digest: ^Rep_State_Digest, value: f32) {
	rep_state_digest_u32(digest, transmute(u32)value)
}

@(private = "file")
rep_state_digest_entity_less :: proc(a, b: ECS.Entity) -> bool {
	if a.ix != b.ix do return a.ix < b.ix
	return uint(a.gen) < uint(b.gen)
}

@(private = "file")
rep_state_digest_entry_less :: proc(a, b: Rep_Entry) -> bool {
	return a.component < b.component
}

// rep_state_digest_world hashes every replicated component of every entity in
// `table`, sorted by entity and component id, using the registered codecs.
rep_state_digest_world :: proc(
	digest: ^Rep_State_Digest,
	world: ^ECS.World,
	table: ^ode.Table(Rep_Component),
	registry: ^Rep_Codec_Registry,
) -> bool {
	if digest == nil || world == nil || table == nil || registry == nil do return false
	entities := make([dynamic]ECS.Entity, 0, 64, context.allocator)
	defer delete(entities)
	for entity in ode.table__entities_slice(table) {
		if !ECS.world_entity_is_alive(world, entity) do continue
		append(&entities, entity)
	}
	slice.sort_by(entities[:], rep_state_digest_entity_less)
	rep_state_digest_u64(digest, u64(len(entities)))

	payload: [dynamic]u8
	defer delete(payload)
	for entity in entities {
		declaration := ode.table__get_component_by_entity(table, entity)
		if declaration == nil do continue
		count := min(int(declaration.count), REP_MAX_COMPONENTS)
		entries: [REP_MAX_COMPONENTS]Rep_Entry
		for i in 0 ..< count do entries[i] = declaration.entries[i]
		slice.sort_by(entries[:count], rep_state_digest_entry_less)

		rep_state_digest_u32(digest, u32(entity.ix))
		rep_state_digest_u32(digest, u32(entity.gen))
		rep_state_digest_u32(digest, u32(count))
		for i in 0 ..< count {
			entry := entries[i]
			codec, found := rep_codec_find(registry, entry.component)
			if !found do return false
			clear(&payload)
			if !codec.encode(world, entity, &payload, codec.user_data) do return false
			rep_state_digest_u32(digest, u32(entry.component))
			rep_state_digest_u64(digest, u64(len(payload)))
			rep_state_digest_bytes(digest, payload[:])
		}
	}
	return true
}

@(private = "file")
rep_state_page_key_less :: proc(a, b: Terrain_Page_Key) -> bool {
	if a.region != b.region do return a.region < b.region
	if a.page_x != b.page_x do return a.page_x < b.page_x
	return a.page_z < b.page_z
}

// rep_state_digest_terrain_server hashes the backend page deltas and region
// sequences in deterministic key order.
rep_state_digest_terrain_server :: proc(
	digest: ^Rep_State_Digest,
	server: ^Rep_Terrain_Server,
) -> bool {
	if digest == nil || server == nil do return false
	if server.backend.capture_page == nil do return false

	keys := make([dynamic]Terrain_Page_Key, 0, len(server.pages), context.allocator)
	defer delete(keys)
	for key in server.pages do append(&keys, key)
	slice.sort_by(keys[:], rep_state_page_key_less)
	rep_state_digest_u64(digest, u64(len(keys)))

	for key in keys {
		page, exists := server.pages[key]
		if !exists do return false
		captured: Terrain_Deform_Page
		if !server.backend.capture_page(server.backend.user, key, &captured) do return false
		rep_state_digest_u32(digest, key.region)
		rep_state_digest_u32(digest, key.page_x)
		rep_state_digest_u32(digest, key.page_z)
		rep_state_digest_u64(digest, u64(page.chunk))
		rep_state_digest_u64(digest, page.sequence)
		rep_state_digest_u32(digest, u32(captured.width))
		rep_state_digest_u32(digest, u32(captured.height))
		rep_state_digest_f32(digest, captured.offset)
		rep_state_digest_f32(digest, captured.scale)
		rep_state_digest_u64(digest, u64(len(captured.samples)))
		for sample in captured.samples {
			rep_state_digest_u64(digest, u64(transmute(u16)sample))
		}
	}

	region_ids := make([dynamic]u32, 0, len(server.regions), context.allocator)
	defer delete(region_ids)
	for id in server.regions do append(&region_ids, id)
	slice.sort(region_ids[:])
	rep_state_digest_u64(digest, u64(len(region_ids)))
	for id in region_ids {
		region, exists := server.regions[id]
		if !exists do return false
		rep_state_digest_u32(digest, id)
		rep_state_digest_u64(digest, region.last_seq)
		rep_state_digest_u64(digest, u64(len(region.command_log)))
	}
	return true
}

@(private = "file")
Replay_Prediction_Index :: struct {
	index:  int,
	entity: ECS.Entity,
}

@(private = "file")
replay_prediction_index_less :: proc(a, b: Replay_Prediction_Index) -> bool {
	if a.entity.ix != b.entity.ix do return a.entity.ix < b.entity.ix
	return uint(a.entity.gen) < uint(b.entity.gen)
}

@(private = "file")
rep_state_digest_move_state :: proc(digest: ^Rep_State_Digest, state: Rep_Move_State) {
	rep_state_digest_f32(digest, state.position.x)
	rep_state_digest_f32(digest, state.position.y)
	rep_state_digest_f32(digest, state.position.z)
	rep_state_digest_f32(digest, state.velocity.x)
	rep_state_digest_f32(digest, state.velocity.y)
	rep_state_digest_f32(digest, state.velocity.z)
	rep_state_digest_f32(digest, state.yaw)
	rep_state_digest_u32(digest, u32(state.interact_count))
}

rep_state_digest_prediction_server :: proc(
	digest: ^Rep_State_Digest,
	server: ^Rep_Prediction_Server,
) -> bool {
	if digest == nil || server == nil do return false
	rep_state_digest_u64(digest, server.tick)
	rep_state_digest_u64(digest, server.applied_inputs)
	rep_state_digest_u64(digest, server.rejected_inputs)
	rep_state_digest_u64(digest, u64(len(server.entities)))

	indices := make([dynamic]Replay_Prediction_Index, 0, len(server.entities), context.allocator)
	defer delete(indices)
	for &entry, i in server.entities {
		append(&indices, Replay_Prediction_Index{index = i, entity = entry.entity})
	}
	slice.sort_by(indices[:], replay_prediction_index_less)
	for item in indices {
		entry := &server.entities[item.index]
		rep_state_digest_u32(digest, u32(item.entity.ix))
		rep_state_digest_u32(digest, u32(item.entity.gen))
		rep_state_digest_u32(digest, u32(entry.owner))
		rep_state_digest_u64(digest, entry.last_processed_seq)
		rep_state_digest_u32(digest, entry.has_state ? 1 : 0)
		rep_state_digest_move_state(digest, entry.state)
		rep_state_digest_u64(digest, u64(len(entry.pending)))
		for command in entry.pending {
			rep_state_digest_u64(digest, command.seq)
			rep_state_digest_u32(digest, u32(transmute(u16)command.move_x))
			rep_state_digest_u32(digest, u32(transmute(u16)command.move_z))
			rep_state_digest_u32(digest, u32(command.yaw))
			rep_state_digest_u32(digest, u32(command.buttons))
		}
	}
	return true
}

// ============================================================================
// Replay log
// ============================================================================

REP_REPLAY_VERSION :: u8(1)
REP_REPLAY_MAX_EVENTS :: 1_000_000
REP_REPLAY_MAX_PAYLOAD_BYTES :: 1 << 20

Rep_Replay_Event_Kind :: enum u8 {
	Tick,
	Input,
	Terrain_Brush,
}

Rep_Replay_Event :: struct {
	kind:    Rep_Replay_Event_Kind,
	tick:    u64,
	client:  Client_ID,
	input:   Rep_Input_Packet,
	command: Terrain_Brush_Command,
}

Rep_Replay :: struct {
	allocator: runtime.Allocator,
	events:    [dynamic]Rep_Replay_Event,
	last_tick: u64,
	has_tick:  bool,
}

Rep_Replay_Tick_Proc :: proc(tick: u64, user_data: rawptr) -> bool
Rep_Replay_Input_Proc :: proc(
	client: Client_ID,
	packet: ^Rep_Input_Packet,
	user_data: rawptr,
) -> bool
Rep_Replay_Terrain_Proc :: proc(command: Terrain_Brush_Command, user_data: rawptr) -> bool

Rep_Replay_Handlers :: struct {
	tick:      Rep_Replay_Tick_Proc,
	input:     Rep_Replay_Input_Proc,
	terrain:   Rep_Replay_Terrain_Proc,
	user_data: rawptr,
}

rep_replay_init :: proc(replay: ^Rep_Replay, allocator := context.allocator) -> bool {
	if replay == nil do return false
	if replay.allocator.procedure != nil do return false
	replay^ = {}
	replay.allocator = allocator
	replay.events = make([dynamic]Rep_Replay_Event, 0, 16, allocator)
	return true
}

rep_replay_destroy :: proc(replay: ^Rep_Replay) {
	if replay == nil do return
	if replay.allocator.procedure == nil do return
	delete(replay.events)
	replay^ = {}
}

rep_replay_clear :: proc(replay: ^Rep_Replay) {
	if replay == nil do return
	clear(&replay.events)
	replay.last_tick = 0
	replay.has_tick = false
}

rep_replay_event_count :: proc(replay: ^Rep_Replay) -> int {
	if replay == nil do return 0
	return len(replay.events)
}

@(private = "file")
rep_replay_append_event :: proc(replay: ^Rep_Replay, event: Rep_Replay_Event) -> bool {
	if replay == nil || replay.allocator.procedure == nil do return false
	if len(replay.events) >= REP_REPLAY_MAX_EVENTS do return false
	if replay.has_tick && event.tick < replay.last_tick do return false
	append(&replay.events, event)
	replay.last_tick = event.tick
	replay.has_tick = true
	return true
}

rep_replay_record_tick :: proc(replay: ^Rep_Replay, tick: u64) -> bool {
	return rep_replay_append_event(replay, Rep_Replay_Event{kind = .Tick, tick = tick})
}

rep_replay_record_input :: proc(
	replay: ^Rep_Replay,
	tick: u64,
	client: Client_ID,
	packet: ^Rep_Input_Packet,
) -> bool {
	if client == CLIENT_SERVER || !rep_input_packet_valid(packet) do return false
	return rep_replay_append_event(replay, Rep_Replay_Event{
		kind   = .Input,
		tick   = tick,
		client = client,
		input  = packet^,
	})
}

rep_replay_record_terrain :: proc(
	replay: ^Rep_Replay,
	tick: u64,
	command: Terrain_Brush_Command,
) -> bool {
	if !rep_terrain_command_valid(command) do return false
	canonical := rep_terrain_command_quantize(command)
	if !rep_terrain_command_valid(canonical) do return false
	return rep_replay_append_event(replay, Rep_Replay_Event{
		kind    = .Terrain_Brush,
		tick    = tick,
		command = canonical,
	})
}

rep_replay_play :: proc(replay: ^Rep_Replay, handlers: Rep_Replay_Handlers) -> bool {
	if replay == nil do return false
	for &event in replay.events {
		switch event.kind {
		case .Tick:
			if handlers.tick == nil do return false
			if !handlers.tick(event.tick, handlers.user_data) do return false
		case .Input:
			if handlers.input == nil do return false
			if !handlers.input(event.client, &event.input, handlers.user_data) do return false
		case .Terrain_Brush:
			if handlers.terrain == nil do return false
			if !handlers.terrain(event.command, handlers.user_data) do return false
		}
	}
	return true
}

@(private = "file")
replay_put_u8 :: proc(out: ^[dynamic]u8, value: u8) {
	append(out, value)
}

@(private = "file")
replay_put_u32 :: proc(out: ^[dynamic]u8, value: u32) {
	for i in 0 ..< 4 do append(out, u8(value >> (u32(i) * 8)))
}

@(private = "file")
replay_put_u64 :: proc(out: ^[dynamic]u8, value: u64) {
	for i in 0 ..< 8 do append(out, u8(value >> (u64(i) * 8)))
}

@(private = "file")
replay_put_bytes :: proc(out: ^[dynamic]u8, data: []u8) {
	if len(data) == 0 do return
	start := len(out)
	resize(out, start + len(data))
	copy(out^[start:], data)
}

@(private = "file")
Replay_Reader :: struct {
	data:   []u8,
	offset: int,
}

@(private = "file")
replay_read_bytes :: proc(reader: ^Replay_Reader, count: int) -> ([]u8, bool) {
	if reader == nil || count < 0 || reader.offset + count > len(reader.data) {
		return nil, false
	}
	start := reader.offset
	reader.offset += count
	return reader.data[start:reader.offset], true
}

@(private = "file")
replay_read_u8 :: proc(reader: ^Replay_Reader) -> (u8, bool) {
	bytes, ok := replay_read_bytes(reader, 1)
	if !ok do return 0, false
	return bytes[0], true
}

@(private = "file")
replay_read_u32 :: proc(reader: ^Replay_Reader) -> (u32, bool) {
	bytes, ok := replay_read_bytes(reader, 4)
	if !ok do return 0, false
	value: u32
	for i in 0 ..< 4 do value |= u32(bytes[i]) << (u32(i) * 8)
	return value, true
}

@(private = "file")
replay_read_u64 :: proc(reader: ^Replay_Reader) -> (u64, bool) {
	bytes, ok := replay_read_bytes(reader, 8)
	if !ok do return 0, false
	value: u64
	for i in 0 ..< 8 do value |= u64(bytes[i]) << (u64(i) * 8)
	return value, true
}

rep_replay_encode :: proc(replay: ^Rep_Replay, out: ^[dynamic]u8) -> bool {
	if replay == nil || out == nil do return false
	if len(replay.events) > REP_REPLAY_MAX_EVENTS do return false
	clear(out)
	replay_put_u8(out, REP_REPLAY_VERSION)
	replay_put_u32(out, u32(len(replay.events)))

	scratch: [dynamic]u8
	defer delete(scratch)
	for &event in replay.events {
		replay_put_u8(out, u8(event.kind))
		replay_put_u64(out, event.tick)
		switch event.kind {
		case .Tick:
		case .Input:
			clear(&scratch)
			if !rep_wire_encode_input_packet(&event.input, &scratch) do return false
			replay_put_u32(out, u32(event.client))
			replay_put_u32(out, u32(len(scratch)))
			replay_put_bytes(out, scratch[:])
		case .Terrain_Brush:
			clear(&scratch)
			commands := [1]Terrain_Brush_Command{event.command}
			if !rep_terrain_encode_commands(commands[:], &scratch) do return false
			replay_put_u32(out, u32(len(scratch)))
			replay_put_bytes(out, scratch[:])
		}
	}
	return true
}

@(private = "file")
replay_decode_fail :: proc(replay: ^Rep_Replay) -> bool {
	rep_replay_destroy(replay)
	return false
}

rep_replay_decode :: proc(
	data: []u8,
	out: ^Rep_Replay,
	allocator := context.allocator,
) -> bool {
	if out == nil || len(data) < 5 do return false
	if !rep_replay_init(out, allocator) do return false

	reader := Replay_Reader{data = data}
	version, ok_version := replay_read_u8(&reader)
	if !ok_version || version != REP_REPLAY_VERSION do return replay_decode_fail(out)
	count_raw, ok_count := replay_read_u32(&reader)
	if !ok_count || count_raw > u32(REP_REPLAY_MAX_EVENTS) do return replay_decode_fail(out)
	count := int(count_raw)
	if count > (len(data) - reader.offset) / 9 do return replay_decode_fail(out)
	delete(out.events)
	out.events = make([dynamic]Rep_Replay_Event, 0, count, allocator)

	commands: [dynamic]Terrain_Brush_Command
	defer delete(commands)
	for _ in 0 ..< count {
		raw_kind, ok_kind := replay_read_u8(&reader)
		if !ok_kind || raw_kind > u8(Rep_Replay_Event_Kind.Terrain_Brush) {
			return replay_decode_fail(out)
		}
		tick, ok_tick := replay_read_u64(&reader)
		if !ok_tick do return replay_decode_fail(out)
		event := Rep_Replay_Event{kind = Rep_Replay_Event_Kind(raw_kind), tick = tick}
		switch event.kind {
		case .Tick:
		case .Input:
			client_raw, ok_client := replay_read_u32(&reader)
			if !ok_client do return replay_decode_fail(out)
			length_raw, ok_length := replay_read_u32(&reader)
			if !ok_length || length_raw > u32(REP_REPLAY_MAX_PAYLOAD_BYTES) {
				return replay_decode_fail(out)
			}
			payload, ok_payload := replay_read_bytes(&reader, int(length_raw))
			if !ok_payload do return replay_decode_fail(out)
			if !rep_wire_decode_input_packet(payload, &event.input) do return replay_decode_fail(out)
			if client_raw == u32(CLIENT_SERVER) do return replay_decode_fail(out)
			event.client = Client_ID(client_raw)
		case .Terrain_Brush:
			length_raw, ok_length := replay_read_u32(&reader)
			if !ok_length || length_raw > u32(REP_REPLAY_MAX_PAYLOAD_BYTES) {
				return replay_decode_fail(out)
			}
			payload, ok_payload := replay_read_bytes(&reader, int(length_raw))
			if !ok_payload do return replay_decode_fail(out)
			if !rep_terrain_decode_commands(payload, &commands) || len(commands) != 1 {
				return replay_decode_fail(out)
			}
			event.command = commands[0]
			if !rep_terrain_command_valid(event.command) do return replay_decode_fail(out)
		}
		if !rep_replay_append_event(out, event) do return replay_decode_fail(out)
	}
	if reader.offset != len(data) do return replay_decode_fail(out)
	return true
}
