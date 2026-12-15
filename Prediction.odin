// BF_REP/Prediction.odin
//
// Client input pipeline, owned-entity prediction and server reconciliation.
// Input commands are fixed-tick, sequenced and quantized; each input packet
// carries the last N unacked commands for loss tolerance. Server and client run
// the same deterministic mover (a game physics-backed step at runtime, the
// default kinematic step in tests). The client keeps a per-sequence prediction
// ring; authoritative snapshots carry the last processed input seq and the
// quantized owned state. A mismatch rewinds to the authoritative state, replays
// unacked inputs and smooths the visual transform over a fixed tick window.

package BF_REP

import "base:runtime"
import "core:math"
import "core:slice"
import ECS "../BF_ECS"
import ode "../BF_ECS/ode_ecs/src"
import mth "../../Core/BF_Math"

// ============================================================================
// Quantized input commands
// ============================================================================

REP_INPUT_HISTORY_MAX :: 8
REP_PREDICTION_RING_SIZE :: 64
REP_PREDICTION_PENDING_MAX :: 128

REP_INPUT_AXIS_STEPS :: 32767
REP_INPUT_YAW_STEPS :: 65535

REP_INPUT_AXIS_ERROR :: f32(1.0 / f32(REP_INPUT_AXIS_STEPS))
REP_INPUT_YAW_ERROR :: f32(math.PI / f32(REP_INPUT_YAW_STEPS))

Rep_Input_Button :: enum u8 {
	Jump,
	Sprint,
	Interact,
	Fire,
}

Rep_Input_Buttons :: bit_set[Rep_Input_Button; u16]

@(private = "file")
REP_INPUT_BUTTON_MASK :: u16(0xF)

Rep_Input_Sample :: struct {
	move_x:  f32,
	move_z:  f32,
	yaw:     f32,
	buttons: Rep_Input_Buttons,
}

Rep_Input_Command :: struct {
	seq:      u64,
	move_x:   i16,
	move_z:   i16,
	yaw:      u16,
	buttons:  u16,
}

Rep_Input_Packet :: struct {
	entity:   ECS.Entity,
	count:    u8,
	commands: [REP_INPUT_HISTORY_MAX]Rep_Input_Command,
}

rep_input_wrap_angle :: proc(angle: f32) -> f32 {
	two_pi := f32(2 * math.PI)
	x := math.mod(angle + f32(math.PI), two_pi)
	if x < 0 do x += two_pi
	return x - math.PI
}

rep_input_quantize_axis :: proc(value: f32) -> i16 {
	t := math.clamp(value, -1, 1)
	return i16(math.round(t * f32(REP_INPUT_AXIS_STEPS)))
}

rep_input_dequantize_axis :: proc(q: i16) -> f32 {
	return f32(q) / f32(REP_INPUT_AXIS_STEPS)
}

rep_input_quantize_yaw :: proc(angle: f32) -> u16 {
	wrapped := rep_input_wrap_angle(angle)
	t := (wrapped + math.PI) / (2 * math.PI)
	return u16(math.round(math.clamp(t, 0, 1) * f32(REP_INPUT_YAW_STEPS)))
}

rep_input_dequantize_yaw :: proc(q: u16) -> f32 {
	t := f32(q) / f32(REP_INPUT_YAW_STEPS)
	return t * 2 * math.PI - math.PI
}

rep_input_quantize :: proc(sample: Rep_Input_Sample) -> Rep_Input_Command {
	return Rep_Input_Command {
		move_x  = rep_input_quantize_axis(sample.move_x),
		move_z  = rep_input_quantize_axis(sample.move_z),
		yaw     = rep_input_quantize_yaw(sample.yaw),
		buttons = transmute(u16)sample.buttons & REP_INPUT_BUTTON_MASK,
	}
}

rep_input_unpack :: proc(cmd: Rep_Input_Command) -> Rep_Input_Sample {
	return Rep_Input_Sample {
		move_x  = rep_input_dequantize_axis(cmd.move_x),
		move_z  = rep_input_dequantize_axis(cmd.move_z),
		yaw     = rep_input_dequantize_yaw(cmd.yaw),
		buttons = transmute(Rep_Input_Buttons)(cmd.buttons & REP_INPUT_BUTTON_MASK),
	}
}

rep_input_command_valid :: proc(cmd: Rep_Input_Command) -> bool {
	if cmd.seq == 0 do return false
	if cmd.buttons & ~REP_INPUT_BUTTON_MASK != 0 do return false
	return true
}

rep_input_packet_valid :: proc(packet: ^Rep_Input_Packet) -> bool {
	if packet == nil do return false
	if packet.entity == ECS.ENTITY_INVALID do return false
	if int(packet.count) <= 0 || int(packet.count) > REP_INPUT_HISTORY_MAX do return false
	previous_seq := u64(0)
	for i in 0 ..< int(packet.count) {
		cmd := packet.commands[i]
		if !rep_input_command_valid(cmd) do return false
		if cmd.seq <= previous_seq do return false
		previous_seq = cmd.seq
	}
	return true
}

// ============================================================================
// Deterministic mover
// ============================================================================

Rep_Move_State :: struct {
	position:       mth.Vec3,
	velocity:       mth.Vec3,
	yaw:            f32,
	interact_count: u16,
}

Rep_Move_Step_Proc :: proc(
	state: ^Rep_Move_State,
	input: Rep_Input_Sample,
	dt: f32,
	user_data: rawptr,
)

Rep_Input_Validate_Proc :: proc(
	entity: ECS.Entity,
	input: Rep_Input_Sample,
	current: Rep_Move_State,
	candidate: Rep_Move_State,
	user_data: rawptr,
) -> bool

Rep_Prediction_Config :: struct {
	fixed_dt:            f32,
	move_speed:          f32,
	max_inputs_per_tick: u32,
	smoothing_ticks:     u32,
	correction_threshold: f32,
	position_min:        mth.Vec3,
	position_max:        mth.Vec3,
	velocity_min:        mth.Vec3,
	velocity_max:        mth.Vec3,
}

REP_PREDICTION_DEFAULT_CONFIG :: Rep_Prediction_Config {
	fixed_dt             = 1.0 / 60.0,
	move_speed           = 8.0,
	max_inputs_per_tick  = 4,
	smoothing_ticks      = 6,
	correction_threshold = 0.05,
	position_min         = {-1024, -1024, -1024},
	position_max         = {1024, 1024, 1024},
	velocity_min         = {-128, -128, -128},
	velocity_max         = {128, 128, 128},
}

@(private = "file")
rep_prediction_vec3_finite :: proc(v: mth.Vec3) -> bool {
	return !math.is_nan(v.x) && !math.is_inf(v.x) &&
		!math.is_nan(v.y) && !math.is_inf(v.y) &&
		!math.is_nan(v.z) && !math.is_inf(v.z)
}

rep_prediction_config_valid :: proc(config: Rep_Prediction_Config) -> bool {
	if math.is_nan(config.fixed_dt) || math.is_inf(config.fixed_dt) do return false
	if !(config.fixed_dt > 0) do return false
	if math.is_nan(config.move_speed) || math.is_inf(config.move_speed) do return false
	if !(config.move_speed > 0) do return false
	if config.max_inputs_per_tick == 0 do return false
	if math.is_nan(config.correction_threshold) || config.correction_threshold < 0 do return false
	if !rep_prediction_vec3_finite(config.position_min) ||
	   !rep_prediction_vec3_finite(config.position_max) ||
	   !rep_prediction_vec3_finite(config.velocity_min) ||
	   !rep_prediction_vec3_finite(config.velocity_max) {
		return false
	}
	for axis in 0 ..< 3 {
		if config.position_max[axis] <= config.position_min[axis] do return false
		if config.velocity_max[axis] <= config.velocity_min[axis] do return false
	}
	return true
}

// rep_default_move_step is the shared deterministic kinematic mover. A runtime
// physics-backed mover is supplied through the same Rep_Move_Step_Proc slot so
// server and client always execute identical movement code.
rep_default_move_step :: proc(
	state: ^Rep_Move_State,
	input: Rep_Input_Sample,
	dt: f32,
	user_data: rawptr,
) {
	if state == nil do return
	speed := f32(8.0)
	if user_data != nil {
		config := cast(^Rep_Prediction_Config)user_data
		if config != nil && config.move_speed > 0 do speed = config.move_speed
	}
	mx := math.clamp(input.move_x, -1, 1)
	mz := math.clamp(input.move_z, -1, 1)
	length_sq := mx * mx + mz * mz
	if length_sq > 1 {
		inv := 1 / math.sqrt(length_sq)
		mx *= inv
		mz *= inv
	}
	target := mth.Vec3{mx * speed, 0, mz * speed}
	state.velocity = target
	state.position = mth.Vec3 {
		state.position.x + target.x * dt,
		state.position.y + target.y * dt,
		state.position.z + target.z * dt,
	}
	state.yaw = rep_input_wrap_angle(input.yaw)
	if .Interact in input.buttons do state.interact_count += 1
}

@(private = "file")
rep_move_quat_from_yaw :: proc(yaw: f32) -> quaternion128 {
	half := yaw * 0.5
	return quaternion(w = math.cos(half), x = 0, y = math.sin(half), z = 0)
}

@(private = "file")
rep_move_yaw_from_quat :: proc(q: quaternion128) -> f32 {
	sin_y_cos_p := 2 * (q.w * q.y + q.x * q.z)
	cos_y_cos_p := 1 - 2 * (q.y * q.y + q.x * q.x)
	return math.atan2(sin_y_cos_p, cos_y_cos_p)
}

@(private = "file")
rep_move_state_from_transform :: proc(local: ECS.Transform_Local) -> Rep_Move_State {
	return Rep_Move_State {
		position = local.position,
		velocity = {},
		yaw      = rep_move_yaw_from_quat(local.rotation),
	}
}

// ============================================================================
// Quantized prediction state (snapshot payload)
// ============================================================================

Rep_Prediction_Wire :: struct {
	position:       Rep_Quantized_Vec3,
	velocity:       Rep_Quantized_Vec3,
	yaw:            u16,
	interact_count: u16,
}

Rep_Prediction_Record :: struct {
	entity:         ECS.Entity,
	last_input_seq: u64,
	wire:           Rep_Prediction_Wire,
}

rep_prediction_quantize_state :: proc(
	state: Rep_Move_State,
	config: ^Rep_Prediction_Config,
) -> Rep_Prediction_Wire {
	if config == nil do return {}
	return Rep_Prediction_Wire {
		position       = rep_quantize_position(state.position, config.position_min, config.position_max),
		velocity       = rep_quantize_position(state.velocity, config.velocity_min, config.velocity_max),
		yaw            = rep_input_quantize_yaw(state.yaw),
		interact_count = state.interact_count,
	}
}

rep_prediction_dequantize_state :: proc(
	wire: Rep_Prediction_Wire,
	config: ^Rep_Prediction_Config,
) -> Rep_Move_State {
	if config == nil do return {}
	return Rep_Move_State {
		position       = rep_dequantize_position(wire.position, config.position_min, config.position_max),
		velocity       = rep_dequantize_position(wire.velocity, config.velocity_min, config.velocity_max),
		yaw            = rep_input_dequantize_yaw(wire.yaw),
		interact_count = wire.interact_count,
	}
}

@(private = "file")
rep_prediction_record_less :: proc(a, b: Rep_Prediction_Record) -> bool {
	if a.entity.ix != b.entity.ix do return a.entity.ix < b.entity.ix
	return a.entity.gen < b.entity.gen
}

// ============================================================================
// Server authority
// ============================================================================

Rep_Prediction_Server_Settings :: struct {
	config:        Rep_Prediction_Config,
	mover:         Rep_Move_Step_Proc,
	mover_data:    rawptr,
	validate:      Rep_Input_Validate_Proc,
	validate_data: rawptr,
	owner_of:      Rep_Owner_Query,
	owner_data:    rawptr,
}

REP_PREDICTION_SERVER_DEFAULT_SETTINGS :: Rep_Prediction_Server_Settings {
	config = REP_PREDICTION_DEFAULT_CONFIG,
}

Rep_Prediction_Server_Entity :: struct {
	entity:             ECS.Entity,
	owner:              Client_ID,
	state:              Rep_Move_State,
	has_state:          bool,
	last_processed_seq: u64,
	pending:            [dynamic]Rep_Input_Command,
}

Rep_Prediction_Server :: struct {
	allocator:       runtime.Allocator,
	world:           ^ECS.World,
	config:          Rep_Prediction_Config,
	mover:           Rep_Move_Step_Proc,
	mover_data:      rawptr,
	validate:        Rep_Input_Validate_Proc,
	validate_data:   rawptr,
	owner_of:        Rep_Owner_Query,
	owner_data:      rawptr,
	entities:        [dynamic]Rep_Prediction_Server_Entity,
	entity_index:    map[ECS.Entity]int,
	tick:            u64,
	applied_inputs:  u64,
	rejected_inputs: u64,
}

rep_prediction_server_init :: proc(
	server: ^Rep_Prediction_Server,
	world: ^ECS.World,
	settings: Rep_Prediction_Server_Settings = REP_PREDICTION_SERVER_DEFAULT_SETTINGS,
	allocator := context.allocator,
) -> bool {
	if server == nil || world == nil do return false
	if allocator.procedure != nil && server.allocator.procedure != nil do return false
	if !rep_prediction_config_valid(settings.config) do return false
	server^ = {}
	server.allocator = allocator
	server.world = world
	server.config = settings.config
	server.mover = settings.mover
	server.mover_data = settings.mover_data
	server.validate = settings.validate
	server.validate_data = settings.validate_data
	server.owner_of = settings.owner_of
	server.owner_data = settings.owner_data
	if server.mover == nil {
		server.mover = rep_default_move_step
		server.mover_data = &server.config
	}
	server.entities = make([dynamic]Rep_Prediction_Server_Entity, 0, 4, allocator)
	server.entity_index = make(map[ECS.Entity]int, allocator)
	return true
}

rep_prediction_server_destroy :: proc(server: ^Rep_Prediction_Server) {
	if server == nil do return
	for &entity in server.entities {
		delete(entity.pending)
	}
	delete(server.entities)
	delete(server.entity_index)
	server^ = {}
}

rep_prediction_server_find :: proc(
	server: ^Rep_Prediction_Server,
	entity: ECS.Entity,
) -> (int, bool) {
	if server == nil do return -1, false
	index, exists := server.entity_index[entity]
	if !exists || index < 0 || index >= len(server.entities) do return -1, false
	return index, true
}

rep_prediction_server_track_entity :: proc(
	server: ^Rep_Prediction_Server,
	entity: ECS.Entity,
	owner: Client_ID,
) -> bool {
	if server == nil || server.world == nil || entity == ECS.ENTITY_INVALID do return false
	if owner == CLIENT_SERVER do return false
	if index, exists := rep_prediction_server_find(server, entity); exists {
		server.entities[index].owner = owner
		return true
	}
	transform := ode.table__get_component_by_entity(&server.world.builtin.transform, entity)
	if transform == nil do return false
	entry := Rep_Prediction_Server_Entity {
		entity    = entity,
		owner     = owner,
		state     = rep_move_state_from_transform(transform.local),
		has_state = true,
		pending   = make([dynamic]Rep_Input_Command, 0, 8, server.allocator),
	}
	append(&server.entities, entry)
	server.entity_index[entity] = len(server.entities) - 1
	return true
}

rep_prediction_server_remove_entity :: proc(server: ^Rep_Prediction_Server, entity: ECS.Entity) -> bool {
	index, exists := rep_prediction_server_find(server, entity)
	if !exists do return false
	delete(server.entities[index].pending)
	last := len(server.entities) - 1
	if index != last {
		server.entities[index] = server.entities[last]
		server.entity_index[server.entities[index].entity] = index
	}
	pop(&server.entities)
	delete_key(&server.entity_index, entity)
	return true
}

@(private = "file")
rep_prediction_server_apply_transform :: proc(
	server: ^Rep_Prediction_Server,
	entity: ECS.Entity,
	state: Rep_Move_State,
) -> bool {
	if server == nil || server.world == nil do return false
	tables := ECS.world_builtin_tables(server.world)
	if tables == nil do return false
	transform := ode.table__get_component_by_entity(&tables.transform, entity)
	if transform == nil do return false
	transform.local.position = state.position
	transform.local.rotation = rep_move_quat_from_yaw(state.yaw)
	transform.dirty = true
	ECS.world_chunk_touch_entity(server.world, entity)
	if transform_id := ECS.component_id(ECS.Transform, &server.world.registry);
	   transform_id != ECS.COMPONENT_INVALID {
		ECS.world_revision_touch(server.world, entity, transform_id)
	}
	return true
}

@(private = "file")
rep_prediction_pending_has_seq :: proc(
	pending: []Rep_Input_Command,
	seq: u64,
) -> bool {
	for cmd in pending {
		if cmd.seq == seq do return true
	}
	return false
}

@(private = "file")
rep_prediction_pending_insert :: proc(
	pending: ^[dynamic]Rep_Input_Command,
	cmd: Rep_Input_Command,
) {
	position := len(pending)
	for i in 0 ..< len(pending) {
		if pending[i].seq > cmd.seq {
			position = i
			break
		}
	}
	append(pending, cmd)
	for i := len(pending) - 1; i > position; i -= 1 {
		pending[i] = pending[i - 1]
	}
	pending[position] = cmd
}

// rep_prediction_server_ingest validates and queues an input packet for the
// client. Commands at or below the last processed sequence are ignored, so
// duplicate/retransmitted packets are idempotent. A packet for an entity not
// owned by that client is rejected.
rep_prediction_server_ingest :: proc(
	server: ^Rep_Prediction_Server,
	client: Client_ID,
	packet: ^Rep_Input_Packet,
) -> (queued: int, ok: bool) {
	if server == nil || server.world == nil || packet == nil do return 0, false
	if client == CLIENT_SERVER do return 0, false
	if !rep_input_packet_valid(packet) do return 0, false

	index, exists := rep_prediction_server_find(server, packet.entity)
	if !exists {
		if server.owner_of == nil do return 0, false
		if server.owner_of(packet.entity, server.owner_data) != client do return 0, false
		if !rep_prediction_server_track_entity(server, packet.entity, client) do return 0, false
		index, exists = rep_prediction_server_find(server, packet.entity)
		if !exists do return 0, false
	}
	entry := &server.entities[index]
	if entry.owner != client do return 0, false

	for i in 0 ..< int(packet.count) {
		cmd := packet.commands[i]
		if cmd.seq <= entry.last_processed_seq do continue
		if rep_prediction_pending_has_seq(entry.pending[:], cmd.seq) do continue
		if len(entry.pending) >= REP_PREDICTION_PENDING_MAX do return queued, false
		rep_prediction_pending_insert(&entry.pending, cmd)
		queued += 1
	}
	return queued, true
}

// rep_prediction_server_step applies queued inputs in sequence order (bounded
// per tick and fixed dt). A validator rejection still advances the processed
// sequence but leaves the authoritative state unchanged; the owning client
// detects the mismatch and rolls its prediction back.
rep_prediction_server_step :: proc(
	server: ^Rep_Prediction_Server,
	tick: u64,
) -> (applied: int, ok: bool) {
	if server == nil || server.world == nil do return 0, false
	server.tick = tick
	max_inputs := int(server.config.max_inputs_per_tick)
	for index in 0 ..< len(server.entities) {
		entry := &server.entities[index]
		processed := 0
		for processed < max_inputs && len(entry.pending) > 0 {
			cmd := entry.pending[0]
			copy(entry.pending[:len(entry.pending) - 1], entry.pending[1:])
			pop(&entry.pending)
			if cmd.seq <= entry.last_processed_seq do continue

			sample := rep_input_unpack(cmd)
			candidate := entry.state
			server.mover(&candidate, sample, server.config.fixed_dt, server.mover_data)
			accepted := true
			if server.validate != nil {
				accepted = server.validate(
					entry.entity, sample, entry.state, candidate, server.validate_data,
				)
			}
			entry.last_processed_seq = cmd.seq
			if accepted {
				entry.state = candidate
				rep_prediction_server_apply_transform(server, entry.entity, entry.state)
			} else {
				server.rejected_inputs += 1
			}
			server.applied_inputs += 1
			applied += 1
			processed += 1
		}
	}
	return applied, true
}

// rep_prediction_server_write_snapshot appends the client's owned authoritative
// states (quantized) and processed input sequences to a replication snapshot.
rep_prediction_server_write_snapshot :: proc(
	server: ^Rep_Prediction_Server,
	client: Client_ID,
	packet: ^Rep_Packet,
) -> int {
	if server == nil || packet == nil || client == CLIENT_SERVER do return 0
	start := len(packet.prediction_records)
	for &entry in server.entities {
		if entry.owner != client do continue
		append(&packet.prediction_records, Rep_Prediction_Record {
			entity         = entry.entity,
			last_input_seq = entry.last_processed_seq,
			wire           = rep_prediction_quantize_state(entry.state, &server.config),
		})
	}
	added := len(packet.prediction_records) - start
	if added > 1 {
		slice.sort_by(packet.prediction_records[start:], rep_prediction_record_less)
	}
	return added
}

rep_prediction_server_state :: proc(
	server: ^Rep_Prediction_Server,
	entity: ECS.Entity,
) -> (state: Rep_Move_State, last_processed_seq: u64, ok: bool) {
	index, exists := rep_prediction_server_find(server, entity)
	if !exists do return {}, 0, false
	entry := server.entities[index]
	return entry.state, entry.last_processed_seq, true
}

// ============================================================================
// Client prediction / reconciliation
// ============================================================================

Rep_Prediction_Ring_Entry :: struct {
	command:     Rep_Input_Command,
	state_after: Rep_Move_State,
}

Rep_Prediction_Ring :: struct {
	entries: [REP_PREDICTION_RING_SIZE]Rep_Prediction_Ring_Entry,
	head:    int,
	count:   int,
}

@(private = "file")
rep_prediction_ring_at :: proc(ring: ^Rep_Prediction_Ring, i: int) -> ^Rep_Prediction_Ring_Entry {
	slot := (ring.head + i) % REP_PREDICTION_RING_SIZE
	return &ring.entries[slot]
}

@(private = "file")
rep_prediction_ring_push :: proc(ring: ^Rep_Prediction_Ring, entry: Rep_Prediction_Ring_Entry) {
	if ring.count < REP_PREDICTION_RING_SIZE {
		slot := (ring.head + ring.count) % REP_PREDICTION_RING_SIZE
		ring.entries[slot] = entry
		ring.count += 1
		return
	}
	ring.entries[ring.head] = entry
	ring.head = (ring.head + 1) % REP_PREDICTION_RING_SIZE
}

@(private = "file")
rep_prediction_ring_find :: proc(
	ring: ^Rep_Prediction_Ring,
	seq: u64,
) -> (state: Rep_Move_State, ok: bool) {
	for i in 0 ..< ring.count {
		entry := rep_prediction_ring_at(ring, i)
		if entry.command.seq == seq do return entry.state_after, true
	}
	return {}, false
}

@(private = "file")
rep_prediction_ring_discard_through :: proc(ring: ^Rep_Prediction_Ring, seq: u64) {
	if ring == nil || ring.count == 0 do return
	temp: [REP_PREDICTION_RING_SIZE]Rep_Prediction_Ring_Entry
	kept := 0
	for i in 0 ..< ring.count {
		entry := rep_prediction_ring_at(ring, i)^
		if entry.command.seq <= seq do continue
		temp[kept] = entry
		kept += 1
	}
	ring.head = 0
	ring.count = kept
	for i in 0 ..< kept do ring.entries[i] = temp[i]
}

@(private = "file")
rep_prediction_ring_build_packet :: proc(
	ring: ^Rep_Prediction_Ring,
	entity: ECS.Entity,
	out: ^Rep_Input_Packet,
) -> bool {
	if ring == nil || out == nil do return false
	out^ = {}
	out.entity = entity
	if ring.count == 0 do return false
	start := max(0, ring.count - REP_INPUT_HISTORY_MAX)
	for i in start ..< ring.count {
		if int(out.count) >= REP_INPUT_HISTORY_MAX do break
		out.commands[int(out.count)] = rep_prediction_ring_at(ring, i).command
		out.count += 1
	}
	return out.count > 0
}

Rep_Predicted_Entity :: struct {
	server_entity:        ECS.Entity,
	local_entity:         ECS.Entity,
	state:                Rep_Move_State,
	initial_state:        Rep_Move_State,
	predicted_at_acked:   Rep_Move_State,
	visual:               Rep_Move_State,
	has_initial:          bool,
	has_predicted_at_acked: bool,
	current_seq:          u64,
	acked_seq:            u64,
	ring:                 Rep_Prediction_Ring,
	smoothing:            bool,
	smooth_left:          u32,
	smooth_total:         u32,
	smooth_offset_pos:    mth.Vec3,
	smooth_offset_yaw:    f32,
}

Rep_Prediction_Client_Settings :: struct {
	config:       Rep_Prediction_Config,
	mover:        Rep_Move_Step_Proc,
	mover_data:   rawptr,
	client_state: ^Rep_Client_State,
}

REP_PREDICTION_CLIENT_DEFAULT_SETTINGS :: Rep_Prediction_Client_Settings {
	config = REP_PREDICTION_DEFAULT_CONFIG,
}

Rep_Prediction_Client :: struct {
	allocator:    runtime.Allocator,
	world:        ^ECS.World,
	client_state: ^Rep_Client_State,
	config:       Rep_Prediction_Config,
	mover:        Rep_Move_Step_Proc,
	mover_data:   rawptr,
	entities:     [dynamic]Rep_Predicted_Entity,
	entity_index: map[ECS.Entity]int,
	tick:         u64,
	corrections:  u64,
}

rep_prediction_client_init :: proc(
	client: ^Rep_Prediction_Client,
	world: ^ECS.World,
	settings: Rep_Prediction_Client_Settings = REP_PREDICTION_CLIENT_DEFAULT_SETTINGS,
	allocator := context.allocator,
) -> bool {
	if client == nil || world == nil do return false
	if allocator.procedure != nil && client.allocator.procedure != nil do return false
	if !rep_prediction_config_valid(settings.config) do return false
	client^ = {}
	client.allocator = allocator
	client.world = world
	client.client_state = settings.client_state
	client.config = settings.config
	client.mover = settings.mover
	client.mover_data = settings.mover_data
	if client.mover == nil {
		client.mover = rep_default_move_step
		client.mover_data = &client.config
	}
	client.entities = make([dynamic]Rep_Predicted_Entity, 0, 4, allocator)
	client.entity_index = make(map[ECS.Entity]int, allocator)
	return true
}

rep_prediction_client_destroy :: proc(client: ^Rep_Prediction_Client) {
	if client == nil do return
	delete(client.entities)
	delete(client.entity_index)
	client^ = {}
}

rep_prediction_client_find :: proc(
	client: ^Rep_Prediction_Client,
	server_entity: ECS.Entity,
) -> (int, bool) {
	if client == nil do return -1, false
	index, exists := client.entity_index[server_entity]
	if !exists || index < 0 || index >= len(client.entities) do return -1, false
	return index, true
}

rep_prediction_client_is_tracking :: proc(
	client: ^Rep_Prediction_Client,
	server_entity: ECS.Entity,
) -> bool {
	_, exists := rep_prediction_client_find(client, server_entity)
	return exists
}

rep_prediction_client_track_entity :: proc(
	client: ^Rep_Prediction_Client,
	server_entity: ECS.Entity,
	local_entity: ECS.Entity = ECS.ENTITY_INVALID,
) -> bool {
	if client == nil || client.world == nil || server_entity == ECS.ENTITY_INVALID do return false
	if index, exists := rep_prediction_client_find(client, server_entity); exists {
		if local_entity != ECS.ENTITY_INVALID {
			client.entities[index].local_entity = local_entity
		}
		return true
	}
	local := local_entity
	if local == ECS.ENTITY_INVALID && client.client_state != nil {
		if mapped, ok := client.client_state.entities[server_entity]; ok {
			local = mapped
		}
	}
	if local == ECS.ENTITY_INVALID || !ECS.world_entity_is_alive(client.world, local) {
		return false
	}
	transform := ode.table__get_component_by_entity(&client.world.builtin.transform, local)
	if transform == nil {
		added, err := ode.add_component(&client.world.builtin.transform, local)
		if err != nil do return false
		transform = added
	}
	state := rep_move_state_from_transform(transform.local)
	entry := Rep_Predicted_Entity {
		server_entity = server_entity,
		local_entity  = local,
		state         = state,
		initial_state = state,
		visual        = state,
		has_initial   = true,
	}
	append(&client.entities, entry)
	client.entity_index[server_entity] = len(client.entities) - 1
	return true
}

@(private = "file")
rep_prediction_client_remove_at :: proc(client: ^Rep_Prediction_Client, index: int) -> bool {
	if client == nil || index < 0 || index >= len(client.entities) do return false
	removed := client.entities[index].server_entity
	last := len(client.entities) - 1
	if index != last {
		client.entities[index] = client.entities[last]
		client.entity_index[client.entities[index].server_entity] = index
	}
	pop(&client.entities)
	delete_key(&client.entity_index, removed)
	return true
}

rep_prediction_client_untrack_entity :: proc(
	client: ^Rep_Prediction_Client,
	server_entity: ECS.Entity,
) -> bool {
	index, exists := rep_prediction_client_find(client, server_entity)
	if !exists do return false
	return rep_prediction_client_remove_at(client, index)
}

// rep_prediction_client_abort_local_entity stops predicting a client entity,
// used when its chunk is released or its subscription epoch changes.
rep_prediction_client_abort_local_entity :: proc(
	client: ^Rep_Prediction_Client,
	local_entity: ECS.Entity,
) -> bool {
	if client == nil || local_entity == ECS.ENTITY_INVALID do return false
	aborted := false
	for index := len(client.entities) - 1; index >= 0; index -= 1 {
		if client.entities[index].local_entity != local_entity do continue
		rep_prediction_client_remove_at(client, index)
		aborted = true
	}
	return aborted
}

@(private = "file")
rep_prediction_client_update_visual :: proc(
	client: ^Rep_Prediction_Client,
	entry: ^Rep_Predicted_Entity,
) {
	if entry == nil do return
	if !entry.smoothing || entry.smooth_total == 0 || entry.smooth_left == 0 {
		entry.visual = entry.state
		return
	}
	alpha := f32(entry.smooth_left) / f32(entry.smooth_total)
	entry.visual = entry.state
	entry.visual.position = mth.Vec3 {
		entry.state.position.x + entry.smooth_offset_pos.x * alpha,
		entry.state.position.y + entry.smooth_offset_pos.y * alpha,
		entry.state.position.z + entry.smooth_offset_pos.z * alpha,
	}
	entry.visual.yaw = rep_input_wrap_angle(entry.state.yaw + entry.smooth_offset_yaw * alpha)
	entry.visual.interact_count = entry.state.interact_count
}

@(private = "file")
rep_prediction_client_apply_local_transform :: proc(
	client: ^Rep_Prediction_Client,
	entry: ^Rep_Predicted_Entity,
) -> bool {
	if client == nil || client.world == nil || entry == nil do return false
	if !ECS.world_entity_is_alive(client.world, entry.local_entity) do return false
	transform := ode.table__get_component_by_entity(
		&client.world.builtin.transform, entry.local_entity,
	)
	if transform == nil do return false
	transform.local.position = entry.visual.position
	transform.local.rotation = rep_move_quat_from_yaw(entry.visual.yaw)
	transform.dirty = true
	ECS.world_chunk_touch_entity(client.world, entry.local_entity)
	return true
}

@(private = "file")
rep_prediction_state_mismatch :: proc(
	predicted, authoritative: Rep_Move_State,
	config: Rep_Prediction_Config,
) -> bool {
	threshold := config.correction_threshold
	dx := predicted.position.x - authoritative.position.x
	dy := predicted.position.y - authoritative.position.y
	dz := predicted.position.z - authoritative.position.z
	if dx * dx + dy * dy + dz * dz > threshold * threshold do return true
	vx := predicted.velocity.x - authoritative.velocity.x
	vy := predicted.velocity.y - authoritative.velocity.y
	vz := predicted.velocity.z - authoritative.velocity.z
	if vx * vx + vy * vy + vz * vz > threshold * threshold do return true
	if abs(rep_input_wrap_angle(predicted.yaw - authoritative.yaw)) > threshold do return true
	if predicted.interact_count != authoritative.interact_count do return true
	return false
}

// rep_prediction_client_push_input predicts one fixed-tick input locally and
// returns the redundant input packet to send (last N unacked commands).
rep_prediction_client_push_input :: proc(
	client: ^Rep_Prediction_Client,
	server_entity: ECS.Entity,
	sample: Rep_Input_Sample,
) -> (packet: Rep_Input_Packet, ok: bool) {
	index, exists := rep_prediction_client_find(client, server_entity)
	if !exists do return {}, false
	entry := &client.entities[index]

	cmd := rep_input_quantize(sample)
	entry.current_seq += 1
	if entry.current_seq == 0 do entry.current_seq = 1
	cmd.seq = entry.current_seq

	// Client prediction uses the quantized sample so it matches the server input.
	quantized := rep_input_unpack(cmd)
	next_state := entry.state
	client.mover(&next_state, quantized, client.config.fixed_dt, client.mover_data)
	entry.state = next_state
	rep_prediction_ring_push(&entry.ring, Rep_Prediction_Ring_Entry {
		command     = cmd,
		state_after = next_state,
	})
	rep_prediction_client_update_visual(client, entry)
	rep_prediction_client_apply_local_transform(client, entry)
	if !rep_prediction_ring_build_packet(&entry.ring, server_entity, &packet) {
		return {}, false
	}
	return packet, true
}

rep_prediction_client_resend_input :: proc(
	client: ^Rep_Prediction_Client,
	server_entity: ECS.Entity,
) -> (packet: Rep_Input_Packet, ok: bool) {
	index, exists := rep_prediction_client_find(client, server_entity)
	if !exists do return {}, false
	entry := &client.entities[index]
	if !rep_prediction_ring_build_packet(&entry.ring, server_entity, &packet) {
		return {}, false
	}
	return packet, true
}

// rep_prediction_client_apply_authoritative reconciles one authoritative owned
// state. A mismatch rewinds and replays unacked inputs, then smooths the visual
// transform over the configured fixed tick window.
rep_prediction_client_apply_authoritative :: proc(
	client: ^Rep_Prediction_Client,
	server_entity: ECS.Entity,
	last_input_seq: u64,
	authoritative: Rep_Move_State,
) -> (corrected: bool, ok: bool) {
	index, exists := rep_prediction_client_find(client, server_entity)
	if !exists do return false, false
	entry := &client.entities[index]
	if last_input_seq < entry.acked_seq do return false, true

	predicted_at_ack := Rep_Move_State{}
	predict_known := false
	if last_input_seq == entry.acked_seq && entry.has_predicted_at_acked {
		predicted_at_ack = entry.predicted_at_acked
		predict_known = true
	} else if last_input_seq == 0 && entry.has_initial {
		predicted_at_ack = entry.initial_state
		predict_known = true
	} else if state_after, found := rep_prediction_ring_find(&entry.ring, last_input_seq);
	          found {
		predicted_at_ack = state_after
		predict_known = true
	}

	mismatch := !predict_known ||
		rep_prediction_state_mismatch(predicted_at_ack, authoritative, client.config)
	old_visual := entry.visual
	rep_prediction_ring_discard_through(&entry.ring, last_input_seq)

	if mismatch {
		state := authoritative
		for i in 0 ..< entry.ring.count {
			ring_entry := rep_prediction_ring_at(&entry.ring, i)
			sample := rep_input_unpack(ring_entry.command)
			client.mover(&state, sample, client.config.fixed_dt, client.mover_data)
			ring_entry.state_after = state
		}
		entry.state = state
		entry.predicted_at_acked = authoritative
		entry.has_predicted_at_acked = true
		if client.config.smoothing_ticks > 0 {
			entry.smoothing = true
			entry.smooth_total = client.config.smoothing_ticks
			entry.smooth_left = client.config.smoothing_ticks
			entry.smooth_offset_pos = mth.Vec3 {
				old_visual.position.x - state.position.x,
				old_visual.position.y - state.position.y,
				old_visual.position.z - state.position.z,
			}
			entry.smooth_offset_yaw = rep_input_wrap_angle(old_visual.yaw - state.yaw)
		} else {
			entry.smoothing = false
			entry.smooth_left = 0
			entry.smooth_total = 0
			entry.smooth_offset_pos = {}
			entry.smooth_offset_yaw = 0
		}
		rep_prediction_client_update_visual(client, entry)
		client.corrections += 1
		corrected = true
	} else {
		if predict_known {
			entry.predicted_at_acked = predicted_at_ack
			entry.has_predicted_at_acked = true
		}
		rep_prediction_client_update_visual(client, entry)
	}

	if last_input_seq > entry.current_seq do entry.current_seq = last_input_seq
	entry.acked_seq = last_input_seq
	rep_prediction_client_apply_local_transform(client, entry)
	return corrected, true
}

// rep_prediction_client_apply_packet reconciles every prediction record in a
// server snapshot. Records for entities this client does not predict (non-owned
// or aborted) are ignored.
rep_prediction_client_apply_packet :: proc(
	client: ^Rep_Prediction_Client,
	packet: ^Rep_Packet,
) -> (corrected: int, ok: bool) {
	if client == nil || packet == nil do return 0, false
	for record in packet.prediction_records {
		if _, tracked := rep_prediction_client_find(client, record.entity); !tracked do continue
		state := rep_prediction_dequantize_state(record.wire, &client.config)
		was_corrected, applied := rep_prediction_client_apply_authoritative(
			client, record.entity, record.last_input_seq, state,
		)
		if !applied do return corrected, false
		if was_corrected do corrected += 1
	}
	return corrected, true
}

// rep_prediction_client_tick advances the fixed-tick visual smoothing window.
rep_prediction_client_tick :: proc(client: ^Rep_Prediction_Client, tick: u64) -> int {
	if client == nil do return 0
	client.tick = tick
	for index in 0 ..< len(client.entities) {
		entry := &client.entities[index]
		if !entry.smoothing do continue
		if entry.smooth_left > 0 do entry.smooth_left -= 1
		if entry.smooth_left == 0 {
			entry.smoothing = false
			entry.smooth_offset_pos = {}
			entry.smooth_offset_yaw = 0
		}
		rep_prediction_client_update_visual(client, entry)
		rep_prediction_client_apply_local_transform(client, entry)
	}
	return len(client.entities)
}

rep_prediction_client_predicted_state :: proc(
	client: ^Rep_Prediction_Client,
	server_entity: ECS.Entity,
) -> (state: Rep_Move_State, ok: bool) {
	index, exists := rep_prediction_client_find(client, server_entity)
	if !exists do return {}, false
	return client.entities[index].state, true
}

rep_prediction_client_visual_state :: proc(
	client: ^Rep_Prediction_Client,
	server_entity: ECS.Entity,
) -> (state: Rep_Move_State, ok: bool) {
	index, exists := rep_prediction_client_find(client, server_entity)
	if !exists do return {}, false
	return client.entities[index].visual, true
}

rep_prediction_client_acked_seq :: proc(
	client: ^Rep_Prediction_Client,
	server_entity: ECS.Entity,
) -> (seq: u64, ok: bool) {
	index, exists := rep_prediction_client_find(client, server_entity)
	if !exists do return 0, false
	return client.entities[index].acked_seq, true
}
