// BF_REP/Replication.odin
//
// Record path for replicated component state. Codecs are registered per
// component and own the quantized wire layout (with a documented error budget).
// The server turns ECS dirty keys plus Continuous declarations into a delta
// packet; the client applies records into a receive-side world and touches the
// matching component revisions so RepNotify sees the change.

package BF_REP

import "base:runtime"
import "core:mem"
import ECS "../BF_ECS"
import ode "../BF_ECS/ode_ecs/src"
import mth "../../Core/BF_Math"

// ================================
// COMPONENT CODECS
// ================================

Rep_Encode_Proc :: proc(
	world: ^ECS.World,
	entity: ECS.Entity,
	out: ^[dynamic]u8,
	user_data: rawptr,
) -> bool

Rep_Decode_Proc :: proc(
	world: ^ECS.World,
	entity: ECS.Entity,
	payload: []u8,
	user_data: rawptr,
) -> bool

Rep_Codec :: struct {
	encode:    Rep_Encode_Proc,
	decode:    Rep_Decode_Proc,
	max_error: f32,
	user_data: rawptr,
}

Rep_Codec_Registry :: struct {
	allocator: runtime.Allocator,
	codecs:    map[ECS.Component_ID]Rep_Codec,
}

rep_codec_registry_init :: proc(
	registry: ^Rep_Codec_Registry,
	allocator := context.allocator,
) -> bool {
	if registry == nil do return false
	if registry.allocator.procedure != nil do return false
	registry.allocator = allocator
	registry.codecs = make(map[ECS.Component_ID]Rep_Codec, allocator)
	return true
}

rep_codec_registry_destroy :: proc(registry: ^Rep_Codec_Registry) {
	if registry == nil do return
	delete(registry.codecs)
	registry^ = {}
}

rep_codec_register :: proc(
	registry: ^Rep_Codec_Registry,
	component: ECS.Component_ID,
	codec: Rep_Codec,
) -> bool {
	if registry == nil || component == ECS.COMPONENT_INVALID do return false
	if codec.encode == nil || codec.decode == nil do return false
	registry.codecs[component] = codec
	return true
}

rep_codec_find :: proc(registry: ^Rep_Codec_Registry, component: ECS.Component_ID) -> (Rep_Codec, bool) {
	if registry == nil || component == ECS.COMPONENT_INVALID do return {}, false
	codec, ok := registry.codecs[component]
	return codec, ok
}

// Codecs append their wire bytes through this helper. `data` is borrowed and
// only read for the duration of the call.
rep_encode_append :: proc(out: ^[dynamic]u8, data: rawptr, count: int) -> bool {
	if out == nil || count < 0 do return false
	if count == 0 do return true
	if data == nil do return false
	start := len(out)
	resize(out, start + count)
	mem.copy(raw_data(out^[start:]), data, count)
	return true
}

// ================================
// BUILT-IN TRANSFORM CODEC
// ================================

Rep_Transform_Codec_Config :: struct {
	position_min: mth.Vec3,
	position_max: mth.Vec3,
	scale_min:    mth.Vec3,
	scale_max:    mth.Vec3,
}

Rep_Transform_Wire :: struct {
	position: Rep_Quantized_Vec3,
	scale:    Rep_Quantized_Vec3,
	rotation: Rep_Quantized_Quat,
}

@(private = "file")
rep_transform_quant_error :: proc(config: ^Rep_Transform_Codec_Config) -> f32 {
	return max(
		max(
			rep_position_error(config.position_min, config.position_max),
			rep_position_error(config.scale_min, config.scale_max),
		),
		REP_QUAT_QUANT_MAX_ERROR,
	)
}

rep_transform_codec :: proc(config: ^Rep_Transform_Codec_Config) -> Rep_Codec {
	if config == nil do return {}
	return Rep_Codec{
		encode    = rep_transform_encode,
		decode    = rep_transform_decode,
		max_error = rep_transform_quant_error(config),
		user_data = rawptr(config),
	}
}

rep_transform_encode :: proc(
	world: ^ECS.World,
	entity: ECS.Entity,
	out: ^[dynamic]u8,
	user_data: rawptr,
) -> bool {
	tables := ECS.world_builtin_tables(world)
	config := cast(^Rep_Transform_Codec_Config)user_data
	if tables == nil || config == nil || out == nil do return false
	component := ode.table__get_component_by_entity(&tables.transform, entity)
	if component == nil do return false
	wire := Rep_Transform_Wire {
		position = rep_quantize_position(component.local.position, config.position_min, config.position_max),
		scale    = rep_quantize_position(component.local.scale, config.scale_min, config.scale_max),
		rotation = rep_quantize_rotation(component.local.rotation),
	}
	return rep_encode_append(out, &wire, size_of(Rep_Transform_Wire))
}

rep_transform_decode :: proc(
	world: ^ECS.World,
	entity: ECS.Entity,
	payload: []u8,
	user_data: rawptr,
) -> bool {
	tables := ECS.world_builtin_tables(world)
	config := cast(^Rep_Transform_Codec_Config)user_data
	if tables == nil || config == nil || len(payload) != size_of(Rep_Transform_Wire) do return false
	wire: Rep_Transform_Wire
	mem.copy(&wire, raw_data(payload), len(payload))
	component := ode.table__get_component_by_entity(&tables.transform, entity)
	if component == nil {
		added, err := ode.add_component(&tables.transform, entity)
		if err != nil do return false
		component = added
	}
	component.local = ECS.Transform_Local {
		position = rep_dequantize_position(wire.position, config.position_min, config.position_max),
		rotation = rep_dequantize_rotation(wire.rotation),
		scale    = rep_dequantize_position(wire.scale, config.scale_min, config.scale_max),
	}
	component.dirty = true
	return true
}

// ================================
// DELTA PACKETS
// ================================

Rep_Record :: struct {
	entity:    ECS.Entity,
	component: ECS.Component_ID,
	revision:  ECS.Component_Revision,
	offset:    int,
	length:    int,
}

Rep_Packet :: struct {
	allocator:          runtime.Allocator,
	bytes:              [dynamic]u8,
	records:            [dynamic]Rep_Record,
	// Stage 7: owned authoritative states + processed input sequences for the
	// receiving client (quantized on the wire).
	prediction_records: [dynamic]Rep_Prediction_Record,
}

rep_packet_init :: proc(packet: ^Rep_Packet, allocator := context.allocator) -> bool {
	if packet == nil do return false
	if packet.allocator.procedure != nil do return false
	packet.allocator = allocator
	packet.bytes = make([dynamic]u8, 0, 256, allocator)
	packet.records = make([dynamic]Rep_Record, 0, 16, allocator)
	packet.prediction_records = make([dynamic]Rep_Prediction_Record, 0, 4, allocator)
	return true
}

rep_packet_destroy :: proc(packet: ^Rep_Packet) {
	if packet == nil do return
	delete(packet.bytes)
	delete(packet.records)
	delete(packet.prediction_records)
	packet^ = {}
}

rep_packet_clear :: proc(packet: ^Rep_Packet) {
	if packet == nil do return
	clear(&packet.bytes)
	clear(&packet.records)
	clear(&packet.prediction_records)
}

// Per-client, per-component policy timing. The caller owns the map and keeps it
// across ticks.
Rep_Send_Key :: struct {
	client:    Client_ID,
	entity:    ECS.Entity,
	component: ECS.Component_ID,
}

@(private = "file")
rep_emit_change :: proc(
	world: ^ECS.World,
	registry: ^Rep_Codec_Registry,
	send_states: ^map[Rep_Send_Key]Rep_Send_State,
	client: Client_ID,
	entity: ECS.Entity,
	component: ECS.Component_ID,
	entry: Rep_Entry,
	revision: ECS.Component_Revision,
	changed: bool,
	tick: u64,
	out: ^Rep_Packet,
) -> (sent: bool, ok: bool) {
	codec, found := rep_codec_find(registry, component)
	if !found do return false, false
	key := Rep_Send_Key{client = client, entity = entity, component = component}
	state, exists := send_states^[key]
	if !exists do state = Rep_Send_State{}
	if !rep_should_send(entry.policy, &state, tick, changed, entry.rate_floor_ticks) {
		return false, true
	}
	start := len(out.bytes)
	if !codec.encode(world, entity, &out.bytes, codec.user_data) {
		resize(&out.bytes, start)
		return false, false
	}
	append(&out.records, Rep_Record{
		entity    = entity,
		component = component,
		revision  = revision,
		offset    = start,
		length    = len(out.bytes) - start,
	})
	rep_mark_sent(&state, tick)
	send_states^[key] = state
	return true, true
}

// rep_build_delta encodes the component changes visible to `client` into
// `out`: dirty ECS keys that match a Rep_Component entry and its ownership,
// plus Continuous entries that were not dirty this tick. The caller clears the
// ECS dirty key list after every client has been served.
rep_build_delta :: proc(
	world: ^ECS.World,
	table: ^ode.Table(Rep_Component),
	keys: []ECS.Revision_Key,
	client: Client_ID,
	owner_of: Rep_Owner_Query = nil,
	owner_data: rawptr = nil,
	registry: ^Rep_Codec_Registry = nil,
	send_states: ^map[Rep_Send_Key]Rep_Send_State = nil,
	tick: u64 = 0,
	out: ^Rep_Packet = nil,
) -> (count: int, ok: bool) {
	if world == nil || table == nil || registry == nil || send_states == nil || out == nil {
		return 0, false
	}
	changes := make([dynamic]Rep_Change, 0, 16, out.allocator)
	defer delete(changes)
	rep_gather_changes(world, table, keys, client, owner_of, owner_data, &changes)

	for change in changes {
		sent, emitted := rep_emit_change(
			world, registry, send_states, client,
			change.entity, change.component, change.entry,
			change.revision, true, tick, out,
		)
		if !emitted do return count, false
		if sent do count += 1
	}

	// Continuous components replicate every snapshot tick, not only when an ECS
	// writer touched them. Skip entries already handled by the dirty pass.
	for entity in ode.table__entities_slice(table) {
		declaration := ode.table__get_component_by_entity(table, entity)
		if declaration == nil do continue
		for i in 0 ..< int(declaration.count) {
			entry := declaration.entries[i]
			if entry.policy != .Continuous do continue
			already_dirty := false
			for change in changes {
				if change.entity == entity && change.component == entry.component {
					already_dirty = true
					break
				}
			}
			if already_dirty do continue
			owner := CLIENT_SERVER
			if owner_of != nil do owner = owner_of(entity, owner_data)
			if !rep_ownership_allows(entry.ownership, owner, client) do continue
			revision := ECS.world_revision_get(world, entity, entry.component)
			sent, emitted := rep_emit_change(
				world, registry, send_states, client,
				entity, entry.component, entry,
				revision, false, tick, out,
			)
			if !emitted do return count, false
			if sent do count += 1
		}
	}
	return count, true
}

// ================================
// CLIENT APPLY
// ================================

Rep_Client_State :: struct {
	allocator: runtime.Allocator,
	world:     ^ECS.World,
	// Server entity handle -> receive-side entity. An absent record creates the
	// entity on first apply (Stage 5 entity record path; chunk baselines are
	// Stage 6).
	entities:  map[ECS.Entity]ECS.Entity,
	// Chunk baseline ownership on the receive side, used for release cleanup
	// and migration (no ghosts).
	chunk_entities: map[ECS.Chunk_ID][dynamic]ECS.Entity,
}

rep_client_state_init :: proc(
	state: ^Rep_Client_State,
	world: ^ECS.World,
	allocator := context.allocator,
) -> bool {
	if state == nil || world == nil do return false
	if state.allocator.procedure != nil do return false
	state.allocator = allocator
	state.world = world
	state.entities = make(map[ECS.Entity]ECS.Entity, allocator)
	state.chunk_entities = make(map[ECS.Chunk_ID][dynamic]ECS.Entity, allocator)
	return true
}

rep_client_state_destroy :: proc(state: ^Rep_Client_State) {
	if state == nil do return
	for chunk in state.chunk_entities {
		list := state.chunk_entities[chunk]
		delete(list)
	}
	delete(state.chunk_entities)
	delete(state.entities)
	state^ = {}
}

// rep_apply_packet decodes each record into the receive-side world. The applied
// component revision is touched so the normal RepNotify collection can run.
rep_apply_packet :: proc(
	state: ^Rep_Client_State,
	registry: ^Rep_Codec_Registry,
	packet: ^Rep_Packet,
) -> (applied: int, ok: bool) {
	if state == nil || state.world == nil || registry == nil || packet == nil {
		return 0, false
	}
	for record in packet.records {
		if record.offset < 0 || record.length < 0 do return applied, false
		if record.offset + record.length > len(packet.bytes) do return applied, false
		codec, found := rep_codec_find(registry, record.component)
		if !found do return applied, false

		entity, exists := state.entities[record.entity]
		if !exists {
			entity = ECS.world_create_entity(state.world)
			if entity == ECS.ENTITY_INVALID do return applied, false
			state.entities[record.entity] = entity
		}
		payload := packet.bytes[record.offset:record.offset + record.length]
		if !codec.decode(state.world, entity, payload, codec.user_data) {
			return applied, false
		}
		ECS.world_revision_touch(state.world, entity, record.component)
		applied += 1
	}
	return applied, true
}
