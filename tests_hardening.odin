// Stage 9 hardening: deterministic replay/digests, malformed packet and brush
// arg fuzzing, and soak coverage across loss, latency, migration/reconnect,
// compaction, restart/persistence and prediction rollback.

package BF_REP

import "base:runtime"
import "core:math"
import "core:mem"
import "core:testing"
import ECS "../BF_ECS"
import enet "../BF_ENet"
import ode "../BF_ECS/ode_ecs/src"

@(private)
hardening_rng_next :: proc(state: ^u64) -> u64 {
	x := state^
	x ~= x << 13
	x ~= x >> 7
	x ~= x << 17
	state^ = x
	return x
}

@(private)
hardening_rng_f32 :: proc(state: ^u64) -> f32 {
	return transmute(f32)u32(hardening_rng_next(state) >> 32)
}

// ============================================================================
// Replay / determinism harness
// ============================================================================

@(private)
Hardening_Replay_Context :: struct {
	pred:    ^Stage7_Env,
	terrain: ^Deform_Test_Env,
}

@(private)
Hardening_Replay_Env :: struct {
	pred:           Stage7_Env,
	terrain:        Deform_Test_Env,
	ctx:            Hardening_Replay_Context,
	pred_ready:     bool,
	terrain_ready:  bool,
}

@(private)
hardening_replay_env_init :: proc(env: ^Hardening_Replay_Env) -> bool {
	env^ = {}
	if !stage7_env_init(&env.pred, {0, 0, 0}) do return false
	env.pred_ready = true
	if !deform_test_env_init(&env.terrain) {
		stage7_env_destroy(&env.pred)
		env.pred_ready = false
		return false
	}
	env.terrain_ready = true
	region: u32 = 11
	page := Terrain_Page_Key{region = region, page_x = 0, page_z = 0}
	chunk := deform_test_chunk(0)
	if !deform_test_register_chunk(&env.terrain, chunk) ||
	   !deform_test_bind_page(&env.terrain, page, chunk) {
		deform_test_env_destroy(&env.terrain)
		stage7_env_destroy(&env.pred)
		env^ = {}
		return false
	}
	env.ctx = Hardening_Replay_Context{pred = &env.pred, terrain = &env.terrain}
	return true
}

@(private)
hardening_replay_env_destroy :: proc(env: ^Hardening_Replay_Env) {
	if env == nil do return
	if env.terrain_ready do deform_test_env_destroy(&env.terrain)
	if env.pred_ready do stage7_env_destroy(&env.pred)
	env^ = {}
}

@(private)
hardening_replay_tick :: proc(tick: u64, user_data: rawptr) -> bool {
	ctx := cast(^Hardening_Replay_Context)user_data
	if ctx == nil do return false
	_, ok := rep_prediction_server_step(&ctx.pred.server, tick)
	if !ok do return false
	if ctx.terrain != nil && ctx.terrain.terrain_attached {
		_, terrain_ok := rep_terrain_server_update(&ctx.terrain.server_terrain, tick)
		if !terrain_ok do return false
		rep_chunk_server_clear_outbox(&ctx.terrain.server)
	}
	return true
}

@(private)
hardening_replay_input :: proc(
	client: Client_ID,
	packet: ^Rep_Input_Packet,
	user_data: rawptr,
) -> bool {
	ctx := cast(^Hardening_Replay_Context)user_data
	if ctx == nil || packet == nil do return false
	_, ok := rep_prediction_server_ingest(&ctx.pred.server, client, packet)
	return ok
}

@(private)
hardening_replay_terrain :: proc(command: Terrain_Brush_Command, user_data: rawptr) -> bool {
	ctx := cast(^Hardening_Replay_Context)user_data
	if ctx == nil || ctx.terrain == nil do return false
	result := rep_terrain_server_apply_command(&ctx.terrain.server_terrain, command)
	return result.accepted
}

@(private)
hardening_replay_handlers :: proc(env: ^Hardening_Replay_Env) -> Rep_Replay_Handlers {
	return Rep_Replay_Handlers{
		tick      = hardening_replay_tick,
		input     = hardening_replay_input,
		terrain   = hardening_replay_terrain,
		user_data = rawptr(&env.ctx),
	}
}

@(private)
hardening_replay_digest :: proc(env: ^Hardening_Replay_Env) -> (Rep_State_Digest, bool) {
	digest := rep_state_digest_init()
	if !rep_state_digest_prediction_server(&digest, &env.pred.server) do return digest, false
	if !rep_state_digest_terrain_server(&digest, &env.terrain.server_terrain) do return digest, false
	return digest, true
}

@(test)
rep_replay_records_replays_and_digest_is_deterministic :: proc(t: ^testing.T) {
	env_a: Hardening_Replay_Env
	if !hardening_replay_env_init(&env_a) do testing.fail_now(t, "replay env init")
	defer hardening_replay_env_destroy(&env_a)

	replay: Rep_Replay
	if !rep_replay_init(&replay) do testing.fail_now(t, "replay init")
	defer rep_replay_destroy(&replay)

	region: u32 = 11
	for tick in u64(1) ..= u64(60) {
		sample := Rep_Input_Sample {
			move_x = f32(i32(tick % 3) - 1) * 0.5,
			move_z = f32(i32((tick / 2) % 3) - 1) * 0.5,
			yaw    = f32(tick) * 0.1,
		}
		if tick % 11 == 0 do sample.buttons = {.Interact}
		command := rep_input_quantize(sample)
		command.seq = tick
		packet := Rep_Input_Packet{
			entity = env_a.pred.server_entity,
			count  = 1,
		}
		packet.commands[0] = command
		testing.expect(t, rep_replay_record_input(&replay, tick, Client_ID(1), &packet))

		if tick % 6 == 0 {
			tool := Terrain_Brush_Tool(u8((u32(tick) / 6) % (u32(Terrain_Brush_Tool.Squash) + 1)))
			brush := Terrain_Brush_Command {
				tool      = tool,
				center_x  = deform_test_center(28 + f32((tick / 6) % 9)),
				center_z  = deform_test_center(30 + f32((tick / 12) % 7)),
				radius    = 8,
				strength  = 1.5,
				falloff   = 0.5,
				region    = region,
				noise_amplitude = 0.25,
				noise_frequency = 0.5,
				noise_octaves   = 2,
			}
			testing.expect(t, rep_replay_record_terrain(&replay, tick, brush))
		}
		testing.expect(t, rep_replay_record_tick(&replay, tick))
	}
	testing.expect_value(t, rep_replay_event_count(&replay), 60 * 2 + 10)

	testing.expect(t, rep_replay_play(&replay, hardening_replay_handlers(&env_a)))
	digest_a, digest_a_ok := hardening_replay_digest(&env_a)
	testing.expect(t, digest_a_ok)

	encoded: [dynamic]u8
	defer delete(encoded)
	testing.expect(t, rep_replay_encode(&replay, &encoded))
	testing.expect(t, len(encoded) > 5)

	decoded: Rep_Replay
	if !rep_replay_decode(encoded[:], &decoded) do testing.fail_now(t, "replay decode")
	defer rep_replay_destroy(&decoded)
	testing.expect_value(t, rep_replay_event_count(&decoded), rep_replay_event_count(&replay))

	reencoded: [dynamic]u8
	defer delete(reencoded)
	testing.expect(t, rep_replay_encode(&decoded, &reencoded))
	testing.expect_value(t, len(reencoded), len(encoded))
	if len(reencoded) == len(encoded) {
		testing.expect(t, mem.compare(encoded[:], reencoded[:]) == 0)
	}

	// A fresh environment playing the decoded replay reaches bit-identical state.
	env_b: Hardening_Replay_Env
	if !hardening_replay_env_init(&env_b) do testing.fail_now(t, "replay env b init")
	defer hardening_replay_env_destroy(&env_b)
	testing.expect(t, rep_replay_play(&decoded, hardening_replay_handlers(&env_b)))
	digest_b, digest_b_ok := hardening_replay_digest(&env_b)
	testing.expect(t, digest_b_ok)
	testing.expect_value(t, digest_b.hash, digest_a.hash)

	// Malformed replay streams are rejected.
	bad_version := make([]u8, len(encoded))
	defer delete(bad_version)
	copy(bad_version, encoded[:])
	bad_version[0] = 0
	bad_replay: Rep_Replay
	testing.expect(t, !rep_replay_decode(bad_version, &bad_replay))
	testing.expect(t, !rep_replay_decode(encoded[:len(encoded) - 1], &bad_replay))
	trailing := make([]u8, len(encoded) + 1)
	defer delete(trailing)
	copy(trailing[:len(encoded)], encoded[:])
	testing.expect(t, !rep_replay_decode(trailing, &bad_replay))

	// Recording rejects non-monotonic ticks and invalid brush args.
	other: Rep_Replay
	if !rep_replay_init(&other) do testing.fail_now(t, "replay other init")
	defer rep_replay_destroy(&other)
	testing.expect(t, rep_replay_record_tick(&other, 10))
	testing.expect(t, !rep_replay_record_tick(&other, 9))
	nan_brush := Terrain_Brush_Command {
		tool     = .Raise,
		radius   = transmute(f32)u32(0x7FC00000),
		strength = 1,
		region   = 1,
	}
	testing.expect(t, !rep_replay_record_terrain(&other, 11, nan_brush))
}

@(test)
rep_world_state_digest_tracks_replicated_changes :: proc(t: ^testing.T) {
	env: Stage6_Env
	if !stage6_env_init(&env) do testing.fail_now(t, "stage6 env init")
	defer stage6_env_destroy(&env)

	chunk := stage6_chunk(0)
	testing.expect(t, stage6_register_chunk(&env, chunk))
	entity := stage6_add_entity(&env, chunk, {10, 2, -4}, 73.4, 3)
	if entity == ECS.ENTITY_INVALID do testing.fail_now(t, "entity")
	ECS.world_revision_clear_dirty(env.server_world)

	first := rep_state_digest_init()
	testing.expect(t, rep_state_digest_world(&first, env.server_world, &env.rep_table, &env.server_codecs))
	repeat := rep_state_digest_init()
	testing.expect(t, rep_state_digest_world(&repeat, env.server_world, &env.rep_table, &env.server_codecs))
	testing.expect_value(t, repeat.hash, first.hash)

	health := ode.table__get_component_by_entity(&env.health_server, entity)
	if health == nil do testing.fail_now(t, "health")
	health.value = 88
	ECS.world_revision_touch(env.server_world, entity, env.health_id)
	changed := rep_state_digest_init()
	testing.expect(t, rep_state_digest_world(&changed, env.server_world, &env.rep_table, &env.server_codecs))
	testing.expect(t, changed.hash != first.hash)
}

// ============================================================================
// Malformed packet / brush arg fuzzing
// ============================================================================

@(private)
hardening_fuzz_decode_all :: proc(data: []u8, alloc: runtime.Allocator) {
	request: Chunk_Request
	if rep_wire_decode_chunk_request(data, &request, alloc) {
		rep_wire_free_chunk_request(&request, alloc)
	}
	_, _, _ = rep_wire_decode_chunk_ack(data)
	_, _ = rep_wire_decode_interest(data)
	message: Chunk_Server_Message
	if rep_wire_decode_chunk_message(data, &message, alloc) {
		rep_wire_free_chunk_message(&message, alloc)
	}
	input: Rep_Input_Packet
	if rep_wire_decode_input_packet(data, &input) {
		_ = rep_input_packet_valid(&input)
	}
	packet: Rep_Packet
	if rep_wire_decode_rep_packet(data, &packet, alloc) {
		rep_packet_destroy(&packet)
	}
	offset := 0
	for offset < len(data) {
		record, ok := rep_chunk_decode_record(data, &offset)
		if !ok do break
		_ = record
	}
	commands: [dynamic]Terrain_Brush_Command
	defer delete(commands)
	_ = rep_terrain_decode_commands(data, &commands)
	page: Terrain_Deform_Page
	samples: [dynamic]i16
	defer delete(samples)
	if rep_terrain_decode_checkpoint(data, &page, &samples) {
		_ = page.width > 0 && page.height > 0
		_ = !math.is_nan(page.offset) && !math.is_nan(page.scale)
	}
	replay: Rep_Replay
	if rep_replay_decode(data, &replay, alloc) {
		rep_replay_destroy(&replay)
	}
}

@(private)
hardening_fuzz_mutations :: proc(payload: []u8, alloc: runtime.Allocator) {
	if len(payload) == 0 do return
	for cut in 0 ..= len(payload) {
		hardening_fuzz_decode_all(payload[:cut], alloc)
	}
	mutated: [dynamic]u8
	defer delete(mutated)
	resize(&mutated, len(payload))
	for i in 0 ..< len(payload) {
		copy(mutated[:], payload)
		mutated[i] ~= 0x5A
		hardening_fuzz_decode_all(mutated[:], alloc)
	}
	copy(mutated[:], payload)
	append(&mutated, 0)
	hardening_fuzz_decode_all(mutated[:], alloc)
}

@(test)
rep_fuzz_malformed_packets_and_replays :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	alloc := mem.tracking_allocator(&track)
	defer mem.tracking_allocator_destroy(&track)

	rng := u64(0x9E3779B97F4A7C15)
	data: [dynamic]u8
	defer delete(data)
	for _ in 0 ..< 256 {
		length := int(hardening_rng_next(&rng) % 512)
		clear(&data)
		resize(&data, length)
		for i in 0 ..< length do data[i] = u8(hardening_rng_next(&rng))
		hardening_fuzz_decode_all(data[:], alloc)
	}

	payload: [dynamic]u8
	defer delete(payload)

	request_obj := Chunk_Request{
		chunks = []ECS.Chunk_ID{ECS.Chunk_ID(7)},
		seq    = 1,
	}
	testing.expect(t, rep_wire_encode_chunk_request(&request_obj, &payload))
	hardening_fuzz_mutations(payload[:], alloc)

	testing.expect(t, rep_wire_encode_chunk_ack(ECS.Chunk_ID(7), 99, &payload))
	hardening_fuzz_mutations(payload[:], alloc)

	testing.expect(t, rep_wire_encode_interest({1, 2, 3}, 64, &payload))
	hardening_fuzz_mutations(payload[:], alloc)

	small_bytes := []u8{1, 2, 3, 4}
	message := Chunk_Server_Message{
		kind         = .SnapshotPage,
		chunk        = ECS.Chunk_ID(7),
		epoch        = ECS.Chunk_Epoch(5),
		page         = 1,
		pages        = 2,
		entity_count = 1,
		record_count = 1,
		byte_size    = u32(len(small_bytes)),
		bytes        = small_bytes,
	}
	testing.expect(t, rep_wire_encode_chunk_message(&message, &payload))
	hardening_fuzz_mutations(payload[:], alloc)

	input := Rep_Input_Packet{entity = ECS.Entity{ix = 2, gen = 1}, count = 1}
	input.commands[0] = Rep_Input_Command{
		seq     = 3,
		move_x  = rep_input_quantize_axis(0.5),
		move_z  = rep_input_quantize_axis(-0.25),
		yaw     = rep_input_quantize_yaw(1.25),
		buttons = 1,
	}
	testing.expect(t, rep_wire_encode_input_packet(&input, &payload))
	hardening_fuzz_mutations(payload[:], alloc)

	rep_packet: Rep_Packet
	testing.expect(t, rep_packet_init(&rep_packet))
	append(&rep_packet.bytes, 7, 8)
	append(&rep_packet.records, Rep_Record{
		entity    = ECS.Entity{ix = 1, gen = 2},
		component = ECS.Component_ID(3),
		revision  = ECS.Component_Revision(4),
		offset    = 0,
		length    = 2,
	})
	append(&rep_packet.prediction_records, Rep_Prediction_Record{
		entity         = ECS.Entity{ix = 1, gen = 2},
		last_input_seq = 5,
	})
	testing.expect(t, rep_wire_encode_rep_packet(&rep_packet, &payload))
	hardening_fuzz_mutations(payload[:], alloc)
	rep_packet_destroy(&rep_packet)

	brush := Terrain_Brush_Command{
		tool     = .Raise,
		center_x = 32,
		center_z = 32,
		radius   = 8,
		strength = 1.5,
		falloff  = 0.5,
		sequence = 1,
		region   = 3,
	}
	commands := [1]Terrain_Brush_Command{brush}
	testing.expect(t, rep_terrain_encode_commands(commands[:], &payload))
	hardening_fuzz_mutations(payload[:], alloc)

	samples := []i16{-100, 0, 100, 200}
	page := Terrain_Deform_Page{
		key      = Terrain_Page_Key{region = 3, page_x = 1, page_z = 2},
		width    = 2,
		height   = 2,
		offset   = 0.5,
		scale    = 0.01,
		sequence = 9,
		samples  = samples,
	}
	testing.expect(t, rep_terrain_encode_checkpoint(&page, &payload))
	hardening_fuzz_mutations(payload[:], alloc)

	replay: Rep_Replay
	if !rep_replay_init(&replay) do testing.fail_now(t, "replay init")
	defer rep_replay_destroy(&replay)
	testing.expect(t, rep_replay_record_input(&replay, 1, Client_ID(1), &input))
	testing.expect(t, rep_replay_record_terrain(&replay, 1, brush))
	testing.expect(t, rep_replay_record_tick(&replay, 1))
	testing.expect(t, rep_replay_encode(&replay, &payload))
	hardening_fuzz_mutations(payload[:], alloc)

	testing.expect_value(t, track.current_memory_allocated, i64(0))
}

@(private)
hardening_command_with_field :: proc(
	command: Terrain_Brush_Command,
	field_index: int,
	value: f32,
) -> Terrain_Brush_Command {
	result := command
	switch field_index {
	case 0: result.radius = value
	case 1: result.strength = value
	case 2: result.falloff = value
	case 3: result.noise_amplitude = value
	case 4: result.noise_frequency = value
	case 5: result.rim_offset = value
	case 6: result.rim_width = value
	case 7: result.rim_gain = value
	case 8: result.max_depth = value
	}
	return result
}

@(test)
rep_fuzz_brush_args_and_checkpoints_are_bounded :: proc(t: ^testing.T) {
	base := deform_test_command(.Raise, 32, 32, 8, 2, 1, 1, 1)
	testing.expect(t, rep_terrain_command_valid(base))

	bad := base
	bad.tool = Terrain_Brush_Tool(99)
	testing.expect(t, !rep_terrain_command_valid(bad))
	bad = base
	bad.noise_octaves = TERRAIN_BRUSH_MAX_NOISE_OCTAVES + 1
	testing.expect(t, !rep_terrain_command_valid(bad))
	bad = base
	bad.radius = 0
	testing.expect(t, !rep_terrain_command_valid(bad))
	bad = base
	bad.strength = -1
	testing.expect(t, !rep_terrain_command_valid(bad))

	bad_floats := [5]f32{
		transmute(f32)u32(0x7FC00000),
		transmute(f32)u32(0x7F800000),
		transmute(f32)u32(0xFF800000),
		TERRAIN_BRUSH_RADIUS_MAX * 2,
		-TERRAIN_BRUSH_RADIUS_MAX * 2,
	}
	for field in 0 ..< 9 {
		for value in bad_floats {
			command := hardening_command_with_field(base, field, value)
			if field == 0 && value > 0 && value <= TERRAIN_BRUSH_RADIUS_MAX do continue
			if field == 1 && value > 0 && value <= TERRAIN_BRUSH_STRENGTH_MAX do continue
			testing.expectf(
				t, !rep_terrain_command_valid(command),
				"field %d value %f should be rejected", field, value,
			)
		}
	}

	rng := u64(0x123456789ABCDEF)
	payload: [dynamic]u8
	defer delete(payload)
	decoded: [dynamic]Terrain_Brush_Command
	defer delete(decoded)
	for _ in 0 ..< 1024 {
		command := Terrain_Brush_Command {
			tool            = Terrain_Brush_Tool(u8(hardening_rng_next(&rng))),
			center_x        = i32(hardening_rng_next(&rng)),
			center_z        = i32(hardening_rng_next(&rng)),
			radius          = hardening_rng_f32(&rng),
			strength        = hardening_rng_f32(&rng),
			falloff         = hardening_rng_f32(&rng),
			sequence        = hardening_rng_next(&rng),
			region          = u32(hardening_rng_next(&rng)),
			seed            = u32(hardening_rng_next(&rng)),
			profile_id      = u32(hardening_rng_next(&rng)),
			noise_amplitude = hardening_rng_f32(&rng),
			noise_frequency = hardening_rng_f32(&rng),
			noise_octaves   = u32(hardening_rng_next(&rng)),
			rim_offset      = hardening_rng_f32(&rng),
			rim_width       = hardening_rng_f32(&rng),
			rim_gain        = hardening_rng_f32(&rng),
			max_depth       = hardening_rng_f32(&rng),
		}
		valid := rep_terrain_command_valid(command)
		arr := [1]Terrain_Brush_Command{command}
		if rep_terrain_encode_commands(arr[:], &payload) {
			testing.expect(t, rep_terrain_decode_commands(payload[:], &decoded))
			testing.expect_value(t, len(decoded), 1)
			if len(decoded) == 1 {
				testing.expect(t, rep_terrain_command_valid(decoded[0]))
				if valid {
					testing.expect_value(t, decoded[0], rep_terrain_command_quantize(command))
				}
			}
		} else {
			testing.expect(t, !valid)
		}
	}

	samples := []i16{1, 2, 3, 4}
	page := Terrain_Deform_Page{
		key      = Terrain_Page_Key{region = 1, page_x = 0, page_z = 0},
		width    = 2,
		height   = 2,
		offset   = 0.25,
		scale    = 0.001,
		sequence = 1,
		samples  = samples,
	}
	checkpoint: [dynamic]u8
	defer delete(checkpoint)
	decoded_page: Terrain_Deform_Page
	decoded_samples: [dynamic]i16
	defer delete(decoded_samples)

	bad_page := page
	bad_page.offset = transmute(f32)u32(0x7FC00000)
	testing.expect(t, !rep_terrain_encode_checkpoint(&bad_page, &checkpoint))
	bad_page = page
	bad_page.scale = -1
	testing.expect(t, !rep_terrain_encode_checkpoint(&bad_page, &checkpoint))
	bad_page = page
	bad_page.scale = transmute(f32)u32(0x7F800000)
	testing.expect(t, !rep_terrain_encode_checkpoint(&bad_page, &checkpoint))
	bad_page = page
	bad_page.width = 0
	testing.expect(t, !rep_terrain_encode_checkpoint(&bad_page, &checkpoint))
	bad_page = page
	bad_page.samples = samples[:3]
	testing.expect(t, !rep_terrain_encode_checkpoint(&bad_page, &checkpoint))

	testing.expect(t, rep_terrain_encode_checkpoint(&page, &checkpoint))
	rng = 0xDEADBEEFCAFEBABE
	for _ in 0 ..< 256 {
		length := int(hardening_rng_next(&rng) % 128)
		clear(&checkpoint)
		resize(&checkpoint, length)
		for i in 0 ..< length do checkpoint[i] = u8(hardening_rng_next(&rng))
		if rep_terrain_decode_checkpoint(checkpoint[:], &decoded_page, &decoded_samples) {
			testing.expect(t, decoded_page.width > 0 && decoded_page.width <= u16(TERRAIN_DEFORM_PAGE_CELLS))
			testing.expect(t, decoded_page.height > 0 && decoded_page.height <= u16(TERRAIN_DEFORM_PAGE_CELLS))
			testing.expect(t, !math.is_nan(decoded_page.offset) && !math.is_inf(decoded_page.offset))
			testing.expect(t, !math.is_nan(decoded_page.scale) && !math.is_inf(decoded_page.scale) && decoded_page.scale >= 0)
			testing.expect_value(t, len(decoded_page.samples), int(decoded_page.width) * int(decoded_page.height))
		}
	}
}

// ============================================================================
// Soak: terrain session, compaction, restart / persistence
// ============================================================================

@(private)
soak_drain_with_loss :: proc(
	env: ^Deform_Test_Env,
	tick: u64,
) -> (applied, errors: int, first_error: Chunk_Client_Error) {
	for i in 0 ..< len(env.server.outbox) {
		message := &env.server.outbox[i]
		client, has_client := env.clients[message.client]
		if !has_client do continue
		droppable := message.kind == .TerrainCommand ||
			message.kind == .TerrainCheckpoint ||
			message.kind == .Delta
		if droppable && (tick + u64(i)) % 7 == 0 do continue
		err := rep_chunk_client_apply_message(&client.chunk, message)
		if err != .None {
			errors += 1
			if first_error == .None do first_error = err
			continue
		}
		applied += 1
		if message.kind == .Delta {
			_ = rep_chunk_server_ack(&env.server, message.client, message.chunk, message.seq)
		}
	}
	rep_chunk_server_clear_outbox(&env.server)
	return
}

@(test)
soak_terrain_session_compaction_restart_and_loss :: proc(t: ^testing.T) {
	env: Deform_Test_Env
	terrain_settings := TERRAIN_SERVER_DEFAULT_SETTINGS
	terrain_settings.compaction_interval_ticks = 20
	terrain_settings.compaction_command_log = 8
	terrain_settings.checkpoint_resend_ticks = 4
	chunk_settings := CHUNK_SERVER_DEFAULT_SETTINGS
	chunk_settings.snapshot_page_bytes = 256
	if !deform_test_env_init(&env, terrain_settings, chunk_settings) {
		testing.fail(t)
		return
	}
	defer deform_test_env_destroy(&env)

	region: u32 = 21
	page_key := Terrain_Page_Key{region = region, page_x = 0, page_z = 0}
	chunk := deform_test_chunk(0)
	testing.expect(t, deform_test_register_chunk(&env, chunk))
	testing.expect(t, deform_test_bind_page(&env, page_key, chunk))
	testing.expect(t, deform_test_client_create(&env, Client_ID(1)) != nil)
	chunks := [1]ECS.Chunk_ID{chunk}
	testing.expect(t, deform_test_subscribe(&env, Client_ID(1), chunks[:]))
	client := env.clients[Client_ID(1)]

	applied_total := 0
	errors_total := 0
	for tick in u64(1) ..= u64(180) {
		if tick % 5 == 0 {
			tool := Terrain_Brush_Tool(u8((u32(tick) / 5) % (u32(Terrain_Brush_Tool.Squash) + 1)))
			brush := deform_test_command(
				tool,
				20 + f32((tick / 5) % 20),
				24 + f32((tick / 10) % 16),
				7,
				1.25,
				0.5,
				0,
				region,
			)
			brush.noise_amplitude = 0.2
			brush.noise_frequency = 0.4
			brush.noise_octaves = 2
			brush.seed = u32(tick * 17 + 3)
			result := rep_terrain_server_apply_command(&env.server_terrain, brush)
			testing.expect(t, result.accepted)
		}
		_, ok := deform_test_update(&env)
		testing.expect(t, ok)
		if !ok do break
		applied, errors, _ := soak_drain_with_loss(&env, tick)
		applied_total += applied
		errors_total += errors

		if tick == 60 || tick == 120 {
			testing.expect(t, deform_test_request(&env, Client_ID(1), nil, chunks[:]))
			_, released := rep_chunk_client_release(&client.chunk, chunk)
			testing.expect(t, released)
			testing.expect(t, deform_test_request(&env, Client_ID(1), chunks[:]))
		}
	}
	testing.expect(t, applied_total > 0)
	testing.expect_value(t, errors_total, 0)

	// Let periodic checkpoints converge after the final loss/drop cycle.
	for _ in 0 ..< 8 {
		_, ok, drain := deform_test_step(&env)
		testing.expect(t, ok)
		testing.expect_value(t, drain.errors, 0)
	}
	tolerance := deform_test_quant_error(&env.server_data, region)
	testing.expectf(
		t, deform_test_worst_diff(&env.server_data, &client.data, region) <= tolerance,
		"soak client did not converge within checkpoint quantization",
	)

	// Restart the terrain server from persisted pages and verify a reconnecting
	// client converges from the restored checkpoint.
	saved_settings := env.server_terrain.settings
	rep_terrain_server_destroy(&env.server_terrain)
	env.terrain_attached = false
	deform_test_data_destroy(&env.server_data)
	deform_test_data_init(&env.server_data, env.allocator)
	env.server_ctx.data = &env.server_data
	if !rep_terrain_server_init(
		&env.server_terrain, &env.server, deform_test_server_backend(&env.server_ctx),
		saved_settings, env.allocator,
	) {
		testing.fail_now(t, "terrain server restart failed")
	}
	rep_chunk_server_set_terrain(&env.server, &env.server_terrain)
	env.terrain_attached = true
	testing.expect(t, rep_terrain_server_bind_page(&env.server_terrain, page_key, chunk))

	testing.expect(t, deform_test_client_create(&env, Client_ID(2)) != nil)
	rejoin := env.clients[Client_ID(2)]
	testing.expect(t, deform_test_subscribe(&env, Client_ID(2), chunks[:]))
	restart_tolerance := deform_test_quant_error(&env.server_data, region)
	testing.expectf(
		t, deform_test_worst_diff(&env.server_data, &rejoin.data, region) <= restart_tolerance,
		"restarted server did not converge reconnecting client",
	)
}

// ============================================================================
// Soak: prediction rollback under latency and loss
// ============================================================================

@(private)
Soak_Pending_Input :: struct {
	packet: Rep_Input_Packet,
	due:    u64,
	valid:  bool,
}

@(private)
soak_schedule_packet :: proc(
	pending: ^[32]Soak_Pending_Input,
	packet: Rep_Input_Packet,
	due: u64,
) -> bool {
	for i in 0 ..< len(pending) {
		if !pending[i].valid {
			pending[i] = Soak_Pending_Input{packet = packet, due = due, valid = true}
			return true
		}
	}
	return false
}

@(private)
soak_deliver_packets :: proc(
	env: ^Stage7_Env,
	pending: ^[32]Soak_Pending_Input,
	tick: u64,
	reverse: bool,
) -> int {
	delivered := 0
	for offset in 0 ..< len(pending) {
		i := reverse ? len(pending) - 1 - offset : offset
		if !pending[i].valid || pending[i].due > tick do continue
		packet := pending[i].packet
		pending[i].valid = false
		_, ok := rep_prediction_server_ingest(&env.server, Client_ID(1), &packet)
		if !ok do return -1
		delivered += 1
	}
	return delivered
}

@(private)
soak_apply_prediction_snapshot :: proc(env: ^Stage7_Env) -> bool {
	packet: Rep_Packet
	if !rep_packet_init(&packet) do return false
	defer rep_packet_destroy(&packet)
	if rep_prediction_server_write_snapshot(&env.server, Client_ID(1), &packet) <= 0 do return false
	bytes: [dynamic]u8
	defer delete(bytes)
	if !rep_wire_encode_rep_packet(&packet, &bytes) do return false
	decoded: Rep_Packet
	if !rep_wire_decode_rep_packet(bytes[:], &decoded) do return false
	defer rep_packet_destroy(&decoded)
	_, ok := rep_prediction_client_apply_packet(&env.client, &decoded)
	return ok
}

@(test)
soak_prediction_rollback_under_latency_loss :: proc(t: ^testing.T) {
	validator := Stage7_Validator{reject_interact = true}
	server_settings := REP_PREDICTION_SERVER_DEFAULT_SETTINGS
	server_settings.validate = stage7_validate_input
	server_settings.validate_data = rawptr(&validator)
	env: Stage7_Env
	if !stage7_env_init(&env, {0, 0, 0}, server_settings) do testing.fail_now(t, "stage7 env init")
	defer stage7_env_destroy(&env)

	pending: [32]Soak_Pending_Input
	bytes: [dynamic]u8
	defer delete(bytes)
	tick := u64(0)
	for tick = 1; tick <= 180; tick += 1 {
		sample := Rep_Input_Sample{
			move_x = ((tick / 7) % 2 == 1) ? -1 : 1,
			move_z = ((tick / 5) % 3 == 0) ? 0.5 : 0,
			yaw    = f32(tick) * 0.037,
		}
		if tick % 13 == 0 do sample.buttons = {.Interact}
		packet, pushed := rep_prediction_client_push_input(&env.client, env.server_entity, sample)
		if !pushed do testing.fail_now(t, "push input")
		if tick % 11 != 0 {
			clear(&bytes)
			if !rep_wire_encode_input_packet(&packet, &bytes) do testing.fail_now(t, "encode input")
			decoded: Rep_Input_Packet
			if !rep_wire_decode_input_packet(bytes[:], &decoded) do testing.fail_now(t, "decode input")
			if !soak_schedule_packet(&pending, decoded, tick + 2) {
				testing.fail_now(t, "pending input overflow")
			}
			if tick % 17 == 0 {
				_ = soak_schedule_packet(&pending, decoded, tick + 3)
			}
		}
		delivered := soak_deliver_packets(&env, &pending, tick, reverse = tick % 5 == 0)
		testing.expect(t, delivered >= 0)
		_, step_ok := rep_prediction_server_step(&env.server, tick)
		testing.expect(t, step_ok)
		if tick % 3 == 0 {
			testing.expect(t, soak_apply_prediction_snapshot(&env))
		}
		_ = rep_prediction_client_tick(&env.client, tick)
	}

	for i in 0 ..< len(pending) {
		if !pending[i].valid do continue
		packet := pending[i].packet
		pending[i].valid = false
		_, ok := rep_prediction_server_ingest(&env.server, Client_ID(1), &packet)
		testing.expect(t, ok)
	}
	for _ in 0 ..< 16 {
		tick += 1
		_, step_ok := rep_prediction_server_step(&env.server, tick)
		testing.expect(t, step_ok)
		testing.expect(t, soak_apply_prediction_snapshot(&env))
		_ = rep_prediction_client_tick(&env.client, tick)
	}

	server_state, last_seq, server_ok := rep_prediction_server_state(&env.server, env.server_entity)
	predicted, client_ok := rep_prediction_client_predicted_state(&env.client, env.server_entity)
	acked, acked_ok := rep_prediction_client_acked_seq(&env.client, env.server_entity)
	testing.expect(t, server_ok && client_ok && acked_ok)
	testing.expect_value(t, acked, last_seq)
	testing.expect(t, env.server.rejected_inputs > 0)
	testing.expect(t, env.client.corrections > 0)
	threshold := REP_PREDICTION_DEFAULT_CONFIG.correction_threshold
	testing.expectf(
		t, abs(predicted.position.x - server_state.position.x) <= threshold,
		"predicted x=%f server x=%f", predicted.position.x, server_state.position.x,
	)
	testing.expectf(
		t, abs(predicted.position.z - server_state.position.z) <= threshold,
		"predicted z=%f server z=%f", predicted.position.z, server_state.position.z,
	)
	testing.expectf(
		t, abs(rep_input_wrap_angle(predicted.yaw - server_state.yaw)) <= threshold,
		"predicted yaw=%f server yaw=%f", predicted.yaw, server_state.yaw,
	)
	testing.expect_value(t, predicted.interact_count, server_state.interact_count)
}

// ============================================================================
// Soak: network session migration / reconnect under loss and duplication
// ============================================================================

@(test)
soak_net_session_migration_reconnect_and_loss :: proc(t: ^testing.T) {
	env: Net_Session_Env
	if !net_session_env_init(&env, step_rep_server = true) {
		testing.fail(t)
		return
	}
	defer net_session_env_destroy(&env)

	chunk_a := stage6_chunk(0)
	chunk_b := stage6_chunk(128)
	testing.expect(t, stage6_register_chunk(&env.stage, chunk_a))
	testing.expect(t, stage6_register_chunk(&env.stage, chunk_b))
	entity := stage6_add_entity(&env.stage, chunk_a, {10, 2, -4}, 73.4, 3)
	if entity == ECS.ENTITY_INVALID do testing.fail_now(t, "entity")
	ECS.world_revision_clear_dirty(env.stage.server_world)

	client_id, connected := net_session_connect(&env)
	if !connected do testing.fail_now(t, "initial connect")
	chunks_a := [1]ECS.Chunk_ID{chunk_a}
	chunks_b := [1]ECS.Chunk_ID{chunk_b}
	testing.expect(t, rep_net_client_request_chunks(&env.client_session, chunks_a[:]))
	net_session_pump(&env, 20)
	testing.expect_value(t, len(rep_chunk_client_chunk_entities(&env.stage.client, chunk_a)), 1)

	server_health := ode.table__get_component_by_entity(&env.stage.health_server, entity)
	if server_health == nil do testing.fail_now(t, "server health")
	for cycle in 0 ..< 30 {
		if cycle % 5 == 0 {
			server_health.value = f32(50 + cycle)
			ECS.world_revision_touch(env.stage.server_world, entity, env.stage.health_id)
		}
		if cycle % 7 == 3 do enet.loopback_network_drop_next(&env.network, 1)
		if cycle % 11 == 5 do enet.loopback_network_duplicate_next(&env.network, true)
		net_session_pump(&env, 2)
	}
	testing.expect(t, env.client_session.messages_sent > 0)
	testing.expect(t, env.server_session.messages_sent > 0)
	testing.expect(t, env.client_session.bytes_sent > 0)
	testing.expect(t, env.server_session.bytes_received > 0)

	client_entity, mapped := env.stage.client_state.entities[entity]
	testing.expect(t, mapped)
	if mapped {
		client_health := ode.table__get_component_by_entity(&env.stage.health_client, client_entity)
		if client_health == nil do testing.fail_now(t, "client health")
		testing.expectf(
			t, abs(client_health.value - server_health.value) <= rep_u16_error(0, 100) + 1e-4,
			"health=%f server=%f", client_health.value, server_health.value,
		)
	}

	// Migration bumps both chunk epochs and resyncs both subscriptions.
	testing.expect(t, rep_net_client_request_chunks(&env.client_session, chunks_b[:]))
	net_session_pump(&env, 12)
	idx := ECS.world_chunk_index(env.stage.server_world)
	testing.expect(t, ECS.chunk_index_set_entity_chunk(idx, entity, chunk_b))
	net_session_pump(&env, 20)
	testing.expect_value(t, len(rep_chunk_client_chunk_entities(&env.stage.client, chunk_a)), 0)
	testing.expect_value(t, len(rep_chunk_client_chunk_entities(&env.stage.client, chunk_b)), 1)

	// Drop the transport, verify server cleanup, rebuild the client session on the
	// same loopback network and resubscribe as a new client.
	_ = enet.net_transport_close(&env.client_session.transport, env.client_session.connection)
	net_session_pump(&env, 4)
	testing.expect(t, rep_server_find_client(&env.rep_server, client_id) == nil)
	testing.expect(t, !interest_manager_has_client(&env.stage.manager, client_id))
	_, _ = rep_chunk_client_release(&env.stage.client, chunk_b)
	_, _ = rep_chunk_client_release(&env.stage.client, chunk_a)

	rep_net_client_destroy(&env.client_session)
	client_settings := REP_NET_CLIENT_DEFAULT_SETTINGS
	client_settings.host = "127.0.0.1"
	client_settings.port = 14545
	client_settings.transport = enet.NET_TRANSPORT_DEFAULT_SETTINGS
	client_settings.transport.backend = .Loopback
	client_settings.transport.loopback_network = &env.network
	testing.expect(t, rep_net_client_init(
		&env.client_session, &env.stage.client_state, &env.stage.client, client_settings,
	))
	new_id, reconnected := net_session_connect(&env)
	if !reconnected do testing.fail_now(t, "reconnect")
	testing.expect(t, new_id != client_id)

	testing.expect(t, rep_net_client_request_chunks(&env.client_session, chunks_b[:]))
	for cycle in 0 ..< 12 {
		if cycle % 5 == 2 do enet.loopback_network_drop_next(&env.network, 1)
		net_session_pump(&env, 2)
	}
	testing.expect_value(t, len(rep_chunk_client_chunk_entities(&env.stage.client, chunk_b)), 1)
	client_entity, mapped = env.stage.client_state.entities[entity]
	testing.expect(t, mapped)
	if mapped {
		client_health := ode.table__get_component_by_entity(&env.stage.health_client, client_entity)
		if client_health == nil do testing.fail_now(t, "reconnected client health")
		testing.expectf(
			t, abs(client_health.value - server_health.value) <= rep_u16_error(0, 100) + 1e-4,
			"reconnected health=%f server=%f", client_health.value, server_health.value,
		)
	}
}

// ============================================================================
// Profiling budget gate
// ============================================================================

@(test)
rep_metrics_budget_gate_tracks_bandwidth_and_time :: proc(t: ^testing.T) {
	env: Stage6_Env
	settings := CHUNK_SERVER_DEFAULT_SETTINGS
	settings.snapshot_page_bytes = 64
	settings.client_byte_budget = 512
	if !stage6_env_init(&env, INTEREST_MANAGER_DEFAULT_SETTINGS, settings) {
		testing.fail(t)
		return
	}
	defer stage6_env_destroy(&env)

	chunk := stage6_chunk(0)
	testing.expect(t, stage6_register_chunk(&env, chunk))
	for i in 0 ..< 4 {
		_ = stage6_add_entity(&env, chunk, {f32(i), 0, f32(i)}, f32(10 + i), u8(i))
	}
	ECS.world_revision_clear_dirty(env.server_world)
	testing.expect_value(t, interest_manager_register_client(&env.manager, Client_ID(1)), Interest_Error.None)
	chunks := [1]ECS.Chunk_ID{chunk}
	testing.expect(t, stage6_send_request(&env, Client_ID(1), chunks[:], seq = 1))

	for tick in u64(1) ..= u64(8) {
		_, ok := stage6_update(&env, tick)
		testing.expect(t, ok)
		_ = stage6_drain(&env)
	}
	metrics := env.server.metrics
	testing.expect(t, metrics.ticks >= 8)
	testing.expect(t, metrics.gather_calls >= 8)
	testing.expect(t, metrics.serialize_calls > 0)
	testing.expect(t, metrics.bytes_out > 0)
	testing.expect(t, metrics.messages_out > 0)
	testing.expect(t, metrics.records_out > 0)
	testing.expect(t, metrics.peak_client_bytes <= settings.client_byte_budget)

	ok_result := rep_metrics_check_budget(&env.server.metrics, Rep_Metrics_Budget{
		max_gather_ns         = 5_000_000_000,
		max_serialize_ns      = 5_000_000_000,
		max_peak_client_bytes = settings.client_byte_budget,
	})
	testing.expect(t, ok_result.ok)
	testing.expect(t, !ok_result.bandwidth_over)

	over := rep_metrics_check_budget(&env.server.metrics, Rep_Metrics_Budget{
		max_gather_ns         = 1,
		max_serialize_ns      = 1,
		max_peak_client_bytes = 1,
	})
	testing.expect(t, !over.ok)
	testing.expect(t, over.gather_over || over.serialize_over)
	testing.expect(t, over.bandwidth_over)
}
