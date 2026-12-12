// Pins the Stage 5 replication core: change policies, quantization error
// budgets, Rep_Component declarations, ownership-filtered change gather,
// RPC target routing and RepNotify dispatch.

package BF_REP

import "core:math"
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
