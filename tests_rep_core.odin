// Pins the Stage 5 replication core: change policies, quantization error
// budgets, Rep_Component declarations, ownership-filtered change gather,
// RPC target routing and RepNotify dispatch.

package BF_REP

import "core:math"
import "core:mem"
import "core:testing"
import mth "../../Core/BF_Math"
import ECS "../BF_ECS"
import ode "../BF_ECS/ode_ecs/src"

Test_RPC_Record :: struct {
	count: int,
	last:  Rep_RPC_Message,
}

@(private)
test_rpc_handler :: proc(message: ^Rep_RPC_Message, user_data: rawptr) -> bool {
	record := cast(^Test_RPC_Record)user_data
	if record == nil do return false
	record.count += 1
	record.last = message^
	return true
}

Test_Notify_Record :: struct {
	count: int,
	last:  Rep_Event,
}

@(private)
test_notify_handler :: proc(
	entity: ECS.Entity,
	component: ECS.Component_ID,
	revision: ECS.Component_Revision,
	user_data: rawptr,
) {
	record := cast(^Test_Notify_Record)user_data
	if record == nil do return
	record.count += 1
	record.last = Rep_Event {
		entity    = entity,
		component = component,
		revision  = revision,
	}
}

@(private)
test_owner_of :: proc(entity: ECS.Entity, user_data: rawptr) -> Client_ID {
	_ = entity
	return (cast(^Client_ID)user_data)^
}

@(test)
rep_component_declaration_adds_finds_and_removes :: proc(t: ^testing.T) {
	component: Rep_Component
	transform := Rep_Entry {
		component = ECS.Component_ID(3),
		ownership = .All,
		policy    = .Continuous,
		priority  = 4,
		channel   = .Unreliable_Sequenced,
	}
	health := Rep_Entry {
		component = ECS.Component_ID(4),
		ownership = .Owner_Only,
		policy    = .Dormant,
		priority  = 9,
	}

	testing.expect(t, rep_component_add(&component, transform))
	testing.expect(t, rep_component_add(&component, health))
	testing.expect(t, !rep_component_add(&component, transform), "duplicate rejected")
	testing.expect_value(t, component.count, u8(2))

	found := rep_component_find(&component, transform.component)
	if found == nil {
		testing.fail(t)
		return
	}
	testing.expect_value(t, found.policy, Rep_Change_Policy.Continuous)
	testing.expect_value(t, found.priority, u8(4))

	testing.expect(t, rep_component_remove(&component, transform.component))
	testing.expect_value(t, component.count, u8(1))
	testing.expect_value(t, rep_component_find(&component, transform.component), nil)
	testing.expect(t, !rep_component_remove(&component, transform.component))

	// Capacity is bounded and invalid ids are rejected.
	full: Rep_Component
	for i in 0 ..< REP_MAX_COMPONENTS {
		testing.expect(t, rep_component_add(&full, Rep_Entry{component = ECS.Component_ID(i + 1)}))
	}
	testing.expect(t, !rep_component_add(&full, Rep_Entry{component = ECS.Component_ID(99)}))
	testing.expect(t, !rep_component_add(&full, Rep_Entry{component = ECS.COMPONENT_INVALID}))
}

@(test)
rep_change_policies_drive_send_timing :: proc(t: ^testing.T) {
	state: Rep_Send_State

	// Static: once, then never.
	testing.expect(t, rep_should_send(.Static, &state, 0, true, 0))
	rep_mark_sent(&state, 0)
	testing.expect(t, !rep_should_send(.Static, &state, 1, true, 0))

	// Dormant: only on change, with a rate floor after the first send.
	state = {}
	testing.expect(t, !rep_should_send(.Dormant, &state, 0, false, 5))
	testing.expect(t, rep_should_send(.Dormant, &state, 0, true, 5))
	rep_mark_sent(&state, 10)
	testing.expect(t, !rep_should_send(.Dormant, &state, 12, true, 5), "inside rate floor")
	testing.expect(t, rep_should_send(.Dormant, &state, 15, true, 5), "rate floor elapsed")
	rep_mark_sent(&state, 15)
	testing.expect(t, !rep_should_send(.Dormant, &state, 16, false, 5), "sleeps when unchanged")

	// Continuous: every tick.
	state = {}
	for tick in 0 ..< 4 {
		testing.expect(t, rep_should_send(.Continuous, &state, u64(tick), false, 0))
	}
}

@(test)
rep_position_and_scalar_quantization_stay_within_budget :: proc(t: ^testing.T) {
	min := mth.Vec3{-100, 0, -50}
	max := mth.Vec3{100, 200, 50}
	value := mth.Vec3{37.25, 123.5, -12.75}

	quantized := rep_quantize_position(value, min, max)
	restored := rep_dequantize_position(quantized, min, max)
	budget := rep_position_error(min, max) + 1e-4
	testing.expectf(t, abs(restored.x - value.x) <= budget, "x error %f", abs(restored.x - value.x))
	testing.expectf(t, abs(restored.y - value.y) <= budget, "y error %f", abs(restored.y - value.y))
	testing.expectf(t, abs(restored.z - value.z) <= budget, "z error %f", abs(restored.z - value.z))

	health := rep_quantize_u16(73.4, 0, 100)
	restored_health := rep_dequantize_u16(health, 0, 100)
	testing.expect(t, abs(restored_health - 73.4) <= rep_u16_error(0, 100) + 1e-4)

	// Raw fallback only when the tolerance is tighter than the quantized step.
	tight := rep_quantize_field(73.4, 0, 100, 1e-6)
	testing.expect(t, tight.value & REP_FIELD_RAW_BIT != 0)
	testing.expect(t, abs(rep_dequantize_field(tight, 0, 100) - 73.4) <= 1e-6)

	loose := rep_quantize_field(73.4, 0, 100, 1.0)
	testing.expect(t, loose.value & REP_FIELD_RAW_BIT == 0)
	testing.expect(t, abs(rep_dequantize_field(loose, 0, 100) - 73.4) <= 1.0)
}

@(test)
rep_smallest_three_quaternion_round_trips :: proc(t: ^testing.T) {
	rotations := [4]quaternion128 {
		quaternion(w = 1, x = 0, y = 0, z = 0),
		quaternion(w = 0.70710677, x = 0.70710677, y = 0, z = 0),
		quaternion(w = 0.5, x = -0.5, y = 0.5, z = 0.5),
		quaternion(w = 0.4, x = 0.3, y = -0.5, z = 0.7),
	}
	for rotation in rotations {
		length := math.sqrt(
			rotation.x * rotation.x + rotation.y * rotation.y +
			rotation.z * rotation.z + rotation.w * rotation.w,
		)
		normalized := quaternion(
			w = rotation.w / length,
			x = rotation.x / length,
			y = rotation.y / length,
			z = rotation.z / length,
		)
		restored := rep_dequantize_rotation(rep_quantize_rotation(normalized))
		dot := abs(
			normalized.x * restored.x + normalized.y * restored.y +
			normalized.z * restored.z + normalized.w * restored.w,
		)
		testing.expectf(t, dot >= 1 - REP_QUAT_QUANT_MAX_ERROR, "dot=%f", dot)
	}
}

@(test)
rep_rpc_routing_matches_endpoint_role :: proc(t: ^testing.T) {
	server: Rep_Router
	client: Rep_Router
	other_client: Rep_Router
	if !rep_router_init(&server, true, CLIENT_SERVER) ||
	   !rep_router_init(&client, false, Client_ID(1)) ||
	   !rep_router_init(&other_client, false, Client_ID(2)) {
		testing.fail(t)
		return
	}
	defer rep_router_destroy(&server)
	defer rep_router_destroy(&client)
	defer rep_router_destroy(&other_client)

	record: Test_RPC_Record
	testing.expect(t, rep_router_register(&server, Rep_RPC_ID(1), test_rpc_handler, &record))
	testing.expect(t, rep_router_register(&client, Rep_RPC_ID(1), test_rpc_handler, &record))
	testing.expect(t, rep_router_register(&other_client, Rep_RPC_ID(1), test_rpc_handler, &record))

	// Send-side legality.
	testing.expect(t, rep_router_send_allowed(&client, .Server))
	testing.expect(t, !rep_router_send_allowed(&client, .Client))
	testing.expect(t, !rep_router_send_allowed(&client, .Multicast))
	testing.expect(t, !rep_router_send_allowed(&server, .Server))
	testing.expect(t, rep_router_send_allowed(&server, .Client))
	testing.expect(t, rep_router_send_allowed(&server, .Multicast))
	_, missing_target := rep_router_send(&server, Rep_RPC_ID(1), .Client)
	testing.expect(t, !missing_target, "Client RPC needs a target")

	server_call, ok := rep_router_send(&client, Rep_RPC_ID(1), .Server)
	if !ok {
		testing.fail(t)
		return
	}
	testing.expect(t, rep_router_receive(&server, &server_call))
	testing.expect_value(t, record.count, 1)
	testing.expect(t, !rep_router_receive(&client, &server_call), "server RPC not for clients")

	client_call, ok2 := rep_router_send(&server, Rep_RPC_ID(1), .Client, Client_ID(1))
	if !ok2 {
		testing.fail(t)
		return
	}
	testing.expect(t, rep_router_receive(&client, &client_call))
	testing.expect_value(t, record.count, 2)
	testing.expect(t, !rep_router_receive(&other_client, &client_call), "addressed to client 1")
	testing.expect(t, !rep_router_receive(&server, &client_call), "client RPC not for the server")

	multicast, ok3 := rep_router_send(&server, Rep_RPC_ID(1), .Multicast)
	if !ok3 {
		testing.fail(t)
		return
	}
	testing.expect(t, rep_router_receive(&server, &multicast))
	testing.expect(t, rep_router_receive(&client, &multicast))
	testing.expect(t, rep_router_receive(&other_client, &multicast))
	testing.expect_value(t, record.count, 5)
}

@(test)
rep_gather_filters_by_ownership_and_declaration :: proc(t: ^testing.T) {
	settings := ECS.WORLD_DEFAULT_SETTINGS
	settings.entities_capacity = 16
	settings.builtin_capacity = 4
	world := ECS.world_create(settings)
	if world == nil {
		testing.fail(t)
		return
	}
	defer ECS.world_destroy(world)

	table: ode.Table(Rep_Component)
	if ode.table__init(&table, &world.gameplay.ecs, 8) != nil {
		testing.fail(t)
		return
	}
	if ECS.world_register_component(
		Rep_Component, world, .Gameplay, "Rep_Component", &table, {.Runtime, .Replicable},
	) == ECS.COMPONENT_INVALID {
		testing.fail(t)
		return
	}

	transform := ECS.component_id(ECS.Transform, &world.registry)
	render_model := ECS.component_id(ECS.Render_Model, &world.registry)
	if transform == ECS.COMPONENT_INVALID || render_model == ECS.COMPONENT_INVALID {
		testing.fail(t)
		return
	}

	entity := ECS.world_create_entity(world)
	if entity == ECS.ENTITY_INVALID {
		testing.fail(t)
		return
	}
	declaration, err := ode.add_component(&table, entity)
	if err != nil {
		testing.fail(t)
		return
	}
	testing.expect(t, rep_component_add(declaration, Rep_Entry {
		component = transform,
		ownership = .All,
		policy    = .Continuous,
	}))
	testing.expect(t, rep_component_add(declaration, Rep_Entry {
		component = render_model,
		ownership = .Owner_Only,
		policy    = .Static,
	}))

	transform_revision := ECS.world_revision_touch(world, entity, transform)
	ECS.world_revision_touch(world, entity, render_model)
	keys := ECS.world_revision_dirty(world)

	owner := Client_ID(1)
	changes: [dynamic]Rep_Change
	defer delete(changes)
	testing.expect_value(
		t,
		rep_gather_changes(world, &table, keys, owner, test_owner_of, &owner, &changes),
		2,
	)
	testing.expect_value(t, changes[0].component, transform)
	testing.expect_value(t, changes[0].revision, transform_revision)
	testing.expect_value(t, changes[1].component, render_model)

	clear(&changes)
	other := Client_ID(2)
	testing.expect_value(
		t,
		rep_gather_changes(world, &table, keys, other, test_owner_of, &owner, &changes),
		1,
	)
	testing.expect_value(t, changes[0].component, transform)

	ECS.world_revision_clear_dirty(world)
}

@(test)
rep_notify_fires_on_changed_components :: proc(t: ^testing.T) {
	settings := ECS.WORLD_DEFAULT_SETTINGS
	settings.entities_capacity = 8
	settings.builtin_capacity = 4
	world := ECS.world_create(settings)
	if world == nil {
		testing.fail(t)
		return
	}
	defer ECS.world_destroy(world)

	queue: Rep_Event_Queue
	if !rep_event_queue_init(&queue) {
		testing.fail(t)
		return
	}
	defer rep_event_queue_destroy(&queue)

	transform := ECS.component_id(ECS.Transform, &world.registry)
	render_model := ECS.component_id(ECS.Render_Model, &world.registry)

	record: Test_Notify_Record
	testing.expect(t, rep_event_register(&queue, transform, test_notify_handler))
	testing.expect(t, rep_event_register(&queue, render_model, test_notify_handler))

	entity := ECS.world_create_entity(world)
	ECS.world_revision_touch(world, entity, transform)
	ECS.world_revision_touch(world, entity, render_model)
	keys := ECS.world_revision_dirty(world)
	testing.expect_value(t, rep_event_collect(world, &queue, keys), 2)
	testing.expect_value(t, rep_event_dispatch(&queue, &record), 2)
	testing.expect_value(t, record.count, 2)
	ECS.world_revision_clear_dirty(world)

	// The queue is cleared after dispatch, and a wildcard notify sees everything.
	testing.expect_value(t, rep_event_dispatch(&queue, &record), 0)
	testing.expect(t, rep_event_register(&queue, ECS.COMPONENT_INVALID, test_notify_handler))
	second := ECS.world_revision_touch(world, entity, transform)
	keys = ECS.world_revision_dirty(world)
	testing.expect_value(t, rep_event_collect(world, &queue, keys), 1)
	testing.expect_value(t, rep_event_dispatch(&queue, &record), 2)
	testing.expect_value(t, record.last.revision, second)
}

@(private)
Test_Health :: struct {
	value: f32,
}

@(private)
Test_Health_Wire :: struct #packed {
	value: u16,
}

@(private)
test_rep_health_encode :: proc(
	world: ^ECS.World,
	entity: ECS.Entity,
	out: ^[dynamic]u8,
	user_data: rawptr,
) -> bool {
	_ = world
	table := cast(^ode.Table(Test_Health))user_data
	if table == nil || out == nil do return false
	health := ode.table__get_component_by_entity(table, entity)
	if health == nil do return false
	wire := Test_Health_Wire{value = rep_quantize_u16(health.value, 0, 100)}
	return rep_encode_append(out, &wire, size_of(Test_Health_Wire))
}

@(private)
test_rep_health_decode :: proc(
	world: ^ECS.World,
	entity: ECS.Entity,
	payload: []u8,
	user_data: rawptr,
) -> bool {
	_ = world
	table := cast(^ode.Table(Test_Health))user_data
	if table == nil || len(payload) != size_of(Test_Health_Wire) do return false
	wire: Test_Health_Wire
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

// End-to-end entity record path: a Transform + Health entity replicates
// through Rep_Component, ECS change detection drives the delta, and the client
// world receives quantized state within each codec's error budget.
@(test)
rep_transform_and_health_replicate_through_delta_packet :: proc(t: ^testing.T) {
	settings := ECS.WORLD_DEFAULT_SETTINGS
	settings.entities_capacity = 16
	settings.builtin_capacity = 8
	server_world := ECS.world_create(settings)
	client_world := ECS.world_create(settings)
	if server_world == nil || client_world == nil {
		testing.fail(t)
		return
	}
	defer ECS.world_destroy(server_world)
	defer ECS.world_destroy(client_world)

	health_server: ode.Table(Test_Health)
	health_client: ode.Table(Test_Health)
	if ode.table__init(&health_server, &server_world.gameplay.ecs, 8) != nil ||
	   ode.table__init(&health_client, &client_world.gameplay.ecs, 8) != nil {
		testing.fail(t)
		return
	}
	health_id := ECS.world_register_component(
		Test_Health, server_world, .Gameplay, "Test_Health", &health_server, {.Runtime, .Replicable},
	)
	health_id_client := ECS.world_register_component(
		Test_Health, client_world, .Gameplay, "Test_Health", &health_client, {.Runtime, .Replicable},
	)
	if health_id == ECS.COMPONENT_INVALID || health_id_client != health_id {
		testing.fail(t)
		return
	}

	rep_table: ode.Table(Rep_Component)
	if ode.table__init(&rep_table, &server_world.gameplay.ecs, 8) != nil {
		testing.fail(t)
		return
	}
	if ECS.world_register_component(
		Rep_Component, server_world, .Gameplay, "Rep_Component", &rep_table, {.Runtime, .Replicable},
	) == ECS.COMPONENT_INVALID {
		testing.fail(t)
		return
	}

	transform_id := ECS.component_id(ECS.Transform, &server_world.registry)
	if transform_id == ECS.COMPONENT_INVALID ||
	   transform_id != ECS.component_id(ECS.Transform, &client_world.registry) {
		testing.fail(t)
		return
	}

	entity := ECS.world_create_entity(server_world)
	if entity == ECS.ENTITY_INVALID {
		testing.fail(t)
		return
	}
	transform, transform_err := ode.add_component(&server_world.builtin.transform, entity)
	health, health_err := ode.add_component(&health_server, entity)
	declaration, declaration_err := ode.add_component(&rep_table, entity)
	if transform_err != nil || health_err != nil || declaration_err != nil {
		testing.fail(t)
		return
	}
	transform.local = ECS.Transform_Local {
		position = {12.5, 3.25, -7.0},
		rotation = quaternion(w = 0.70710677, x = 0.70710677, y = 0, z = 0),
		scale    = {1.0, 2.0, 1.0},
	}
	health.value = 73.4
	testing.expect(t, rep_component_add(declaration, Rep_Entry{
		component = transform_id,
		ownership = .All,
		policy    = .Continuous,
		priority  = 5,
		channel   = .Unreliable_Sequenced,
	}))
	testing.expect(t, rep_component_add(declaration, Rep_Entry{
		component         = health_id,
		ownership         = .All,
		policy            = .Dormant,
		priority          = 8,
		channel           = .Reliable_Ordered,
		rate_floor_ticks  = 2,
	}))

	transform_revision := ECS.world_revision_touch(server_world, entity, transform_id)
	health_revision := ECS.world_revision_touch(server_world, entity, health_id)
	if transform_revision == ECS.COMPONENT_REVISION_NONE ||
	   health_revision == ECS.COMPONENT_REVISION_NONE {
		testing.fail(t)
		return
	}

	transform_config := Rep_Transform_Codec_Config {
		position_min = {-50, 0, -50},
		position_max = {50, 100, 50},
		scale_min    = {0.1, 0.1, 0.1},
		scale_max    = {10, 10, 10},
	}
	transform_codec := rep_transform_codec(&transform_config)
	health_codec_server := Rep_Codec {
		encode    = test_rep_health_encode,
		decode    = test_rep_health_decode,
		max_error = rep_u16_error(0, 100),
		user_data = rawptr(&health_server),
	}
	health_codec_client := health_codec_server
	health_codec_client.user_data = rawptr(&health_client)

	server_codecs, client_codecs: Rep_Codec_Registry
	if !rep_codec_registry_init(&server_codecs) || !rep_codec_registry_init(&client_codecs) {
		testing.fail(t)
		return
	}
	defer rep_codec_registry_destroy(&server_codecs)
	defer rep_codec_registry_destroy(&client_codecs)
	testing.expect(t, rep_codec_register(&server_codecs, transform_id, transform_codec))
	testing.expect(t, rep_codec_register(&client_codecs, transform_id, transform_codec))
	testing.expect(t, rep_codec_register(&server_codecs, health_id, health_codec_server))
	testing.expect(t, rep_codec_register(&client_codecs, health_id, health_codec_client))

	packet: Rep_Packet
	if !rep_packet_init(&packet) {
		testing.fail(t)
		return
	}
	defer rep_packet_destroy(&packet)
	send_states := make(map[Rep_Send_Key]Rep_Send_State)
	defer delete(send_states)
	client_state: Rep_Client_State
	if !rep_client_state_init(&client_state, client_world) {
		testing.fail(t)
		return
	}
	defer rep_client_state_destroy(&client_state)

	// Tick 0: both components are dirty and fit within the policies.
	keys := ECS.world_revision_dirty(server_world)
	count, ok := rep_build_delta(
		server_world, &rep_table, keys, Client_ID(1), nil, nil,
		&server_codecs, &send_states, 0, &packet,
	)
	testing.expect(t, ok)
	testing.expect_value(t, count, 2)
	ECS.world_revision_clear_dirty(server_world)
	saw_transform := false
	saw_health := false
	for record in packet.records {
		if record.component == transform_id {
			saw_transform = true
			testing.expect_value(t, record.revision, transform_revision)
		}
		if record.component == health_id {
			saw_health = true
			testing.expect_value(t, record.revision, health_revision)
		}
	}
	testing.expect(t, saw_transform, "transform record present")
	testing.expect(t, saw_health, "health record present")

	applied, applied_ok := rep_apply_packet(&client_state, &client_codecs, &packet)
	testing.expect(t, applied_ok)
	testing.expect_value(t, applied, 2)
	client_entity, mapped := client_state.entities[entity]
	testing.expect(t, mapped, "client entity created from record")
	if !mapped {
		return
	}
	client_transform := ode.table__get_component_by_entity(&client_world.builtin.transform, client_entity)
	client_health := ode.table__get_component_by_entity(&health_client, client_entity)
	if client_transform == nil || client_health == nil {
		testing.fail(t)
		return
	}
	bound := transform_codec.max_error + 1e-4
	testing.expectf(t, abs(client_transform.local.position.x - 12.5) <= bound, "x=%f", client_transform.local.position.x)
	testing.expectf(t, abs(client_transform.local.position.y - 3.25) <= bound, "y=%f", client_transform.local.position.y)
	testing.expectf(t, abs(client_transform.local.position.z + 7.0) <= bound, "z=%f", client_transform.local.position.z)
	testing.expectf(t, abs(client_transform.local.scale.y - 2.0) <= bound, "scale=%f", client_transform.local.scale.y)
	rotation_dot := abs(
		client_transform.local.rotation.w * 0.70710677 + client_transform.local.rotation.x * 0.70710677,
	)
	testing.expectf(t, rotation_dot >= 1 - REP_QUAT_QUANT_MAX_ERROR, "rotation dot=%f", rotation_dot)
	testing.expectf(t, abs(client_health.value - 73.4) <= rep_u16_error(0, 100) + 1e-4, "health=%f", client_health.value)
	testing.expect(t, ECS.world_revision_get(client_world, client_entity, transform_id) != ECS.COMPONENT_REVISION_NONE)
	testing.expect(t, ECS.world_revision_get(client_world, client_entity, health_id) != ECS.COMPONENT_REVISION_NONE)

	// Tick 1: no ECS changes. Continuous transform still replicates; Dormant
	// health is omitted because it was not dirtied.
	rep_packet_clear(&packet)
	keys = ECS.world_revision_dirty(server_world)
	count, ok = rep_build_delta(
		server_world, &rep_table, keys, Client_ID(1), nil, nil,
		&server_codecs, &send_states, 1, &packet,
	)
	testing.expect(t, ok)
	testing.expect_value(t, count, 1)
	testing.expect_value(t, packet.records[0].component, transform_id)
	applied, applied_ok = rep_apply_packet(&client_state, &client_codecs, &packet)
	testing.expect(t, applied_ok)
	testing.expect_value(t, applied, 1)

	// Tick 2: health becomes dirty, passes its rate floor and reaches the client.
	health.value = 42.0
	ECS.world_revision_touch(server_world, entity, health_id)
	rep_packet_clear(&packet)
	keys = ECS.world_revision_dirty(server_world)
	count, ok = rep_build_delta(
		server_world, &rep_table, keys, Client_ID(1), nil, nil,
		&server_codecs, &send_states, 2, &packet,
	)
	testing.expect(t, ok)
	testing.expect_value(t, count, 2)
	ECS.world_revision_clear_dirty(server_world)
	applied, applied_ok = rep_apply_packet(&client_state, &client_codecs, &packet)
	testing.expect(t, applied_ok)
	testing.expect_value(t, applied, 2)
	testing.expectf(t, abs(client_health.value - 42.0) <= rep_u16_error(0, 100) + 1e-4, "health=%f", client_health.value)

	// Tick 3: health changes again but is still inside its rate floor, so only
	// the Continuous transform goes out.
	health.value = 43.0
	ECS.world_revision_touch(server_world, entity, health_id)
	rep_packet_clear(&packet)
	keys = ECS.world_revision_dirty(server_world)
	count, ok = rep_build_delta(
		server_world, &rep_table, keys, Client_ID(1), nil, nil,
		&server_codecs, &send_states, 3, &packet,
	)
	testing.expect(t, ok)
	testing.expect_value(t, count, 1)
	testing.expect_value(t, packet.records[0].component, transform_id)
	applied, applied_ok = rep_apply_packet(&client_state, &client_codecs, &packet)
	testing.expect(t, applied_ok)
	testing.expect_value(t, applied, 1)
	testing.expectf(t, abs(client_health.value - 42.0) <= rep_u16_error(0, 100) + 1e-4, "health unchanged=%f", client_health.value)
	ECS.world_revision_clear_dirty(server_world)
}

@(private)
test_rep_server_mode_scene :: proc(t: ^testing.T, mode: Server_Mode) {
	settings := ECS.WORLD_DEFAULT_SETTINGS
	settings.entities_capacity = 16
	settings.builtin_capacity = 8
	server_world := ECS.world_create(settings)
	client_world := ECS.world_create(settings)
	if server_world == nil || client_world == nil {
		testing.fail(t)
		return
	}
	defer ECS.world_destroy(server_world)
	defer ECS.world_destroy(client_world)

	rep_table: ode.Table(Rep_Component)
	if ode.table__init(&rep_table, &server_world.gameplay.ecs, 8) != nil {
		testing.fail(t)
		return
	}
	if ECS.world_register_component(
		Rep_Component, server_world, .Gameplay, "Rep_Component", &rep_table, {.Runtime, .Replicable},
	) == ECS.COMPONENT_INVALID {
		testing.fail(t)
		return
	}
	transform_id := ECS.component_id(ECS.Transform, &server_world.registry)
	if transform_id == ECS.COMPONENT_INVALID ||
	   transform_id != ECS.component_id(ECS.Transform, &client_world.registry) {
		testing.fail(t)
		return
	}

	entity := ECS.world_create_entity(server_world)
	if entity == ECS.ENTITY_INVALID {
		testing.fail(t)
		return
	}
	transform, transform_err := ode.add_component(&server_world.builtin.transform, entity)
	declaration, declaration_err := ode.add_component(&rep_table, entity)
	if transform_err != nil || declaration_err != nil {
		testing.fail(t)
		return
	}
	transform.local = ECS.Transform_Local {
		position = {9.5, -2.0, 4.25},
		rotation = quaternion(w = 1, x = 0, y = 0, z = 0),
		scale    = {1, 1, 1},
	}
	testing.expect(t, rep_component_add(declaration, Rep_Entry{
		component = transform_id,
		ownership = .All,
		policy    = .Continuous,
		channel   = .Unreliable_Sequenced,
	}))
	ECS.world_revision_touch(server_world, entity, transform_id)

	config := Rep_Transform_Codec_Config {
		position_min = {-20, -20, -20},
		position_max = {20, 20, 20},
		scale_min    = {0.1, 0.1, 0.1},
		scale_max    = {4, 4, 4},
	}
	codec := rep_transform_codec(&config)
	server_codecs, client_codecs: Rep_Codec_Registry
	if !rep_codec_registry_init(&server_codecs) || !rep_codec_registry_init(&client_codecs) {
		testing.fail(t)
		return
	}
	defer rep_codec_registry_destroy(&server_codecs)
	defer rep_codec_registry_destroy(&client_codecs)
	testing.expect(t, rep_codec_register(&server_codecs, transform_id, codec))
	testing.expect(t, rep_codec_register(&client_codecs, transform_id, codec))

	server: Rep_Server
	if !rep_server_init(&server, server_world, &rep_table, &server_codecs, {
		mode = mode, snapshot_interval = 2,
	}) {
		testing.fail(t)
		return
	}
	defer rep_server_destroy(&server)
	client_state: Rep_Client_State
	if !rep_client_state_init(&client_state, client_world) {
		testing.fail(t)
		return
	}
	defer rep_client_state_destroy(&client_state)

	if mode == .Local {
		testing.expect(t, rep_server_attach_local_host(&server, Client_ID(1), &client_state, &client_codecs))
	} else {
		testing.expect(t, rep_server_add_client(&server, Client_ID(1)))
	}

	// Tick 1 is not a snapshot tick.
	records, ok := rep_server_step(&server)
	testing.expect(t, ok)
	testing.expect_value(t, records, 0)
	testing.expect_value(t, server.tick, u64(1))

	if mode == .Headless {
		// Tick 2 is due, but the client is still Connecting.
		records, ok = rep_server_step(&server)
		testing.expect(t, ok)
		testing.expect_value(t, records, 0)
		client := rep_server_find_client(&server, Client_ID(1))
		if client == nil {
			testing.fail(t)
			return
		}
		testing.expect_value(t, client.status, Rep_Client_Status.Connecting)
		testing.expect(t, !client.has_snapshot)

		testing.expect(t, rep_server_set_client_status(&server, Client_ID(1), .Connected))
		records, ok = rep_server_step(&server) // tick 3: not due
		testing.expect(t, ok)
		testing.expect_value(t, records, 0)
		records, ok = rep_server_step(&server) // tick 4: due
		testing.expect(t, ok)
		testing.expect_value(t, records, 1)
		client = rep_server_find_client(&server, Client_ID(1))
		if client == nil {
			testing.fail(t)
			return
		}
		testing.expect(t, client.has_snapshot)
		testing.expect_value(t, client.last_snapshot_tick, u64(4))
		testing.expect_value(t, len(client.packet.records), 1)
		applied, applied_ok := rep_apply_packet(&client_state, &client_codecs, &client.packet)
		testing.expect(t, applied_ok)
		testing.expect_value(t, applied, 1)

		testing.expect(t, rep_server_set_client_status(&server, Client_ID(1), .Disconnecting))
		records, ok = rep_server_step(&server) // tick 5: not due
		testing.expect(t, ok)
		testing.expect_value(t, records, 0)
		records, ok = rep_server_step(&server) // tick 6: due, but disconnecting
		testing.expect(t, ok)
		testing.expect_value(t, records, 0)
	} else {
		// The LOCAL loopback host is connected and applies the tick-2 packet
		// through the same client path.
		records, ok = rep_server_step(&server)
		testing.expect(t, ok)
		testing.expect_value(t, records, 1)
		client := rep_server_find_client(&server, Client_ID(1))
		if client == nil {
			testing.fail(t)
			return
		}
		testing.expect(t, client.has_snapshot)
		testing.expect_value(t, client.last_snapshot_tick, u64(2))
		testing.expect_value(t, len(client.packet.records), 1)
	}

	testing.expect_value(t, len(client_state.entities), 1)
	client_entity, mapped := client_state.entities[entity]
	testing.expect(t, mapped, "client entity replicated")
	if !mapped {
		return
	}
	client_transform := ode.table__get_component_by_entity(&client_world.builtin.transform, client_entity)
	if client_transform == nil {
		testing.fail(t)
		return
	}
	bound := codec.max_error + 1e-4
	testing.expectf(t, abs(client_transform.local.position.x - 9.5) <= bound, "x=%f", client_transform.local.position.x)
	testing.expectf(t, abs(client_transform.local.position.y + 2.0) <= bound, "y=%f", client_transform.local.position.y)
	testing.expectf(t, abs(client_transform.local.position.z - 4.25) <= bound, "z=%f", client_transform.local.position.z)
	testing.expect(t, ECS.world_revision_get(client_world, client_entity, transform_id) != ECS.COMPONENT_REVISION_NONE)
}

@(test)
rep_server_headless_and_local_replicate_same_scene :: proc(t: ^testing.T) {
	test_rep_server_mode_scene(t, .Headless)
	test_rep_server_mode_scene(t, .Local)
}
