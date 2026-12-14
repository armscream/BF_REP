// Pins Stage 6: interest-driven chunk subscriptions, verifiable snapshots with
// pagination, queued mutations replayed after Snapshot_End, unreliable-sequenced
// deltas with acked baselines, release cleanup, migration resync, byte budgets
// across 100+ clients and client snapshot interpolation.

package BF_REP

import "base:runtime"
import "core:mem"
import "core:testing"
import mth "../../Core/BF_Math"
import ECS "../BF_ECS"
import ode "../BF_ECS/ode_ecs/src"

@(private)
Stage6_Health :: struct {
	value: f32,
}

@(private)
Stage6_Health_Wire :: struct #packed {
	value: u16,
}

@(private)
stage6_health_encode :: proc(
	world: ^ECS.World,
	entity: ECS.Entity,
	out: ^[dynamic]u8,
	user_data: rawptr,
) -> bool {
	_ = world
	table := cast(^ode.Table(Stage6_Health))user_data
	if table == nil || out == nil do return false
	health := ode.table__get_component_by_entity(table, entity)
	if health == nil do return false
	wire := Stage6_Health_Wire{value = rep_quantize_u16(health.value, 0, 100)}
	return rep_encode_append(out, &wire, size_of(Stage6_Health_Wire))
}

@(private)
stage6_health_decode :: proc(
	world: ^ECS.World,
	entity: ECS.Entity,
	payload: []u8,
	user_data: rawptr,
) -> bool {
	_ = world
	table := cast(^ode.Table(Stage6_Health))user_data
	if table == nil || len(payload) != size_of(Stage6_Health_Wire) do return false
	wire: Stage6_Health_Wire
	mem.copy(&wire, raw_data(payload), len(payload))
	health := ode.table__get_component_by_entity(table, entity)
	if health == nil {
		added, err := ode.add_component(table, entity)
		if err != nil do return false
		health = added
	}
	health.value = rep_dequantize_u16(wire.value, 0, 100)
	return true
}

@(private)
STAGE6_STATIC_SIZE :: 24

@(private)
Stage6_Static :: struct {
	bytes: [STAGE6_STATIC_SIZE]u8,
}

@(private)
stage6_static_encode :: proc(
	world: ^ECS.World,
	entity: ECS.Entity,
	out: ^[dynamic]u8,
	user_data: rawptr,
) -> bool {
	_ = world
	table := cast(^ode.Table(Stage6_Static))user_data
	if table == nil || out == nil do return false
	value := ode.table__get_component_by_entity(table, entity)
	if value == nil do return false
	return rep_encode_append(out, &value.bytes, len(value.bytes))
}

@(private)
stage6_static_decode :: proc(
	world: ^ECS.World,
	entity: ECS.Entity,
	payload: []u8,
	user_data: rawptr,
) -> bool {
	_ = world
	table := cast(^ode.Table(Stage6_Static))user_data
	if table == nil || len(payload) != STAGE6_STATIC_SIZE do return false
	value := ode.table__get_component_by_entity(table, entity)
	if value == nil {
		added, err := ode.add_component(table, entity)
		if err != nil do return false
		value = added
	}
	mem.copy(&value.bytes, raw_data(payload), len(payload))
	return true
}

@(private)
Stage6_Env :: struct {
	server_world:    ^ECS.World,
	client_world:    ^ECS.World,
	rep_table:       ode.Table(Rep_Component),
	health_server:    ode.Table(Stage6_Health),
	health_client:    ode.Table(Stage6_Health),
	static_server:    ode.Table(Stage6_Static),
	static_client:    ode.Table(Stage6_Static),
	health_id:       ECS.Component_ID,
	static_id:       ECS.Component_ID,
	transform_id:    ECS.Component_ID,
	transform_config: Rep_Transform_Codec_Config,
	server_codecs:   Rep_Codec_Registry,
	client_codecs:   Rep_Codec_Registry,
	manager:         Interest_Manager,
	server:          Rep_Chunk_Server,
	client_state:    Rep_Client_State,
	client:          Rep_Chunk_Client,
}

@(private)
stage6_env_init :: proc(
	env: ^Stage6_Env,
	manager_settings := INTEREST_MANAGER_DEFAULT_SETTINGS,
	server_settings := CHUNK_SERVER_DEFAULT_SETTINGS,
	allocator := context.allocator,
) -> bool {
	env^ = {}
	settings := ECS.WORLD_DEFAULT_SETTINGS
	settings.entities_capacity = 512
	settings.builtin_capacity = 64
	env.server_world = ECS.world_create(settings, allocator)
	env.client_world = ECS.world_create(settings, allocator)
	if env.server_world == nil || env.client_world == nil do return false

	if ode.table__init(&env.health_server, &env.server_world.gameplay.ecs, 64) != nil do return false
	if ode.table__init(&env.health_client, &env.client_world.gameplay.ecs, 64) != nil do return false
	if ode.table__init(&env.static_server, &env.server_world.gameplay.ecs, 64) != nil do return false
	if ode.table__init(&env.static_client, &env.client_world.gameplay.ecs, 64) != nil do return false
	if ode.table__init(&env.rep_table, &env.server_world.gameplay.ecs, 64) != nil do return false

	env.health_id = ECS.world_register_component(
		Stage6_Health, env.server_world, .Gameplay, "Stage6_Health", &env.health_server,
		{.Runtime, .Replicable},
	)
	health_client_id := ECS.world_register_component(
		Stage6_Health, env.client_world, .Gameplay, "Stage6_Health", &env.health_client,
		{.Runtime, .Replicable},
	)
	env.static_id = ECS.world_register_component(
		Stage6_Static, env.server_world, .Gameplay, "Stage6_Static", &env.static_server,
		{.Runtime, .Replicable},
	)
	static_client_id := ECS.world_register_component(
		Stage6_Static, env.client_world, .Gameplay, "Stage6_Static", &env.static_client,
		{.Runtime, .Replicable},
	)
	rep_id := ECS.world_register_component(
		Rep_Component, env.server_world, .Gameplay, "Rep_Component", &env.rep_table,
		{.Runtime, .Replicable},
	)
	if env.health_id == ECS.COMPONENT_INVALID || env.health_id != health_client_id ||
	   env.static_id == ECS.COMPONENT_INVALID || env.static_id != static_client_id ||
	   rep_id == ECS.COMPONENT_INVALID {
		return false
	}
	env.transform_id = ECS.component_id(ECS.Transform, &env.server_world.registry)
	if env.transform_id == ECS.COMPONENT_INVALID ||
	   env.transform_id != ECS.component_id(ECS.Transform, &env.client_world.registry) {
		return false
	}

	env.transform_config = Rep_Transform_Codec_Config {
		position_min = {-100, -100, -100},
		position_max = {100, 100, 100},
		scale_min    = {0.1, 0.1, 0.1},
		scale_max    = {10, 10, 10},
	}
	if !rep_codec_registry_init(&env.server_codecs, allocator) ||
	   !rep_codec_registry_init(&env.client_codecs, allocator) {
		return false
	}
	transform_codec := rep_transform_codec(&env.transform_config)
	if !rep_codec_register(&env.server_codecs, env.transform_id, transform_codec) ||
	   !rep_codec_register(&env.client_codecs, env.transform_id, transform_codec) {
		return false
	}
	health_codec_server := Rep_Codec {
		encode    = stage6_health_encode,
		decode    = stage6_health_decode,
		max_error = rep_u16_error(0, 100),
		user_data = rawptr(&env.health_server),
	}
	health_codec_client := health_codec_server
	health_codec_client.user_data = rawptr(&env.health_client)
	static_codec_server := Rep_Codec {
		encode    = stage6_static_encode,
		decode    = stage6_static_decode,
		user_data = rawptr(&env.static_server),
	}
	static_codec_client := static_codec_server
	static_codec_client.user_data = rawptr(&env.static_client)
	if !rep_codec_register(&env.server_codecs, env.health_id, health_codec_server) ||
	   !rep_codec_register(&env.client_codecs, env.health_id, health_codec_client) ||
	   !rep_codec_register(&env.server_codecs, env.static_id, static_codec_server) ||
	   !rep_codec_register(&env.client_codecs, env.static_id, static_codec_client) {
		return false
	}

	if !interest_manager_init(&env.manager, env.server_world, manager_settings, allocator) {
		return false
	}
	if !rep_chunk_server_init(
		&env.server, env.server_world, &env.rep_table, &env.server_codecs, &env.manager,
		server_settings, allocator,
	) {
		return false
	}
	if !rep_client_state_init(&env.client_state, env.client_world, allocator) do return false
	if !rep_chunk_client_init(&env.client, &env.client_state, &env.client_codecs, allocator) {
		return false
	}
	return true
}

@(private)
stage6_env_destroy :: proc(env: ^Stage6_Env) {
	if env == nil do return
	rep_chunk_client_destroy(&env.client)
	rep_client_state_destroy(&env.client_state)
	rep_chunk_server_destroy(&env.server)
	interest_manager_destroy(&env.manager)
	rep_codec_registry_destroy(&env.server_codecs)
	rep_codec_registry_destroy(&env.client_codecs)
	if env.client_world != nil do ECS.world_destroy(env.client_world)
	if env.server_world != nil do ECS.world_destroy(env.server_world)
	env^ = {}
}

@(private)
stage6_chunk :: proc(x: f32) -> ECS.Chunk_ID {
	return ECS.chunk_calculate_from_position(mth.Vec3{x, 0, 0}, 64)
}

@(private)
stage6_register_chunk :: proc(env: ^Stage6_Env, chunk: ECS.Chunk_ID) -> bool {
	idx := ECS.world_chunk_index(env.server_world)
	if idx == nil do return false
	if ECS.chunk_index_get(idx, chunk) == nil {
		bounds := ECS.chunk_calculate_bounds(chunk, idx.settings.chunk_size)
		if ECS.chunk_index_register(idx, chunk, bounds) == nil do return false
	}
	return ECS.chunk_index_toggle_state(idx, chunk, .Replicated, true)
}

@(private)
stage6_add_entity :: proc(
	env: ^Stage6_Env,
	chunk: ECS.Chunk_ID,
	position: mth.Vec3,
	health: f32,
	static_byte: u8,
	dormant_rate_floor: u32 = 0,
) -> ECS.Entity {
	entity := ECS.world_create_entity(env.server_world)
	if entity == ECS.ENTITY_INVALID do return ECS.ENTITY_INVALID
	idx := ECS.world_chunk_index(env.server_world)
	if !ECS.chunk_index_set_entity_chunk(idx, entity, chunk) do return ECS.ENTITY_INVALID

	transform, transform_err := ode.add_component(&env.server_world.builtin.transform, entity)
	health_component, health_err := ode.add_component(&env.health_server, entity)
	static_component, static_err := ode.add_component(&env.static_server, entity)
	declaration, declaration_err := ode.add_component(&env.rep_table, entity)
	if transform_err != nil || health_err != nil || static_err != nil || declaration_err != nil {
		return ECS.ENTITY_INVALID
	}
	transform.local = ECS.Transform_Local {
		position = position,
		rotation = quaternion(w = 1, x = 0, y = 0, z = 0),
		scale    = {1, 1, 1},
	}
	health_component.value = health
	for i in 0 ..< STAGE6_STATIC_SIZE do static_component.bytes[i] = static_byte + u8(i)

	if !rep_component_add(declaration, Rep_Entry {
		component = env.transform_id,
		ownership = .All,
		policy    = .Continuous,
		priority  = 5,
		channel   = .Unreliable_Sequenced,
	}) {
		return ECS.ENTITY_INVALID
	}
	if !rep_component_add(declaration, Rep_Entry {
		component        = env.health_id,
		ownership        = .All,
		policy           = .Dormant,
		priority         = 8,
		channel          = .Reliable_Ordered,
		rate_floor_ticks = dormant_rate_floor,
	}) {
		return ECS.ENTITY_INVALID
	}
	if !rep_component_add(declaration, Rep_Entry {
		component = env.static_id,
		ownership = .All,
		policy    = .Static,
		priority  = 1,
		channel   = .Reliable_Ordered,
	}) {
		return ECS.ENTITY_INVALID
	}
	return entity
}

@(private)
stage6_owner_of :: proc(entity: ECS.Entity, user_data: rawptr) -> Client_ID {
	_ = entity
	if user_data == nil do return CLIENT_SERVER
	return (cast(^Client_ID)user_data)^
}

@(private)
Stage6_Drain_Result :: struct {
	applied:      int,
	errors:       int,
	first_error:  Chunk_Client_Error,
	deltas:       int,
	last_seq:     u64,
	had_delta:    bool,
	snapshot_pages: int,
}

@(private)
stage6_drain :: proc(env: ^Stage6_Env, ack := true) -> Stage6_Drain_Result {
	result: Stage6_Drain_Result
	for i in 0 ..< len(env.server.outbox) {
		message := &env.server.outbox[i]
		err := rep_chunk_client_apply_message(&env.client, message)
		if err != .None {
			result.errors += 1
			if result.first_error == .None do result.first_error = err
			continue
		}
		result.applied += 1
		if message.kind == .SnapshotPage do result.snapshot_pages += 1
		if message.kind == .Delta {
			result.deltas += 1
			result.had_delta = true
			result.last_seq = message.seq
			if ack {
				_ = rep_chunk_server_ack(&env.server, message.client, message.chunk, message.seq)
			}
		}
	}
	rep_chunk_server_clear_outbox(&env.server)
	return result
}

@(private)
stage6_update :: proc(env: ^Stage6_Env, tick: u64) -> (messages: int, ok: bool) {
	messages, ok = rep_chunk_server_update(&env.server, tick)
	ECS.world_revision_clear_dirty(env.server_world)
	return messages, ok
}

@(private)
stage6_find_message :: proc(
	server: ^Rep_Chunk_Server,
	kind: Chunk_Server_Message_Kind,
) -> ^Chunk_Server_Message {
	for i in 0 ..< len(server.outbox) {
		if server.outbox[i].kind == kind do return &server.outbox[i]
	}
	return nil
}

@(private)
stage6_message_kind_count :: proc(
	server: ^Rep_Chunk_Server,
	kind: Chunk_Server_Message_Kind,
) -> int {
	count := 0
	for message in server.outbox {
		if message.kind == kind do count += 1
	}
	return count
}

@(private)
stage6_stream_has_component :: proc(stream: []u8, component: ECS.Component_ID) -> bool {
	offset := 0
	for offset < len(stream) {
		record, ok := rep_chunk_decode_record(stream, &offset)
		if !ok do return false
		if record.component == component do return true
	}
	return false
}

@(private)
stage6_send_request :: proc(
	env: ^Stage6_Env,
	client: Client_ID,
	chunks: []ECS.Chunk_ID,
	release: []ECS.Chunk_ID = nil,
	epoch_hints: []ECS.Chunk_Epoch = nil,
	seq: u64 = 1,
) -> bool {
	request := Chunk_Request {
		chunks      = chunks,
		epoch_hints = epoch_hints,
		release     = release,
		seq         = seq,
	}
	return rep_chunk_server_handle_request(&env.server, client, &request)
}

@(test)
chunk_request_grant_snapshot_hash_matches_and_replicates :: proc(t: ^testing.T) {
	env: Stage6_Env
	if !stage6_env_init(&env) {
		testing.fail(t)
		return
	}
	defer stage6_env_destroy(&env)

	chunk := stage6_chunk(0)
	testing.expect(t, stage6_register_chunk(&env, chunk))
	entity_a := stage6_add_entity(&env, chunk, {10, 2, -4}, 73.4, 3)
	entity_b := stage6_add_entity(&env, chunk, {-12, 5, 8}, 22.0, 9)
	if entity_a == ECS.ENTITY_INVALID || entity_b == ECS.ENTITY_INVALID {
		testing.fail(t)
		return
	}
	ECS.world_revision_clear_dirty(env.server_world)
	testing.expect_value(t, interest_manager_register_client(&env.manager, Client_ID(1)), Interest_Error.None)

	chunks := [1]ECS.Chunk_ID{chunk}
	testing.expect(t, stage6_send_request(&env, Client_ID(1), chunks[:], seq = 1))
	granted := stage6_find_message(&env.server, .Granted)
	if granted == nil {
		testing.fail(t)
		return
	}
	testing.expect_value(t, granted.chunk, chunk)
	testing.expect_value(t, granted.epoch, ECS.world_chunk_epoch(env.server_world, chunk))

	_, updated := stage6_update(&env, 1)
	testing.expect(t, updated)
	begin := stage6_find_message(&env.server, .SnapshotBegin)
	end := stage6_find_message(&env.server, .SnapshotEnd)
	if begin == nil || end == nil {
		testing.fail(t)
		return
	}
	testing.expect_value(t, begin.entity_count, u32(2))
	testing.expect_value(t, begin.record_count, u32(6))
	testing.expect(t, begin.pages >= 1)
	testing.expect_value(t, begin.hash, end.hash)
	testing.expect_value(t, stage6_message_kind_count(&env.server, .SnapshotPage), int(begin.pages))

	drain := stage6_drain(&env)
	testing.expect_value(t, drain.errors, 0)
	testing.expect_value(t, drain.first_error, Chunk_Client_Error.None)
	testing.expect(t, drain.applied >= 1)
	testing.expect(t, drain.snapshot_pages >= 1)

	sub := interest_manager_find_subscription(&env.manager, Client_ID(1), chunk)
	testing.expect(t, sub != nil)
	if sub != nil do testing.expect_value(t, sub.state, Chunk_Subscription_State.Active)
	testing.expect_value(t, len(rep_chunk_client_chunk_entities(&env.client, chunk)), 2)

	client_a, mapped_a := env.client_state.entities[entity_a]
	testing.expect(t, mapped_a)
	if mapped_a {
		client_transform := ode.table__get_component_by_entity(
			&env.client_world.builtin.transform, client_a,
		)
		client_health := ode.table__get_component_by_entity(&env.health_client, client_a)
		client_static := ode.table__get_component_by_entity(&env.static_client, client_a)
		if client_transform == nil || client_health == nil || client_static == nil {
			testing.fail(t)
			return
		}
		bound := rep_transform_codec(&env.transform_config).max_error + 1e-4
		testing.expectf(t, abs(client_transform.local.position.x - 10) <= bound, "x=%f", client_transform.local.position.x)
		testing.expectf(t, abs(client_transform.local.position.y - 2) <= bound, "y=%f", client_transform.local.position.y)
		testing.expectf(t, abs(client_health.value - 73.4) <= rep_u16_error(0, 100) + 1e-4, "health=%f", client_health.value)
		testing.expect_value(t, client_static.bytes[0], u8(3))
	}
}

@(test)
chunk_duplicate_requests_are_idempotent_and_stale_hint_resends :: proc(t: ^testing.T) {
	env: Stage6_Env
	if !stage6_env_init(&env) {
		testing.fail(t)
		return
	}
	defer stage6_env_destroy(&env)

	chunk := stage6_chunk(0)
	testing.expect(t, stage6_register_chunk(&env, chunk))
	_ = stage6_add_entity(&env, chunk, {4, 0, 4}, 50, 1)
	ECS.world_revision_clear_dirty(env.server_world)
	testing.expect_value(t, interest_manager_register_client(&env.manager, Client_ID(1)), Interest_Error.None)

	chunks := [1]ECS.Chunk_ID{chunk}
	testing.expect(t, stage6_send_request(&env, Client_ID(1), chunks[:], seq = 1))
	_, ok := stage6_update(&env, 1)
	testing.expect(t, ok)
	_ = stage6_drain(&env)
	testing.expect_value(t, interest_manager_subscription_count(&env.manager), 1)

	// Duplicate request (matching/no epoch hint) must not grant or resnapshot.
	testing.expect(t, stage6_send_request(&env, Client_ID(1), chunks[:], seq = 2))
	testing.expect_value(t, stage6_message_kind_count(&env.server, .Granted), 0)
	testing.expect_value(t, stage6_message_kind_count(&env.server, .SnapshotBegin), 0)
	_, ok = stage6_update(&env, 2)
	testing.expect(t, ok)
	testing.expect_value(t, stage6_message_kind_count(&env.server, .SnapshotBegin), 0)
	_ = stage6_drain(&env)
	testing.expect_value(t, interest_manager_subscription_count(&env.manager), 1)

	// A stale epoch hint forces a fresh snapshot.
	epoch := ECS.world_chunk_epoch(env.server_world, chunk)
	hints := [1]ECS.Chunk_Epoch{epoch + 1}
	testing.expect(t, stage6_send_request(&env, Client_ID(1), chunks[:], epoch_hints = hints[:], seq = 3))
	testing.expect_value(t, stage6_message_kind_count(&env.server, .Granted), 1)
	_, ok = stage6_update(&env, 3)
	testing.expect(t, ok)
	begin := stage6_find_message(&env.server, .SnapshotBegin)
	testing.expect(t, begin != nil)
	if begin != nil do testing.expect_value(t, begin.epoch, epoch)
	drain := stage6_drain(&env)
	testing.expect_value(t, drain.errors, 0)
	testing.expect_value(t, drain.first_error, Chunk_Client_Error.None)
	sub := interest_manager_find_subscription(&env.manager, Client_ID(1), chunk)
	if sub != nil {
		testing.expect(t, sub.resync_generation >= 2)
		testing.expect_value(t, sub.state, Chunk_Subscription_State.Active)
	} else {
		testing.fail(t)
	}
}

@(test)
chunk_dense_snapshot_paginates_and_reassembles :: proc(t: ^testing.T) {
	env: Stage6_Env
	settings := CHUNK_SERVER_DEFAULT_SETTINGS
	settings.snapshot_page_bytes = 32
	manager_settings := INTEREST_MANAGER_DEFAULT_SETTINGS
	if !stage6_env_init(&env, manager_settings, settings) {
		testing.fail(t)
		return
	}
	defer stage6_env_destroy(&env)

	chunk := stage6_chunk(0)
	testing.expect(t, stage6_register_chunk(&env, chunk))
	for i in 0 ..< 12 {
		_ = stage6_add_entity(&env, chunk, {f32(i), 0, f32(i * 2)}, f32(10 + i), u8(i))
	}
	ECS.world_revision_clear_dirty(env.server_world)
	testing.expect_value(t, interest_manager_register_client(&env.manager, Client_ID(1)), Interest_Error.None)

	chunks := [1]ECS.Chunk_ID{chunk}
	testing.expect(t, stage6_send_request(&env, Client_ID(1), chunks[:], seq = 1))
	_, ok := stage6_update(&env, 1)
	testing.expect(t, ok)
	begin := stage6_find_message(&env.server, .SnapshotBegin)
	if begin == nil {
		testing.fail(t)
		return
	}
	testing.expect(t, begin.pages > 1, "dense snapshot spans multiple pages")
	testing.expect_value(t, stage6_message_kind_count(&env.server, .SnapshotPage), int(begin.pages))

	total_page_bytes := 0
	for message in env.server.outbox {
		if message.kind == .SnapshotPage do total_page_bytes += len(message.bytes)
	}
	testing.expect_value(t, total_page_bytes, int(begin.byte_size))

	drain := stage6_drain(&env)
	testing.expect_value(t, drain.errors, 0)
	testing.expect_value(t, drain.first_error, Chunk_Client_Error.None)
	testing.expect_value(t, drain.snapshot_pages, int(begin.pages))
	testing.expect_value(t, len(rep_chunk_client_chunk_entities(&env.client, chunk)), 12)
}

@(test)
chunk_policy_snapshot_deltas_and_bitpacked_delta_smaller :: proc(t: ^testing.T) {
	env: Stage6_Env
	if !stage6_env_init(&env) {
		testing.fail(t)
		return
	}
	defer stage6_env_destroy(&env)

	chunk := stage6_chunk(0)
	testing.expect(t, stage6_register_chunk(&env, chunk))
	entity := stage6_add_entity(&env, chunk, {6, 2, 3}, 40, 7, dormant_rate_floor = 2)
	if entity == ECS.ENTITY_INVALID {
		testing.fail(t)
		return
	}
	ECS.world_revision_clear_dirty(env.server_world)
	testing.expect_value(t, interest_manager_register_client(&env.manager, Client_ID(1)), Interest_Error.None)

	chunks := [1]ECS.Chunk_ID{chunk}
	testing.expect(t, stage6_send_request(&env, Client_ID(1), chunks[:], seq = 1))
	_, ok := stage6_update(&env, 1)
	testing.expect(t, ok)

	begin := stage6_find_message(&env.server, .SnapshotBegin)
	delta_message := stage6_find_message(&env.server, .Delta)
	if begin == nil || delta_message == nil {
		testing.fail(t)
		return
	}
	// Snapshot includes Static + Dormant + Continuous; the initial delta only
	// carries the Continuous transform, so it must be smaller and bit-packed.
	testing.expect(t, len(delta_message.bytes) < int(begin.byte_size))
	testing.expect(t, stage6_stream_has_component(delta_message.bytes, env.transform_id))
	testing.expect(t, !stage6_stream_has_component(delta_message.bytes, env.health_id))
	testing.expect(t, !stage6_stream_has_component(delta_message.bytes, env.static_id))
	first_drain := stage6_drain(&env)
	testing.expect_value(t, first_drain.errors, 0)

	client_entity := env.client_state.entities[entity]
	client_health := ode.table__get_component_by_entity(&env.health_client, client_entity)
	if client_health == nil {
		testing.fail(t)
		return
	}

	// Dormant change replicates on the next tick; Static never re-enters delta.
	server_health := ode.table__get_component_by_entity(&env.health_server, entity)
	server_health.value = 80
	ECS.world_revision_touch(env.server_world, entity, env.health_id)
	_, ok = stage6_update(&env, 2)
	testing.expect(t, ok)
	change_delta := stage6_find_message(&env.server, .Delta)
	if change_delta == nil {
		testing.fail(t)
		return
	}
	testing.expect(t, stage6_stream_has_component(change_delta.bytes, env.health_id))
	testing.expect(t, !stage6_stream_has_component(change_delta.bytes, env.static_id))
	drain := stage6_drain(&env)
	testing.expect_value(t, drain.errors, 0)
	testing.expectf(
		t,
		abs(client_health.value - 80) <= rep_u16_error(0, 100) + 1e-4,
		"health=%f", client_health.value,
	)

	// Dormant rate floor: a second change one tick later waits until tick 4.
	server_health.value = 95
	ECS.world_revision_touch(env.server_world, entity, env.health_id)
	_, ok = stage6_update(&env, 3)
	testing.expect(t, ok)
	floored_delta := stage6_find_message(&env.server, .Delta)
	if floored_delta == nil {
		testing.fail(t)
		return
	}
	testing.expect(t, stage6_stream_has_component(floored_delta.bytes, env.transform_id))
	testing.expect(t, !stage6_stream_has_component(floored_delta.bytes, env.health_id))
	_ = stage6_drain(&env)

	_, ok = stage6_update(&env, 4)
	testing.expect(t, ok)
	due_delta := stage6_find_message(&env.server, .Delta)
	if due_delta == nil {
		testing.fail(t)
		return
	}
	testing.expect(t, stage6_stream_has_component(due_delta.bytes, env.health_id))
	drain = stage6_drain(&env)
	testing.expect_value(t, drain.errors, 0)
	testing.expectf(
		t,
		abs(client_health.value - 95) <= rep_u16_error(0, 100) + 1e-4,
		"health=%f", client_health.value,
	)
}

@(test)
chunk_ownership_filters_snapshot_and_delta :: proc(t: ^testing.T) {
	env: Stage6_Env
	if !stage6_env_init(&env) {
		testing.fail(t)
		return
	}
	defer stage6_env_destroy(&env)

	owner := Client_ID(1)
	env.server.owner_of = stage6_owner_of
	env.server.owner_data = &owner

	chunk := stage6_chunk(0)
	testing.expect(t, stage6_register_chunk(&env, chunk))
	entity := stage6_add_entity(&env, chunk, {2, 0, 2}, 55, 2)
	declaration := ode.table__get_component_by_entity(&env.rep_table, entity)
	health_entry := rep_component_find(declaration, env.health_id)
	if health_entry == nil {
		testing.fail(t)
		return
	}
	health_entry.ownership = .Owner_Only
	ECS.world_revision_clear_dirty(env.server_world)

	testing.expect_value(t, interest_manager_register_client(&env.manager, Client_ID(1)), Interest_Error.None)
	testing.expect_value(t, interest_manager_register_client(&env.manager, Client_ID(2)), Interest_Error.None)
	chunks := [1]ECS.Chunk_ID{chunk}
	testing.expect(t, stage6_send_request(&env, Client_ID(2), chunks[:], seq = 1))
	_, ok := stage6_update(&env, 1)
	testing.expect(t, ok)
	drain := stage6_drain(&env)
	testing.expect_value(t, drain.errors, 0)

	client_entity := env.client_state.entities[entity]
	testing.expect(t, ode.table__get_component_by_entity(&env.client_world.builtin.transform, client_entity) != nil)
	testing.expect(t, ode.table__get_component_by_entity(&env.health_client, client_entity) == nil)

	server_health := ode.table__get_component_by_entity(&env.health_server, entity)
	server_health.value = 90
	ECS.world_revision_touch(env.server_world, entity, env.health_id)
	_, ok = stage6_update(&env, 2)
	testing.expect(t, ok)
	delta_message := stage6_find_message(&env.server, .Delta)
	if delta_message != nil {
		testing.expect(t, !stage6_stream_has_component(delta_message.bytes, env.health_id))
	}
	_ = stage6_drain(&env)
	testing.expect(t, ode.table__get_component_by_entity(&env.health_client, client_entity) == nil)
}

@(test)
chunk_release_destroys_client_entities :: proc(t: ^testing.T) {
	env: Stage6_Env
	if !stage6_env_init(&env) {
		testing.fail(t)
		return
	}
	defer stage6_env_destroy(&env)

	chunk := stage6_chunk(0)
	testing.expect(t, stage6_register_chunk(&env, chunk))
	entity := stage6_add_entity(&env, chunk, {3, 0, 3}, 30, 5)
	ECS.world_revision_clear_dirty(env.server_world)
	testing.expect_value(t, interest_manager_register_client(&env.manager, Client_ID(1)), Interest_Error.None)

	chunks := [1]ECS.Chunk_ID{chunk}
	testing.expect(t, stage6_send_request(&env, Client_ID(1), chunks[:], seq = 1))
	_, ok := stage6_update(&env, 1)
	testing.expect(t, ok)
	_ = stage6_drain(&env)
	client_entity := env.client_state.entities[entity]
	testing.expect(t, ECS.world_entity_is_alive(env.client_world, client_entity))
	testing.expect_value(t, len(rep_chunk_client_chunk_entities(&env.client, chunk)), 1)

	release := [1]ECS.Chunk_ID{chunk}
	testing.expect(t, stage6_send_request(&env, Client_ID(1), nil, release[:], nil, 2))
	testing.expect_value(t, interest_manager_subscription_count(&env.manager), 0)
	testing.expect_value(t, interest_manager_client_subscription_count(&env.manager, Client_ID(1)), 0)
	testing.expect_value(t, interest_manager_chunk_subscriber_count(&env.manager, chunk), 0)

	destroyed, released := rep_chunk_client_release(&env.client, chunk)
	testing.expect(t, released)
	testing.expect_value(t, destroyed, 1)
	testing.expect(t, !ECS.world_entity_is_alive(env.client_world, client_entity))
	testing.expect_value(t, len(rep_chunk_client_chunk_entities(&env.client, chunk)), 0)

	_, ok = stage6_update(&env, 2)
	testing.expect(t, ok)
	testing.expect_value(t, len(env.server.outbox), 0)
}

@(test)
chunk_snapshot_queues_mutations_until_end :: proc(t: ^testing.T) {
	env: Stage6_Env
	settings := CHUNK_SERVER_DEFAULT_SETTINGS
	settings.snapshot_page_bytes = 32
	settings.snapshot_pages_per_tick = 1
	if !stage6_env_init(&env, INTEREST_MANAGER_DEFAULT_SETTINGS, settings) {
		testing.fail(t)
		return
	}
	defer stage6_env_destroy(&env)

	chunk := stage6_chunk(0)
	testing.expect(t, stage6_register_chunk(&env, chunk))
	entity := stage6_add_entity(&env, chunk, {5, 1, 2}, 20, 4)
	ECS.world_revision_clear_dirty(env.server_world)
	testing.expect_value(t, interest_manager_register_client(&env.manager, Client_ID(1)), Interest_Error.None)

	chunks := [1]ECS.Chunk_ID{chunk}
	testing.expect(t, stage6_send_request(&env, Client_ID(1), chunks[:], seq = 1))
	_, ok := stage6_update(&env, 1)
	testing.expect(t, ok)
	begin := stage6_find_message(&env.server, .SnapshotBegin)
	if begin == nil {
		testing.fail(t)
		return
	}
	testing.expect(t, begin.pages > 1, "needs multiple snapshot ticks")
	testing.expect_value(t, stage6_message_kind_count(&env.server, .SnapshotEnd), 0)
	testing.expect_value(t, stage6_message_kind_count(&env.server, .Delta), 0)
	first := stage6_drain(&env)
	testing.expect_value(t, first.errors, 0)
	sub := interest_manager_find_subscription(&env.manager, Client_ID(1), chunk)
	if sub == nil {
		testing.fail(t)
		return
	}
	testing.expect_value(t, sub.state, Chunk_Subscription_State.Snapshotting)

	// Mutate while the snapshot is still in flight; it must not be sent as a
	// delta before Snapshot_End.
	server_health := ode.table__get_component_by_entity(&env.health_server, entity)
	server_health.value = 77
	ECS.world_revision_touch(env.server_world, entity, env.health_id)

	// Finish the remaining pages; the queued mutation replays after End.
	saw_end := false
	saw_delta_after_end := false
	for tick in u64(2) ..< u64(12) {
		_, updated := stage6_update(&env, tick)
		testing.expect(t, updated)
		for message in env.server.outbox {
			if message.kind == .SnapshotEnd do saw_end = true
			if message.kind == .Delta {
				if !saw_end {
					testing.fail(t)
					return
				}
				saw_delta_after_end = true
			}
		}
		second := stage6_drain(&env)
		testing.expect_value(t, second.errors, 0)
		if saw_end do break
	}
	testing.expect(t, saw_end)
	testing.expect(t, saw_delta_after_end)
	client_entity := env.client_state.entities[entity]
	client_health := ode.table__get_component_by_entity(&env.health_client, client_entity)
	if client_health == nil {
		testing.fail(t)
		return
	}
	testing.expectf(t, abs(client_health.value - 77) <= rep_u16_error(0, 100) + 1e-4, "health=%f", client_health.value)
}

@(test)
chunk_migration_resyncs_without_ghosts :: proc(t: ^testing.T) {
	env: Stage6_Env
	if !stage6_env_init(&env) {
		testing.fail(t)
		return
	}
	defer stage6_env_destroy(&env)

	chunk_a := stage6_chunk(0)
	chunk_b := stage6_chunk(128)
	testing.expect(t, stage6_register_chunk(&env, chunk_a))
	testing.expect(t, stage6_register_chunk(&env, chunk_b))
	entity := stage6_add_entity(&env, chunk_a, {2, 0, 2}, 44, 8)
	ECS.world_revision_clear_dirty(env.server_world)
	testing.expect_value(t, interest_manager_register_client(&env.manager, Client_ID(1)), Interest_Error.None)

	chunks := [2]ECS.Chunk_ID{chunk_a, chunk_b}
	testing.expect(t, stage6_send_request(&env, Client_ID(1), chunks[:], seq = 1))
	_, ok := stage6_update(&env, 1)
	testing.expect(t, ok)
	drain := stage6_drain(&env)
	testing.expect_value(t, drain.errors, 0)
	testing.expect_value(t, len(rep_chunk_client_chunk_entities(&env.client, chunk_a)), 1)
	testing.expect_value(t, len(rep_chunk_client_chunk_entities(&env.client, chunk_b)), 0)

	// Migration bumps both epochs; subscribers get EpochChanged + fresh snapshots.
	idx := ECS.world_chunk_index(env.server_world)
	testing.expect(t, ECS.chunk_index_set_entity_chunk(idx, entity, chunk_b))
	_, ok = stage6_update(&env, 2)
	testing.expect(t, ok)
	testing.expect_value(t, stage6_message_kind_count(&env.server, .EpochChanged), 2)
	resync := stage6_drain(&env)
	testing.expect_value(t, resync.errors, 0)
	testing.expect_value(t, resync.first_error, Chunk_Client_Error.None)

	testing.expect_value(t, len(rep_chunk_client_chunk_entities(&env.client, chunk_a)), 0)
	testing.expect_value(t, len(rep_chunk_client_chunk_entities(&env.client, chunk_b)), 1)
	testing.expect_value(t, ECS.world_entity_count(env.client_world), 1)
	client_entity := env.client_state.entities[entity]
	testing.expect(t, ECS.world_entity_is_alive(env.client_world, client_entity))
	client_transform := ode.table__get_component_by_entity(&env.client_world.builtin.transform, client_entity)
	testing.expect(t, client_transform != nil)

	sub_a := interest_manager_find_subscription(&env.manager, Client_ID(1), chunk_a)
	sub_b := interest_manager_find_subscription(&env.manager, Client_ID(1), chunk_b)
	if sub_a == nil || sub_b == nil {
		testing.fail(t)
		return
	}
	testing.expect_value(t, sub_a.epoch, ECS.world_chunk_epoch(env.server_world, chunk_a))
	testing.expect_value(t, sub_b.epoch, ECS.world_chunk_epoch(env.server_world, chunk_b))
	client_epoch_b, has_epoch := rep_chunk_client_subscription_epoch(&env.client, chunk_b)
	testing.expect(t, has_epoch)
	testing.expect_value(t, client_epoch_b, ECS.world_chunk_epoch(env.server_world, chunk_b))
}

@(test)
chunk_delta_loss_recovers_against_acked_baseline :: proc(t: ^testing.T) {
	env: Stage6_Env
	if !stage6_env_init(&env) {
		testing.fail(t)
		return
	}
	defer stage6_env_destroy(&env)

	chunk := stage6_chunk(0)
	testing.expect(t, stage6_register_chunk(&env, chunk))
	entity := stage6_add_entity(&env, chunk, {1, 0, 1}, 25, 3)
	ECS.world_revision_clear_dirty(env.server_world)
	testing.expect_value(t, interest_manager_register_client(&env.manager, Client_ID(1)), Interest_Error.None)

	chunks := [1]ECS.Chunk_ID{chunk}
	testing.expect(t, stage6_send_request(&env, Client_ID(1), chunks[:], seq = 1))
	_, ok := stage6_update(&env, 1)
	testing.expect(t, ok)
	_ = stage6_drain(&env)

	// Tick 2: change health, send a delta, and drop it (no apply/ack).
	baseline_before, _ := rep_chunk_client_last_seq(&env.client, chunk)
	server_health := ode.table__get_component_by_entity(&env.health_server, entity)
	server_health.value = 66
	ECS.world_revision_touch(env.server_world, entity, env.health_id)
	_, ok = stage6_update(&env, 2)
	testing.expect(t, ok)
	first_delta := stage6_find_message(&env.server, .Delta)
	if first_delta == nil {
		testing.fail(t)
		return
	}
	testing.expect_value(t, first_delta.baseline_seq, baseline_before)
	testing.expect_value(t, first_delta.seq, baseline_before + 1)
	testing.expect(t, stage6_stream_has_component(first_delta.bytes, env.health_id))
	// Simulate loss: clear outbox without applying/acking.
	rep_chunk_server_clear_outbox(&env.server)
	client_entity := env.client_state.entities[entity]
	client_health := ode.table__get_component_by_entity(&env.health_client, client_entity)
	if client_health == nil {
		testing.fail(t)
		return
	}
	old_client_health := client_health.value

	// Tick 3: server re-includes the unacked health record against the same baseline.
	_, ok = stage6_update(&env, 3)
	testing.expect(t, ok)
	retry_delta := stage6_find_message(&env.server, .Delta)
	if retry_delta == nil {
		testing.fail(t)
		return
	}
	testing.expect_value(t, retry_delta.baseline_seq, baseline_before)
	testing.expect_value(t, retry_delta.seq, baseline_before + 2)
	testing.expect(t, stage6_stream_has_component(retry_delta.bytes, env.health_id))
	drain := stage6_drain(&env)
	testing.expect_value(t, drain.errors, 0)
	testing.expectf(
		t,
		abs(client_health.value - 66) <= rep_u16_error(0, 100) + 1e-4 && client_health.value != old_client_health,
		"health=%f", client_health.value,
	)
	seq, has_seq := rep_chunk_client_last_seq(&env.client, chunk)
	testing.expect(t, has_seq)
	testing.expect_value(t, seq, baseline_before + 2)

	// Out-of-order / stale-baseline packets are rejected without mutating state.
	duplicate := Chunk_Server_Message {
		client       = Client_ID(1),
		kind         = .Delta,
		chunk        = chunk,
		epoch        = ECS.world_chunk_epoch(env.server_world, chunk),
		baseline_seq = baseline_before,
		seq          = seq,
	}
	testing.expect_value(t, rep_chunk_client_apply_message(&env.client, &duplicate), Chunk_Client_Error.Out_Of_Order)
	future_baseline := Chunk_Server_Message {
		client       = Client_ID(1),
		kind         = .Delta,
		chunk        = chunk,
		epoch        = ECS.world_chunk_epoch(env.server_world, chunk),
		baseline_seq = 9,
		seq          = seq + 1,
	}
	testing.expect_value(t, rep_chunk_client_apply_message(&env.client, &future_baseline), Chunk_Client_Error.Stale_Baseline)
}

@(test)
chunk_one_hundred_clients_within_byte_budget :: proc(t: ^testing.T) {
	env: Stage6_Env
	settings := CHUNK_SERVER_DEFAULT_SETTINGS
	settings.snapshot_page_bytes = 32
	settings.client_byte_budget = 160
	manager_settings := INTEREST_MANAGER_DEFAULT_SETTINGS
	manager_settings.client_capacity = 128
	if !stage6_env_init(&env, manager_settings, settings) {
		testing.fail(t)
		return
	}
	defer stage6_env_destroy(&env)

	chunk := stage6_chunk(0)
	testing.expect(t, stage6_register_chunk(&env, chunk))
	for i in 0 ..< 3 {
		_ = stage6_add_entity(&env, chunk, {f32(i), 0, 0}, f32(10 + i), u8(i))
	}
	ECS.world_revision_clear_dirty(env.server_world)

	CLIENT_COUNT :: 110
	chunks := [1]ECS.Chunk_ID{chunk}
	for i in 0 ..< CLIENT_COUNT {
		client := Client_ID(i + 1)
		testing.expect_value(t, interest_manager_register_client(&env.manager, client), Interest_Error.None)
		testing.expect_value(t, interest_manager_set_radius(&env.manager, client, 128), Interest_Error.None)
		testing.expect(t, stage6_send_request(&env, client, chunks[:], seq = 1))
	}

	all_active := false
	for tick in u64(1) ..< u64(400) {
		_, ok := stage6_update(&env, tick)
		testing.expect(t, ok)
		if !ok do break
		bytes_by_client: [CLIENT_COUNT + 1]int
		for i in 0 ..< len(env.server.outbox) {
			message := &env.server.outbox[i]
			index := int(message.client)
			if index >= 0 && index <= CLIENT_COUNT {
				bytes_by_client[index] += chunk_message_wire_size(message)
			}
		}
		for i in 1 ..= CLIENT_COUNT {
			testing.expectf(
				t,
				bytes_by_client[i] <= settings.client_byte_budget,
				"client %d sent %d > budget %d",
				i, bytes_by_client[i], settings.client_byte_budget,
			)
		}
		rep_chunk_server_clear_outbox(&env.server)

		active := 0
		for _, sub in env.manager.subscriptions {
			if sub.state == .Active do active += 1
		}
		if active == CLIENT_COUNT {
			all_active = true
			break
		}
	}
	testing.expect(t, all_active, "all 110 simulated clients complete their snapshots")
	testing.expect_value(t, interest_manager_subscription_count(&env.manager), CLIENT_COUNT)
}

@(test)
chunk_client_snapshot_interpolation_is_smooth :: proc(t: ^testing.T) {
	interp: Rep_Interpolator
	if !rep_interpolator_init(&interp) {
		testing.fail(t)
		return
	}
	defer rep_interpolator_destroy(&interp)

	entity := ECS.Entity{ix = 1}
	from := ECS.Transform_Local {
		position = {0, 0, 0},
		rotation = quaternion(w = 1, x = 0, y = 0, z = 0),
		scale    = {1, 1, 1},
	}
	to := ECS.Transform_Local {
		position = {10, 20, -10},
		rotation = quaternion(w = 0.70710677, x = 0, y = 0.70710677, z = 0),
		scale    = {2, 2, 2},
	}
	testing.expect(t, rep_interpolator_track(&interp, entity, from, to, 0, 10))

	at_start, ok := rep_interpolator_sample(&interp, entity, 0)
	testing.expect(t, ok)
	testing.expect_value(t, at_start.position, from.position)
	at_mid, _ := rep_interpolator_sample(&interp, entity, 5)
	testing.expectf(t, abs(at_mid.position.x - 5) < 1e-4, "x=%f", at_mid.position.x)
	testing.expectf(t, abs(at_mid.position.y - 10) < 1e-4, "y=%f", at_mid.position.y)
	testing.expectf(t, abs(at_mid.scale.x - 1.5) < 1e-4, "scale=%f", at_mid.scale.x)
	q_length := at_mid.rotation.w * at_mid.rotation.w +
		at_mid.rotation.x * at_mid.rotation.x +
		at_mid.rotation.y * at_mid.rotation.y +
		at_mid.rotation.z * at_mid.rotation.z
	testing.expectf(t, abs(q_length - 1) < 1e-4, "rotation norm=%f", q_length)
	at_quarter, _ := rep_interpolator_sample(&interp, entity, 2)
	at_three_quarter, _ := rep_interpolator_sample(&interp, entity, 8)
	testing.expect(t, at_quarter.position.x < at_mid.position.x)
	testing.expect(t, at_mid.position.x < at_three_quarter.position.x)
	at_end, _ := rep_interpolator_sample(&interp, entity, 10)
	testing.expect_value(t, at_end.position, to.position)
	after_end, _ := rep_interpolator_sample(&interp, entity, 20)
	testing.expect_value(t, after_end.position, to.position)

	rep_interpolator_remove(&interp, entity)
	_, still_there := rep_interpolator_sample(&interp, entity, 5)
	testing.expect(t, !still_there)
}

@(test)
interest_update_is_allocation_free_and_subscription_indexes_work :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	allocator := mem.tracking_allocator(&track)

	settings := ECS.WORLD_DEFAULT_SETTINGS
	settings.entities_capacity = 32
	settings.builtin_capacity = 4
	world := ECS.world_create(settings, allocator)
	if world == nil {
		mem.tracking_allocator_destroy(&track)
		testing.fail(t)
		return
	}

	idx := ECS.world_chunk_index(world)
	chunk_a := stage6_chunk(0)
	chunk_b := stage6_chunk(128)
	_ = ECS.chunk_index_register(idx, chunk_a, ECS.chunk_calculate_bounds(chunk_a, 64))
	_ = ECS.chunk_index_register(idx, chunk_b, ECS.chunk_calculate_bounds(chunk_b, 64))
	_ = ECS.chunk_index_toggle_state(idx, chunk_a, .Replicated, true)
	_ = ECS.chunk_index_toggle_state(idx, chunk_b, .Replicated, true)

	manager: Interest_Manager
	manager_settings := INTEREST_MANAGER_DEFAULT_SETTINGS
	manager_settings.client_capacity = 8
	manager_settings.initial_event_cap = 8
	testing.expect(t, interest_manager_init(&manager, world, manager_settings, allocator))
	testing.expect_value(t, interest_manager_register_client(&manager, Client_ID(1)), Interest_Error.None)
	testing.expect_value(t, interest_manager_set_radius(&manager, Client_ID(1), 128), Interest_Error.None)

	// Warm up allocations and buffers.
	interest_manager_update(&manager, 1)
	interest_manager_clear_events(&manager)
	// Allocate subscription/index buffers up front once.
	epoch_a := ECS.chunk_index_epoch(idx, chunk_a)
	result, err := interest_manager_subscribe_chunk(&manager, Client_ID(1), chunk_a, epoch_a, 0, 1)
	testing.expect_value(t, result, Interest_Subscribe_Result.New)
	testing.expect_value(t, err, Interest_Error.None)
	result, err = interest_manager_subscribe_chunk(&manager, Client_ID(1), chunk_a, epoch_a, 0, 2)
	testing.expect_value(t, result, Interest_Subscribe_Result.Duplicate)
	testing.expect_value(t, err, Interest_Error.None)
	stale_hint := epoch_a + 1
	result, err = interest_manager_subscribe_chunk(&manager, Client_ID(1), chunk_a, epoch_a, stale_hint, 3)
	testing.expect_value(t, result, Interest_Subscribe_Result.Resend_Snapshot)
	testing.expect_value(t, err, Interest_Error.None)
	testing.expect_value(t, interest_manager_subscription_count(&manager), 1)
	testing.expect_value(t, interest_manager_chunk_subscriber_count(&manager, chunk_a), 1)
	testing.expect_value(t, len(interest_manager_client_subscriptions(&manager, Client_ID(1))), 1)
	subscribers := interest_manager_chunk_subscribers(&manager, chunk_a)
	if len(subscribers) != 1 || subscribers[0] != Client_ID(1) {
		testing.fail(t)
	} else {
		testing.expect_value(t, subscribers[0], Client_ID(1))
	}

	alloc_count_after_warmup := track.total_allocation_count
	current_after_warmup := track.current_memory_allocated
	for tick in u64(2) ..< u64(12) {
		interest_manager_update(&manager, tick)
		interest_manager_clear_events(&manager)
	}
	testing.expect_value(t, track.total_allocation_count, alloc_count_after_warmup)
	testing.expect_value(t, track.current_memory_allocated, current_after_warmup)

	_ = interest_manager_release_chunk(&manager, Client_ID(1), chunk_a)
	testing.expect_value(t, interest_manager_subscription_count(&manager), 0)
	interest_manager_unregister_client(&manager, Client_ID(1))
	interest_manager_destroy(&manager)
	ECS.world_destroy(world)
	testing.expect_value(t, track.current_memory_allocated, i64(0))
	mem.tracking_allocator_destroy(&track)
}
