// Pins Stage 7: quantized input sequencing/redundancy, server-authoritative
// application, client prediction with rewind/replay and smooth visual
// correction, dormant interaction rejection rollback, prediction abort on
// chunk release/epoch change, server lag compensation and the input/snapshot
// transport path.

package BF_REP

import "core:testing"
import ECS "../BF_ECS"
import ode "../BF_ECS/ode_ecs/src"
import mth "../../Core/BF_Math"

@(private)
Stage7_Env :: struct {
	server_world:  ^ECS.World,
	client_world:  ^ECS.World,
	server_entity: ECS.Entity,
	client_entity: ECS.Entity,
	server:        Rep_Prediction_Server,
	client:        Rep_Prediction_Client,
	server_ready:  bool,
	client_ready:  bool,
}

@(private)
stage7_identity :: proc() -> quaternion128 {
	return quaternion(w = 1, x = 0, y = 0, z = 0)
}

@(private)
stage7_env_init :: proc(
	env: ^Stage7_Env,
	start: mth.Vec3,
	server_settings: Rep_Prediction_Server_Settings = REP_PREDICTION_SERVER_DEFAULT_SETTINGS,
	client_settings: Rep_Prediction_Client_Settings = REP_PREDICTION_CLIENT_DEFAULT_SETTINGS,
) -> bool {
	env^ = {}
	world_settings := ECS.WORLD_DEFAULT_SETTINGS
	world_settings.entities_capacity = 64
	world_settings.builtin_capacity = 64
	env.server_world = ECS.world_create(world_settings)
	env.client_world = ECS.world_create(world_settings)
	if env.server_world == nil || env.client_world == nil do return false

	env.server_entity = ECS.world_create_entity(env.server_world)
	env.client_entity = ECS.world_create_entity(env.client_world)
	if env.server_entity == ECS.ENTITY_INVALID || env.client_entity == ECS.ENTITY_INVALID {
		return false
	}
	server_transform, server_err := ode.add_component(
		&env.server_world.builtin.transform, env.server_entity,
	)
	client_transform, client_err := ode.add_component(
		&env.client_world.builtin.transform, env.client_entity,
	)
	if server_err != nil || client_err != nil do return false
	local := ECS.Transform_Local {
		position = start,
		rotation = stage7_identity(),
		scale    = {1, 1, 1},
	}
	server_transform.local = local
	client_transform.local = local

	if !rep_prediction_server_init(&env.server, env.server_world, server_settings) do return false
	env.server_ready = true
	if !rep_prediction_server_track_entity(&env.server, env.server_entity, Client_ID(1)) {
		return false
	}
	if !rep_prediction_client_init(&env.client, env.client_world, client_settings) do return false
	env.client_ready = true
	if !rep_prediction_client_track_entity(
		&env.client, env.server_entity, env.client_entity,
	) {
		return false
	}
	return true
}

@(private)
stage7_env_destroy :: proc(env: ^Stage7_Env) {
	if env == nil do return
	if env.client_ready do rep_prediction_client_destroy(&env.client)
	if env.server_ready do rep_prediction_server_destroy(&env.server)
	if env.client_world != nil do ECS.world_destroy(env.client_world)
	if env.server_world != nil do ECS.world_destroy(env.server_world)
	env^ = {}
}

@(private)
stage7_apply_snapshot :: proc(
	env: ^Stage7_Env,
	via_wire: bool = false,
) -> (records: int, corrected: int, ok: bool) {
	packet: Rep_Packet
	if !rep_packet_init(&packet) do return 0, 0, false
	defer rep_packet_destroy(&packet)
	count := rep_prediction_server_write_snapshot(&env.server, Client_ID(1), &packet)
	if !via_wire {
		corr, applied := rep_prediction_client_apply_packet(&env.client, &packet)
		return count, corr, applied
	}
	bytes: [dynamic]u8
	defer delete(bytes)
	if !rep_wire_encode_rep_packet(&packet, &bytes) do return count, 0, false
	decoded: Rep_Packet
	if !rep_wire_decode_rep_packet(bytes[:], &decoded) do return count, 0, false
	defer rep_packet_destroy(&decoded)
	corr, applied := rep_prediction_client_apply_packet(&env.client, &decoded)
	return count, corr, applied
}

@(test)
rep_input_quantization_wire_and_redundancy :: proc(t: ^testing.T) {
	sample := Rep_Input_Sample {
		move_x  = 0.5,
		move_z  = -0.25,
		yaw     = 1.2345,
		buttons = {.Jump, .Interact},
	}
	cmd := rep_input_quantize(sample)
	cmd.seq = 7
	unpacked := rep_input_unpack(cmd)
	testing.expectf(t, abs(unpacked.move_x - sample.move_x) <= REP_INPUT_AXIS_ERROR + 1e-6, "x=%f", unpacked.move_x)
	testing.expectf(t, abs(unpacked.move_z - sample.move_z) <= REP_INPUT_AXIS_ERROR + 1e-6, "z=%f", unpacked.move_z)
	testing.expectf(t, abs(rep_input_wrap_angle(unpacked.yaw - sample.yaw)) <= REP_INPUT_YAW_ERROR + 1e-6, "yaw=%f", unpacked.yaw)
	testing.expect(t, .Jump in unpacked.buttons && .Interact in unpacked.buttons)

	packet := Rep_Input_Packet {
		entity = ECS.Entity{ix = 3, gen = 2},
		count  = 2,
	}
	packet.commands[0] = cmd
	packet.commands[1] = Rep_Input_Command {
		seq     = 8,
		move_x  = rep_input_quantize_axis(-1),
		move_z  = rep_input_quantize_axis(1),
		yaw     = rep_input_quantize_yaw(-2),
		buttons = 0,
	}
	testing.expect(t, rep_input_packet_valid(&packet))

	out: [dynamic]u8
	defer delete(out)
	testing.expect(t, rep_wire_encode_input_packet(&packet, &out))
	decoded: Rep_Input_Packet
	testing.expect(t, rep_wire_decode_input_packet(out[:], &decoded))
	testing.expect_value(t, decoded.entity, packet.entity)
	testing.expect_value(t, decoded.count, u8(2))
	testing.expect_value(t, decoded.commands[0].seq, u64(7))
	testing.expect_value(t, decoded.commands[1].seq, u64(8))
	testing.expect_value(t, decoded.commands[1].buttons, u16(0))

	// Malformed / invalid packets are rejected on both encode and decode.
	duplicate := packet
	duplicate.commands[1].seq = 7
	testing.expect(t, !rep_input_packet_valid(&duplicate))
	testing.expect(t, !rep_wire_encode_input_packet(&duplicate, &out))
	bad_buttons := packet
	bad_buttons.commands[0].buttons = 0x8000
	testing.expect(t, !rep_input_packet_valid(&bad_buttons))
	bad_version := make([]u8, len(out))
	defer delete(bad_version)
	copy(bad_version, out[:])
	bad_version[0] = 0
	bad_decoded: Rep_Input_Packet
	testing.expect(t, !rep_wire_decode_input_packet(bad_version, &bad_decoded))
	testing.expect(t, !rep_wire_decode_input_packet(out[:len(out) - 1], &bad_decoded))

	// Redundant client packets carry the last N unacked commands.
	env: Stage7_Env
	if !stage7_env_init(&env, {0, 0, 0}) do testing.fail_now(t, "stage7 env init")
	defer stage7_env_destroy(&env)
	for i in 1 ..= 10 {
		pkt, ok := rep_prediction_client_push_input(&env.client, env.server_entity, Rep_Input_Sample {
			move_x = 1,
			move_z = 0,
			yaw    = 0,
		})
		testing.expect(t, ok)
		expected_count := min(i, REP_INPUT_HISTORY_MAX)
		testing.expect_value(t, int(pkt.count), expected_count)
		testing.expect_value(t, pkt.commands[0].seq, u64(i - expected_count + 1))
		testing.expect_value(t, pkt.commands[expected_count - 1].seq, u64(i))
		if i == 10 {
			testing.expect(t, rep_wire_encode_input_packet(&pkt, &out))
			round_trip: Rep_Input_Packet
			testing.expect(t, rep_wire_decode_input_packet(out[:], &round_trip))
			testing.expect_value(t, int(round_trip.count), REP_INPUT_HISTORY_MAX)
			testing.expect_value(t, round_trip.commands[0].seq, u64(3))
			testing.expect_value(t, round_trip.commands[REP_INPUT_HISTORY_MAX - 1].seq, u64(10))
		}
	}

	bad_config := REP_PREDICTION_DEFAULT_CONFIG
	bad_config.fixed_dt = 0
	testing.expect(t, !rep_prediction_config_valid(bad_config))
}

@(test)
rep_input_sequencing_redundancy_and_determinism :: proc(t: ^testing.T) {
	env: Stage7_Env
	if !stage7_env_init(&env, {0, 0, 0}) do testing.fail_now(t, "stage7 env init")
	defer stage7_env_destroy(&env)

	packets: [5]Rep_Input_Packet
	for i in 0 ..< 5 {
		pkt, ok := rep_prediction_client_push_input(&env.client, env.server_entity, Rep_Input_Sample {
			move_x = 1,
			move_z = 0,
			yaw    = 0,
		})
		testing.expect(t, ok)
		packets[i] = pkt
	}

	// Reordered arrival with duplicates: p3 arrives first, p1 is stale, p5 fills
	// the gap and repeats the overlapping commands.
	queued, ok := rep_prediction_server_ingest(&env.server, Client_ID(1), &packets[2])
	testing.expect(t, ok)
	testing.expect_value(t, queued, 3)
	queued, ok = rep_prediction_server_ingest(&env.server, Client_ID(1), &packets[2])
	testing.expect(t, ok)
	testing.expect_value(t, queued, 0)
	queued, ok = rep_prediction_server_ingest(&env.server, Client_ID(1), &packets[0])
	testing.expect(t, ok)
	testing.expect_value(t, queued, 0)
	queued, ok = rep_prediction_server_ingest(&env.server, Client_ID(1), &packets[4])
	testing.expect(t, ok)
	testing.expect_value(t, queued, 2)

	// Invalid packets and packets for entities the client does not own are rejected.
	invalid := packets[4]
	invalid.count = 0
	_, ok = rep_prediction_server_ingest(&env.server, Client_ID(1), &invalid)
	testing.expect(t, !ok)
	invalid = packets[4]
	invalid.commands[0].buttons = 0xFFFF
	_, ok = rep_prediction_server_ingest(&env.server, Client_ID(1), &invalid)
	testing.expect(t, !ok)

	other_entity := ECS.world_create_entity(env.server_world)
	if other_entity == ECS.ENTITY_INVALID do testing.fail_now(t, "other entity")
	other_transform, other_err := ode.add_component(
		&env.server_world.builtin.transform, other_entity,
	)
	if other_err != nil do testing.fail_now(t, "other transform")
	other_transform.local = ECS.Transform_Local {
		position = {4, 4, 4},
		rotation = stage7_identity(),
		scale    = {1, 1, 1},
	}
	foreign_packet := packets[4]
	foreign_packet.entity = other_entity
	_, ok = rep_prediction_server_ingest(&env.server, Client_ID(1), &foreign_packet)
	testing.expect(t, !ok)

	// A packet for a client-owned entity still fails for a different client.
	testing.expect(t, rep_prediction_server_track_entity(&env.server, other_entity, Client_ID(2)))
	_, ok = rep_prediction_server_ingest(&env.server, Client_ID(1), &foreign_packet)
	testing.expect(t, !ok)

	// Non-owned / untracked entities are never predicted on the client.
	_, pushed := rep_prediction_client_push_input(&env.client, other_entity, Rep_Input_Sample{move_x = 1})
	testing.expect(t, !pushed)
	testing.expect_value(t, other_transform.local.position, mth.Vec3{4, 4, 4})

	// Tick 1 processes 4 commands (max_inputs_per_tick); tick 2 processes seq 5.
	applied, step_ok := rep_prediction_server_step(&env.server, 1)
	testing.expect(t, step_ok)
	testing.expect_value(t, applied, 4)
	state, last_seq, state_ok := rep_prediction_server_state(&env.server, env.server_entity)
	testing.expect(t, state_ok)
	testing.expect_value(t, last_seq, u64(4))
	expected_4 := 4 * 8.0 / 60.0
	testing.expectf(t, abs(state.position.x - f32(expected_4)) < 1e-5, "x=%f", state.position.x)
	transform_id := ECS.component_id(ECS.Transform, &env.server_world.registry)
	testing.expect(t, ECS.world_revision_get(env.server_world, env.server_entity, transform_id) != ECS.COMPONENT_REVISION_NONE)

	applied, step_ok = rep_prediction_server_step(&env.server, 2)
	testing.expect(t, step_ok)
	testing.expect_value(t, applied, 1)
	state, last_seq, state_ok = rep_prediction_server_state(&env.server, env.server_entity)
	testing.expect(t, state_ok)
	testing.expect_value(t, last_seq, u64(5))
	expected_5 := 5 * 8.0 / 60.0
	testing.expectf(t, abs(state.position.x - f32(expected_5)) < 1e-5, "x=%f", state.position.x)

	// Snapshot carries the processed input seq and quantized owned state.
	records, corrected, apply_ok := stage7_apply_snapshot(&env, via_wire = true)
	testing.expect(t, apply_ok)
	testing.expect_value(t, records, 1)
	testing.expect_value(t, corrected, 0)
	acked, acked_ok := rep_prediction_client_acked_seq(&env.client, env.server_entity)
	testing.expect(t, acked_ok)
	testing.expect_value(t, acked, u64(5))
	predicted, predicted_ok := rep_prediction_client_predicted_state(&env.client, env.server_entity)
	testing.expect(t, predicted_ok)
	testing.expectf(t, abs(predicted.position.x - state.position.x) < REP_PREDICTION_DEFAULT_CONFIG.correction_threshold, "client=%f server=%f", predicted.position.x, state.position.x)

	// Determinism guard: the same commands applied in another arrival order and
	// tick schedule produce bit-identical authoritative state.
	other_env: Stage7_Env
	if !stage7_env_init(&other_env, {0, 0, 0}) do testing.fail_now(t, "second env init")
	defer stage7_env_destroy(&other_env)
	for _ in 0 ..< 5 {
		_, _ = rep_prediction_client_push_input(&other_env.client, other_env.server_entity, Rep_Input_Sample {
			move_x = 1,
			move_z = 0,
			yaw    = 0,
		})
	}
	stored_packet: Rep_Input_Packet
	stored_packet, _ = rep_prediction_client_resend_input(&other_env.client, other_env.server_entity)
	queued, ok = rep_prediction_server_ingest(&other_env.server, Client_ID(1), &stored_packet)
	testing.expect(t, ok)
	testing.expect_value(t, queued, 5)
	_, _ = rep_prediction_server_step(&other_env.server, 1)
	_, _ = rep_prediction_server_step(&other_env.server, 2)
	other_state, other_last, other_ok := rep_prediction_server_state(&other_env.server, other_env.server_entity)
	testing.expect(t, other_ok)
	testing.expect_value(t, other_last, u64(5))
	testing.expect_value(t, other_state.position, state.position)
	testing.expect_value(t, other_state.velocity, state.velocity)
}

@(test)
rep_prediction_rewinds_replays_and_smooths :: proc(t: ^testing.T) {
	env: Stage7_Env
	if !stage7_env_init(&env, {0, 0, 0}) do testing.fail_now(t, "stage7 env init")
	defer stage7_env_destroy(&env)

	for _ in 0 ..< 4 {
		_, ok := rep_prediction_client_push_input(&env.client, env.server_entity, Rep_Input_Sample {
			move_x = 1,
			move_z = 0,
			yaw    = 0,
		})
		testing.expect(t, ok)
	}
	before_state, before_ok := rep_prediction_client_predicted_state(&env.client, env.server_entity)
	before_visual, visual_ok := rep_prediction_client_visual_state(&env.client, env.server_entity)
	testing.expect(t, before_ok && visual_ok)
	old_x := before_visual.position.x
	testing.expectf(t, abs(old_x - before_state.position.x) < 1e-6, "before correction visual follows state")
	old_transform := ode.table__get_component_by_entity(
		&env.client_world.builtin.transform, env.client_entity,
	)
	testing.expect(t, old_transform != nil)
	testing.expectf(t, abs(old_transform.local.position.x - old_x) < 1e-6, "transform=%f", old_transform.local.position.x)

	// Authoritative state at seq 2 is offset from the predicted trajectory.
	authoritative := Rep_Move_State {
		position = {0.5, 0, 0},
		velocity = {8, 0, 0},
		yaw      = 0,
	}
	corrected, apply_ok := rep_prediction_client_apply_authoritative(
		&env.client, env.server_entity, 2, authoritative,
	)
	testing.expect(t, apply_ok)
	testing.expect(t, corrected)
	testing.expect_value(t, env.client.corrections, u64(1))

	// Rewind to seq 2 then replay unacked seq 3 and 4.
	expected_x := f32(0.5 + 2 * 8.0 / 60.0)
	state, state_ok := rep_prediction_client_predicted_state(&env.client, env.server_entity)
	testing.expect(t, state_ok)
	testing.expectf(t, abs(state.position.x - expected_x) < 1e-5, "state x=%f expected=%f", state.position.x, expected_x)
	acked, acked_ok := rep_prediction_client_acked_seq(&env.client, env.server_entity)
	testing.expect(t, acked_ok)
	testing.expect_value(t, acked, u64(2))

	// Visual transform does not snap: it starts at the pre-correction pose.
	visual, visual_ok2 := rep_prediction_client_visual_state(&env.client, env.server_entity)
	testing.expect(t, visual_ok2)
	testing.expectf(t, abs(visual.position.x - old_x) < 1e-5, "visual snapped x=%f old=%f", visual.position.x, old_x)
	testing.expectf(t, abs(old_transform.local.position.x - visual.position.x) < 1e-5, "transform snapped x=%f", old_transform.local.position.x)
	testing.expectf(t, abs(state.position.x - visual.position.x) > 0.1, "visual should lag corrected state")

	// Smooth over the configured fixed tick window.
	previous_x := visual.position.x
	total_ticks := REP_PREDICTION_DEFAULT_CONFIG.smoothing_ticks
	for tick in 1 ..= total_ticks {
		_ = rep_prediction_client_tick(&env.client, u64(tick))
		current_visual, ok := rep_prediction_client_visual_state(&env.client, env.server_entity)
		testing.expect(t, ok)
		testing.expectf(t, current_visual.position.x >= previous_x - 1e-5, "visual regressed at tick %d", tick)
		testing.expectf(t, current_visual.position.x <= expected_x + 1e-4, "visual overshot at tick %d", tick)
		if tick == total_ticks / 2 {
			testing.expectf(t, current_visual.position.x > old_x && current_visual.position.x < expected_x, "mid visual=%f", current_visual.position.x)
		}
		previous_x = current_visual.position.x
	}
	final_visual, final_ok := rep_prediction_client_visual_state(&env.client, env.server_entity)
	testing.expect(t, final_ok)
	testing.expectf(t, abs(final_visual.position.x - expected_x) < 1e-5, "final visual=%f expected=%f", final_visual.position.x, expected_x)
	testing.expectf(t, abs(old_transform.local.position.x - expected_x) < 1e-5, "final transform=%f", old_transform.local.position.x)

	// Duplicate/stale snapshots are ignored.
	corrected, apply_ok = rep_prediction_client_apply_authoritative(
		&env.client, env.server_entity, 2, authoritative,
	)
	testing.expect(t, apply_ok)
	testing.expect(t, !corrected)
	testing.expect_value(t, env.client.corrections, u64(1))
}

@(private)
Stage7_Validator :: struct {
	reject_interact: bool,
}

@(private)
stage7_validate_input :: proc(
	entity: ECS.Entity,
	input: Rep_Input_Sample,
	current: Rep_Move_State,
	candidate: Rep_Move_State,
	user_data: rawptr,
) -> bool {
	_ = entity
	_ = current
	_ = candidate
	validator := cast(^Stage7_Validator)user_data
	if validator == nil do return true
	if validator.reject_interact && .Interact in input.buttons do return false
	return true
}

@(test)
rep_dormant_interaction_prediction_and_rejection_rollback :: proc(t: ^testing.T) {
	validator := Stage7_Validator{reject_interact = true}
	server_settings := REP_PREDICTION_SERVER_DEFAULT_SETTINGS
	server_settings.validate = stage7_validate_input
	server_settings.validate_data = rawptr(&validator)

	env: Stage7_Env
	if !stage7_env_init(&env, {0, 0, 0}, server_settings) {
		testing.fail_now(t, "stage7 env init")
	}
	defer stage7_env_destroy(&env)

	interact_packet, ok := rep_prediction_client_push_input(&env.client, env.server_entity, Rep_Input_Sample {
		move_x  = 0,
		move_z  = 0,
		yaw     = 0,
		buttons = {.Interact},
	})
	testing.expect(t, ok)
	predicted, predicted_ok := rep_prediction_client_predicted_state(&env.client, env.server_entity)
	testing.expect(t, predicted_ok)
	testing.expect_value(t, predicted.interact_count, u16(1))

	queued, ingest_ok := rep_prediction_server_ingest(&env.server, Client_ID(1), &interact_packet)
	testing.expect(t, ingest_ok)
	testing.expect_value(t, queued, 1)
	applied, step_ok := rep_prediction_server_step(&env.server, 1)
	testing.expect(t, step_ok)
	testing.expect_value(t, applied, 1)
	testing.expect_value(t, env.server.rejected_inputs, u64(1))

	server_state, last_seq, server_state_ok := rep_prediction_server_state(&env.server, env.server_entity)
	testing.expect(t, server_state_ok)
	testing.expect_value(t, last_seq, u64(1))
	testing.expect_value(t, server_state.interact_count, u16(0))

	records, corrected, snapshot_ok := stage7_apply_snapshot(&env)
	testing.expect(t, snapshot_ok)
	testing.expect_value(t, records, 1)
	testing.expect_value(t, corrected, 1)
	rolled_back, rolled_back_ok := rep_prediction_client_predicted_state(&env.client, env.server_entity)
	testing.expect(t, rolled_back_ok)
	testing.expect_value(t, rolled_back.interact_count, u16(0))
	visual, visual_ok := rep_prediction_client_visual_state(&env.client, env.server_entity)
	testing.expect(t, visual_ok)
	testing.expect_value(t, visual.interact_count, u16(0))

	// An accepted interaction predicts and reconciles without a correction.
	validator.reject_interact = false
	accepted_packet, accepted_ok := rep_prediction_client_push_input(&env.client, env.server_entity, Rep_Input_Sample {
		buttons = {.Interact},
	})
	testing.expect(t, accepted_ok)
	queued, ingest_ok = rep_prediction_server_ingest(&env.server, Client_ID(1), &accepted_packet)
	testing.expect(t, ingest_ok)
	testing.expect_value(t, queued, 1)
	applied, step_ok = rep_prediction_server_step(&env.server, 2)
	testing.expect(t, step_ok)
	testing.expect_value(t, applied, 1)
	server_state, last_seq, server_state_ok = rep_prediction_server_state(&env.server, env.server_entity)
	testing.expect(t, server_state_ok)
	testing.expect_value(t, last_seq, u64(2))
	testing.expect_value(t, server_state.interact_count, u16(1))
	_, corrected, snapshot_ok = stage7_apply_snapshot(&env)
	testing.expect(t, snapshot_ok)
	testing.expect_value(t, corrected, 0)
	accepted_state, accepted_state_ok := rep_prediction_client_predicted_state(&env.client, env.server_entity)
	testing.expect(t, accepted_state_ok)
	testing.expect_value(t, accepted_state.interact_count, u16(1))
	testing.expect_value(t, env.client.corrections, u64(1))
}

@(test)
rep_prediction_aborts_on_chunk_release_and_epoch_change :: proc(t: ^testing.T) {
	world_settings := ECS.WORLD_DEFAULT_SETTINGS
	world_settings.entities_capacity = 64
	world_settings.builtin_capacity = 64
	world := ECS.world_create(world_settings)
	if world == nil do testing.fail_now(t, "world create")
	defer ECS.world_destroy(world)

	state: Rep_Client_State
	if !rep_client_state_init(&state, world) do testing.fail_now(t, "state init")
	defer rep_client_state_destroy(&state)
	codecs: Rep_Codec_Registry
	if !rep_codec_registry_init(&codecs) do testing.fail_now(t, "codec init")
	defer rep_codec_registry_destroy(&codecs)
	chunk_client: Rep_Chunk_Client
	if !rep_chunk_client_init(&chunk_client, &state, &codecs) do testing.fail_now(t, "chunk client init")
	defer rep_chunk_client_destroy(&chunk_client)
	prediction: Rep_Prediction_Client
	if !rep_prediction_client_init(&prediction, world) do testing.fail_now(t, "prediction init")
	defer rep_prediction_client_destroy(&prediction)
	testing.expect(t, rep_chunk_client_set_prediction(&chunk_client, &prediction))

	entity := ECS.world_create_entity(world)
	if entity == ECS.ENTITY_INVALID do testing.fail_now(t, "entity 1")
	transform, transform_err := ode.add_component(&world.builtin.transform, entity)
	if transform_err != nil do testing.fail_now(t, "transform 1")
	transform.local = ECS.Transform_Local {
		position = {1, 2, 3},
		rotation = stage7_identity(),
		scale    = {1, 1, 1},
	}
	server_entity := ECS.Entity{ix = 100, gen = 1}
	chunk := ECS.Chunk_ID(42)
	granted := Chunk_Server_Message {
		kind  = .Granted,
		chunk = chunk,
		epoch = ECS.Chunk_Epoch(7),
	}
	testing.expect_value(t, rep_chunk_client_apply_message(&chunk_client, &granted), Chunk_Client_Error.None)
	list1 := make([dynamic]ECS.Entity, 0, 1)
	append(&list1, entity)
	state.chunk_entities[chunk] = list1
	testing.expect(t, rep_prediction_client_track_entity(&prediction, server_entity, entity))
	testing.expect(t, rep_prediction_client_is_tracking(&prediction, server_entity))

	destroyed, release_ok := rep_chunk_client_release(&chunk_client, chunk)
	testing.expect(t, release_ok)
	testing.expect_value(t, destroyed, 1)
	testing.expect(t, !rep_prediction_client_is_tracking(&prediction, server_entity))
	_, push_ok := rep_prediction_client_push_input(&prediction, server_entity, Rep_Input_Sample{move_x = 1})
	testing.expect(t, !push_ok)

	// Epoch change aborts prediction for the chunk's entities without destroying them.
	entity2 := ECS.world_create_entity(world)
	if entity2 == ECS.ENTITY_INVALID do testing.fail_now(t, "entity 2")
	transform2, transform2_err := ode.add_component(&world.builtin.transform, entity2)
	if transform2_err != nil do testing.fail_now(t, "transform 2")
	transform2.local = ECS.Transform_Local {
		position = {5, 0, 0},
		rotation = stage7_identity(),
		scale    = {1, 1, 1},
	}
	server_entity2 := ECS.Entity{ix = 101, gen = 1}
	chunk2 := ECS.Chunk_ID(43)
	granted2 := Chunk_Server_Message {
		kind  = .Granted,
		chunk = chunk2,
		epoch = ECS.Chunk_Epoch(3),
	}
	testing.expect_value(t, rep_chunk_client_apply_message(&chunk_client, &granted2), Chunk_Client_Error.None)
	list2 := make([dynamic]ECS.Entity, 0, 1)
	append(&list2, entity2)
	state.chunk_entities[chunk2] = list2
	testing.expect(t, rep_prediction_client_track_entity(&prediction, server_entity2, entity2))
	epoch_changed := Chunk_Server_Message {
		kind  = .EpochChanged,
		chunk = chunk2,
		epoch = ECS.Chunk_Epoch(4),
	}
	testing.expect_value(t, rep_chunk_client_apply_message(&chunk_client, &epoch_changed), Chunk_Client_Error.None)
	testing.expect(t, !rep_prediction_client_is_tracking(&prediction, server_entity2))
	testing.expect(t, ECS.world_entity_is_alive(world, entity2))
	testing.expect_value(t, transform2.local.position, mth.Vec3{5, 0, 0})
	_, push_ok = rep_prediction_client_push_input(&prediction, server_entity2, Rep_Input_Sample{move_x = 1})
	testing.expect(t, !push_ok)
}

@(private)
Stage7_Lag_Probe :: struct {
	target:         ECS.Entity,
	expected_x:     f32,
	shooter:        ECS.Entity,
	saw_shooter:    bool,
	tested_entities: [dynamic]ECS.Entity,
}

@(private)
stage7_lag_trace :: proc(entity: ECS.Entity, transform: ECS.Transform_Local, user_data: rawptr) -> bool {
	probe := cast(^Stage7_Lag_Probe)user_data
	if probe == nil do return false
	append(&probe.tested_entities, entity)
	if entity == probe.shooter do probe.saw_shooter = true
	if entity != probe.target do return false
	return abs(transform.position.x - probe.expected_x) < 1e-4
}

@(private)
stage7_set_x :: proc(world: ^ECS.World, entity: ECS.Entity, x: f32) {
	transform := ode.table__get_component_by_entity(&world.builtin.transform, entity)
	if transform == nil do return
	transform.local.position.x = x
	transform.dirty = true
}

@(private)
stage7_create_x_entity :: proc(world: ^ECS.World, x: f32) -> ECS.Entity {
	entity := ECS.world_create_entity(world)
	if entity == ECS.ENTITY_INVALID do return entity
	transform, err := ode.add_component(&world.builtin.transform, entity)
	if err != nil do return ECS.ENTITY_INVALID
	transform.local = ECS.Transform_Local {
		position = {x, 0, 0},
		rotation = stage7_identity(),
		scale    = {1, 1, 1},
	}
	return entity
}

@(test)
rep_lag_compensation_rewinds_interpolates_and_restores :: proc(t: ^testing.T) {
	world_settings := ECS.WORLD_DEFAULT_SETTINGS
	world_settings.entities_capacity = 64
	world_settings.builtin_capacity = 64
	world := ECS.world_create(world_settings)
	if world == nil do testing.fail_now(t, "world create")
	defer ECS.world_destroy(world)

	mover := stage7_create_x_entity(world, 0)
	other := stage7_create_x_entity(world, 5)
	shooter := stage7_create_x_entity(world, 7)
	if mover == ECS.ENTITY_INVALID || other == ECS.ENTITY_INVALID || shooter == ECS.ENTITY_INVALID {
		testing.fail_now(t, "entities")
	}

	lag: Rep_Lag_Compensation
	lag_settings := REP_LAG_COMPENSATION_DEFAULT_SETTINGS
	lag_settings.history_ticks = 4
	if !rep_lag_compensation_init(&lag, world, lag_settings) do testing.fail_now(t, "lag init")
	defer rep_lag_compensation_destroy(&lag)

	testing.expect(t, rep_lag_compensation_record(&lag, 10))
	testing.expect(t, !rep_lag_compensation_record(&lag, 10))
	stage7_set_x(world, mover, 10)
	stage7_set_x(world, shooter, 8)
	testing.expect(t, rep_lag_compensation_record(&lag, 11))
	stage7_set_x(world, mover, 20)
	stage7_set_x(world, shooter, 9)
	testing.expect(t, rep_lag_compensation_record(&lag, 12))
	stage7_set_x(world, mover, 30)
	stage7_set_x(world, shooter, 10)
	testing.expect(t, rep_lag_compensation_record(&lag, 13))

	oldest, oldest_ok := rep_lag_compensation_oldest_tick(&lag)
	latest, latest_ok := rep_lag_compensation_latest_tick(&lag)
	testing.expect(t, oldest_ok && latest_ok)
	testing.expect_value(t, oldest, u64(10))
	testing.expect_value(t, latest, u64(13))

	probe := Stage7_Lag_Probe {
		target     = mover,
		expected_x = -999,
		shooter    = shooter,
	}
	defer delete(probe.tested_entities)
	// A non-matching trace walks every rewound entity except the excluded one.
	all_result, trace_err := rep_lag_compensation_trace(&lag, 11.25, shooter, stage7_lag_trace, &probe)
	testing.expect_value(t, trace_err, Rep_Lag_Error.None)
	testing.expect_value(t, all_result.hit, ECS.ENTITY_INVALID)
	testing.expect_value(t, all_result.tested, 2)
	testing.expect(t, !probe.saw_shooter, "excluded entity is not rewound/traced")
	clear(&probe.tested_entities)
	probe.expected_x = 12.5 // interpolated between tick 11 (10) and tick 12 (20) at 11.25
	result: Rep_Lag_Trace_Result
	result, trace_err = rep_lag_compensation_trace(&lag, 11.25, shooter, stage7_lag_trace, &probe)
	testing.expect_value(t, trace_err, Rep_Lag_Error.None)
	testing.expect_value(t, result.hit, mover)
	testing.expectf(t, abs(result.hit_transform.position.x - 12.5) < 1e-4, "hit x=%f", result.hit_transform.position.x)
	testing.expect(t, !probe.saw_shooter, "excluded entity is not rewound/traced")

	mover_transform := ode.table__get_component_by_entity(&world.builtin.transform, mover)
	other_transform := ode.table__get_component_by_entity(&world.builtin.transform, other)
	shooter_transform := ode.table__get_component_by_entity(&world.builtin.transform, shooter)
	testing.expect_value(t, mover_transform.local.position.x, f32(30))
	testing.expect_value(t, other_transform.local.position.x, f32(5))
	testing.expect_value(t, shooter_transform.local.position.x, f32(10))

	// Out-of-range and invalid target times are rejected.
	_, trace_err = rep_lag_compensation_trace(&lag, 9.5, shooter, stage7_lag_trace, &probe)
	testing.expect_value(t, trace_err, Rep_Lag_Error.Out_Of_Range)
	_, trace_err = rep_lag_compensation_trace(&lag, 13.5, shooter, stage7_lag_trace, &probe)
	testing.expect_value(t, trace_err, Rep_Lag_Error.Out_Of_Range)
	_, trace_err = rep_lag_compensation_trace(&lag, 11, shooter, nil, &probe)
	testing.expect_value(t, trace_err, Rep_Lag_Error.Bad_Input)

	// History cap recycles the oldest snapshot.
	stage7_set_x(world, mover, 40)
	testing.expect(t, rep_lag_compensation_record(&lag, 14))
	oldest, oldest_ok = rep_lag_compensation_oldest_tick(&lag)
	testing.expect(t, oldest_ok)
	testing.expect_value(t, oldest, u64(11))
	_, trace_err = rep_lag_compensation_trace(&lag, 10.5, shooter, stage7_lag_trace, &probe)
	testing.expect_value(t, trace_err, Rep_Lag_Error.Out_Of_Range)
	testing.expect_value(t, mover_transform.local.position.x, f32(40))

	empty: Rep_Lag_Compensation
	if !rep_lag_compensation_init(&empty, world) do testing.fail_now(t, "empty lag init")
	defer rep_lag_compensation_destroy(&empty)
	_, trace_err = rep_lag_compensation_trace(&empty, 1, shooter, stage7_lag_trace, &probe)
	testing.expect_value(t, trace_err, Rep_Lag_Error.No_History)
	testing.expectf(t, abs(rep_lag_interpolation_tick(100, 2, 4) - 94) < 1e-4, "interp tick")
}

@(test)
net_session_input_packet_and_prediction_snapshot_round_trip :: proc(t: ^testing.T) {
	env: Net_Session_Env
	if !net_session_env_init(&env, step_rep_server = true) do testing.fail_now(t, "net env init")
	defer net_session_env_destroy(&env)

	entity := ECS.world_create_entity(env.stage.server_world)
	if entity == ECS.ENTITY_INVALID do testing.fail_now(t, "server entity")
	server_transform, server_err := ode.add_component(
		&env.stage.server_world.builtin.transform, entity,
	)
	if server_err != nil do testing.fail_now(t, "server transform")
	server_transform.local = ECS.Transform_Local {
		position = {0, 0, 0},
		rotation = stage7_identity(),
		scale    = {1, 1, 1},
	}
	ECS.world_revision_clear_dirty(env.stage.server_world)

	client_id, connected := net_session_connect(&env)
	if !connected do testing.fail_now(t, "connect")

	prediction_server: Rep_Prediction_Server
	if !rep_prediction_server_init(&prediction_server, env.stage.server_world) {
		testing.fail_now(t, "prediction server init")
	}
	defer rep_prediction_server_destroy(&prediction_server)
	if !rep_prediction_server_track_entity(&prediction_server, entity, client_id) {
		testing.fail_now(t, "track server entity")
	}
	testing.expect(t, rep_server_attach_prediction(&env.rep_server, &prediction_server))

	local_entity := ECS.world_create_entity(env.stage.client_world)
	if local_entity == ECS.ENTITY_INVALID do testing.fail_now(t, "client entity")
	client_transform, client_err := ode.add_component(
		&env.stage.client_world.builtin.transform, local_entity,
	)
	if client_err != nil do testing.fail_now(t, "client transform")
	client_transform.local = server_transform.local

	prediction_client: Rep_Prediction_Client
	if !rep_prediction_client_init(&prediction_client, env.stage.client_world) {
		testing.fail_now(t, "prediction client init")
	}
	defer rep_prediction_client_destroy(&prediction_client)
	if !rep_prediction_client_track_entity(&prediction_client, entity, local_entity) {
		testing.fail_now(t, "track client entity")
	}
	testing.expect(t, rep_net_client_set_prediction(&env.client_session, &prediction_client))

	input_packet, pushed := rep_prediction_client_push_input(
		&prediction_client, entity, Rep_Input_Sample{move_x = 1, move_z = 0, yaw = 0},
	)
	if !pushed do testing.fail_now(t, "push input")
	testing.expect(t, rep_net_client_send_input(&env.client_session, &input_packet))
	net_session_pump(&env, 12)

	server_state, last_seq, server_state_ok := rep_prediction_server_state(&prediction_server, entity)
	testing.expect(t, server_state_ok)
	testing.expect(t, last_seq >= 1)
	testing.expectf(t, server_state.position.x > 0.1, "server x=%f", server_state.position.x)
	acked, acked_ok := rep_prediction_client_acked_seq(&prediction_client, entity)
	testing.expect(t, acked_ok)
	testing.expect(t, acked >= 1)
	predicted, predicted_ok := rep_prediction_client_predicted_state(&prediction_client, entity)
	testing.expect(t, predicted_ok)
	testing.expectf(
		t, abs(predicted.position.x - server_state.position.x) < REP_PREDICTION_DEFAULT_CONFIG.correction_threshold,
		"client=%f server=%f", predicted.position.x, server_state.position.x,
	)
	testing.expect_value(t, env.client_session.rep_errors, u32(0))
}
