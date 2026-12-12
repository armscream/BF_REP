// Pins the interest-driven chunk streamer: per-client interest is deduplicated
// into one residency demand set, load / unload requests are rate-limited,
// unloads respect a grace window, the residency cap admits the nearest chunks
// first, and the optional residency backend is driven (including adopting
// already-resident chunks).

package BF_REP

import "core:testing"
import mth "../../Core/BF_Math"
import ECS "../BF_ECS"

@(private)
TEST_STREAM_CHUNK :: f32(16)

@(private)
Test_Stream_Setup :: struct {
	world:    ^ECS.World,
	manager:  Interest_Manager,
	streamer: Interest_Streamer,
}

@(private)
test_stream_chunk_id :: #force_inline proc(x, y, z: i64) -> ECS.Chunk_ID {
	return ECS.chunk_calculate_from_coords(x, y, z)
}

// Builds a world whose chunk index holds a 3x3x3 block of replicated chunks
// around the origin, plus an interest manager and a streamer. Initialized
// through a pointer because the streamer stores `&setup.manager`.
@(private)
test_stream_setup :: proc(
	t: ^testing.T,
	setup: ^Test_Stream_Setup,
	streamer_settings: Interest_Streamer_Settings,
	radius: f32,
) {
	ws := ECS.WORLD_DEFAULT_SETTINGS
	ws.entities_capacity = 8
	ws.builtin_capacity = 4
	world := ECS.world_create(ws)
	if world == nil {
		testing.fail_now(t, "world_create failed")
	}
	setup.world = world

	index := ECS.world_chunk_index(world)
	if index == nil {
		testing.fail_now(t, "chunk index missing")
	}
	for z in -1 ..= 1 {
		for y in -1 ..= 1 {
			for x in -1 ..= 1 {
				id := test_stream_chunk_id(i64(x), i64(y), i64(z))
				if ECS.chunk_index_register(
					index, id, ECS.chunk_calculate_bounds(id, TEST_STREAM_CHUNK),
				) == nil {
					testing.fail_now(t, "chunk register failed")
				}
				ECS.chunk_index_set_states(index, id, {.Replicated})
			}
		}
	}

	manager_settings := INTEREST_MANAGER_DEFAULT_SETTINGS
	manager_settings.default_radius = radius
	if !interest_manager_init(&setup.manager, world, manager_settings) {
		testing.fail_now(t, "interest_manager_init failed")
	}
	if !interest_streamer_init(&setup.streamer, &setup.manager, streamer_settings) {
		testing.fail_now(t, "interest_streamer_init failed")
	}
}

@(private)
test_stream_teardown :: proc(setup: ^Test_Stream_Setup) {
	interest_streamer_destroy(&setup.streamer)
	interest_manager_destroy(&setup.manager)
	ECS.world_destroy(setup.world)
}

@(private)
test_stream_register :: proc(
	t: ^testing.T,
	setup: ^Test_Stream_Setup,
	id: Client_ID,
	position: mth.Vec3,
) {
	if interest_manager_register_client(&setup.manager, id) != .None {
		testing.fail_now(t, "register_client failed")
	}
	if interest_manager_set_position(&setup.manager, id, position) != .None {
		testing.fail_now(t, "set_position failed")
	}
}

@(private)
test_stream_count_loads :: proc(setup: ^Test_Stream_Setup, chunk: ECS.Chunk_ID) -> int {
	n := 0
	for event in interest_streamer_events(&setup.streamer) {
		if event.action == .Load && event.chunk == chunk do n += 1
	}
	return n
}

@(private)
test_stream_count_unloads :: proc(setup: ^Test_Stream_Setup, chunk: ECS.Chunk_ID) -> int {
	n := 0
	for event in interest_streamer_events(&setup.streamer) {
		if event.action == .Unload && event.chunk == chunk do n += 1
	}
	return n
}

@(test)
streamer_dedups_clients_and_loads_each_chunk_once :: proc(t: ^testing.T) {
	setup: Test_Stream_Setup
	test_stream_setup(
		t,
		&setup,
		{loads_per_tick = 0, unloads_per_tick = 0, unload_grace_ticks = 0},
		TEST_STREAM_CHUNK * 1.5,
	)
	defer test_stream_teardown(&setup)

	test_stream_register(t, &setup, Client_ID(1), {0, 0, 0})
	test_stream_register(t, &setup, Client_ID(2), {0, 0, 0})

	testing.expect(t, interest_manager_update(&setup.manager, 1) == .None)
	testing.expect(t, interest_streamer_update(&setup.streamer, 1) == .None)

	origin := test_stream_chunk_id(0, 0, 0)
	testing.expect_value(t, interest_streamer_demand(&setup.streamer, origin), u32(2))
	testing.expect(t, interest_streamer_is_desired(&setup.streamer, origin))
	testing.expect(t, interest_streamer_is_resident(&setup.streamer, origin))

	// Both clients see the same chunks, so the shared residency set is loaded
	// once per chunk even though two clients demand it.
	unique := len(interest_manager_client_interested_chunks(&setup.manager, Client_ID(1)))
	testing.expect(t, unique > 1, "radius covers several chunks")
	testing.expect_value(t, test_stream_count_loads(&setup, origin), 1)
	testing.expect_value(t, int(interest_streamer_resident_count(&setup.streamer)), unique)
}

@(test)
streamer_grace_delays_unload_until_it_elapses :: proc(t: ^testing.T) {
	setup: Test_Stream_Setup
	test_stream_setup(
		t,
		&setup,
		{loads_per_tick = 0, unloads_per_tick = 0, unload_grace_ticks = 2},
		TEST_STREAM_CHUNK * 1.5,
	)
	defer test_stream_teardown(&setup)

	test_stream_register(t, &setup, Client_ID(1), {0, 0, 0})
	origin := test_stream_chunk_id(0, 0, 0)

	testing.expect(t, interest_manager_update(&setup.manager, 1) == .None)
	testing.expect(t, interest_streamer_update(&setup.streamer, 1) == .None)
	testing.expect(t, interest_streamer_is_resident(&setup.streamer, origin))

	// Move far away: the chunk loses all interest but must linger for grace.
	interest_manager_set_position(&setup.manager, Client_ID(1), {10000, 0, 0})
	testing.expect(t, interest_manager_update(&setup.manager, 2) == .None)
	testing.expect(t, interest_streamer_update(&setup.streamer, 2) == .None)
	testing.expect(t, interest_streamer_is_resident(&setup.streamer, origin))
	testing.expect_value(t, test_stream_count_unloads(&setup, origin), 0)

	// Still inside the grace window at tick 3.
	interest_manager_update(&setup.manager, 3)
	interest_streamer_update(&setup.streamer, 3)
	testing.expect(t, interest_streamer_is_resident(&setup.streamer, origin))

	// Grace was scheduled for tick 4; it releases there.
	interest_manager_update(&setup.manager, 4)
	interest_streamer_update(&setup.streamer, 4)
	testing.expect(t, !interest_streamer_is_resident(&setup.streamer, origin))
	testing.expect_value(t, test_stream_count_unloads(&setup, origin), 1)
}

@(test)
streamer_rate_limits_loads_per_update :: proc(t: ^testing.T) {
	setup: Test_Stream_Setup
	test_stream_setup(
		t,
		&setup,
		{loads_per_tick = 1, unloads_per_tick = 0, unload_grace_ticks = 0},
		TEST_STREAM_CHUNK * 1.5,
	)
	defer test_stream_teardown(&setup)

	test_stream_register(t, &setup, Client_ID(1), {0, 0, 0})
	interest_manager_update(&setup.manager, 1)

	// One load per update even though many chunks are demanded.
	interest_streamer_update(&setup.streamer, 1)
	testing.expect_value(t, len(interest_streamer_events(&setup.streamer)), 1)
	testing.expect_value(t, int(interest_streamer_resident_count(&setup.streamer)), 1)

	// The demand is unchanged, so the next update admits exactly one more.
	interest_streamer_update(&setup.streamer, 2)
	testing.expect_value(t, len(interest_streamer_events(&setup.streamer)), 1)
	testing.expect_value(t, int(interest_streamer_resident_count(&setup.streamer)), 2)
}

@(test)
streamer_residency_cap_admits_nearest_chunks_first :: proc(t: ^testing.T) {
	setup: Test_Stream_Setup
	test_stream_setup(
		t,
		&setup,
		{
			loads_per_tick = 0,
			unloads_per_tick = 0,
			unload_grace_ticks = 0,
			max_resident_chunks = 1,
		},
		TEST_STREAM_CHUNK * 1.5,
	)
	defer test_stream_teardown(&setup)

	test_stream_register(t, &setup, Client_ID(1), {0, 0, 0})
	interest_manager_update(&setup.manager, 1)
	interest_streamer_update(&setup.streamer, 1)

	testing.expect_value(t, int(interest_streamer_resident_count(&setup.streamer)), 1)

	// The origin chunk is centered on the client and wins over its neighbours.
	origin := test_stream_chunk_id(0, 0, 0)
	testing.expect(t, interest_streamer_is_resident(&setup.streamer, origin))
	testing.expect(t, !interest_streamer_is_resident(&setup.streamer, test_stream_chunk_id(1, 1, 1)))
}

// ---------------------------------------------------------------------------
// Residency backend
// ---------------------------------------------------------------------------

@(private)
Test_Residency :: struct {
	loaded:    map[ECS.Chunk_ID]bool,
	loads:     int,
	unloads:   int,
	load_ok:   bool,
	unload_ok: bool,
}

@(private)
test_residency_is_resident :: proc(userdata: rawptr, chunk: ECS.Chunk_ID) -> bool {
	r := cast(^Test_Residency)userdata
	return r.loaded[chunk]
}

@(private)
test_residency_load :: proc(userdata: rawptr, chunk: ECS.Chunk_ID) -> bool {
	r := cast(^Test_Residency)userdata
	if !r.load_ok do return false
	if !r.loaded[chunk] {
		r.loaded[chunk] = true
		r.loads += 1
	}
	return true
}

@(private)
test_residency_unload :: proc(userdata: rawptr, chunk: ECS.Chunk_ID) -> bool {
	r := cast(^Test_Residency)userdata
	if !r.unload_ok do return false
	if r.loaded[chunk] {
		delete_key(&r.loaded, chunk)
		r.unloads += 1
	}
	return true
}

@(test)
streamer_drives_and_adopts_the_residency_backend :: proc(t: ^testing.T) {
	setup: Test_Stream_Setup
	test_stream_setup(
		t,
		&setup,
		{loads_per_tick = 1, unloads_per_tick = 0, unload_grace_ticks = 0},
		TEST_STREAM_CHUNK * 1.5,
	)
	defer test_stream_teardown(&setup)

	backend: Test_Residency
	backend.load_ok = true
	backend.unload_ok = true
	backend.loaded = make(map[ECS.Chunk_ID]bool)
	defer delete(backend.loaded)

	// Pretend the backend already holds one demanded chunk: the streamer must
	// adopt it instead of asking to load it again.
	origin := test_stream_chunk_id(0, 0, 0)
	backend.loaded[origin] = true
	backend.loads += 1

	interest_streamer_set_residency(
		&setup.streamer,
		{
			userdata = &backend,
			is_resident = test_residency_is_resident,
			load = test_residency_load,
			unload = test_residency_unload,
		},
	)

	test_stream_register(t, &setup, Client_ID(1), {0, 0, 0})
	interest_manager_update(&setup.manager, 1)

	// A failed load is retried rather than marked resident.
	backend.load_ok = false
	interest_streamer_update(&setup.streamer, 1)
	testing.expect_value(t, len(interest_streamer_events(&setup.streamer)), 0)
	testing.expect(t, !interest_streamer_is_resident(&setup.streamer, test_stream_chunk_id(1, 0, 0)))

	// With the backend healthy the streamer loads and confirms residency.
	backend.load_ok = true
	interest_streamer_update(&setup.streamer, 2)
	loads_after := backend.loads
	testing.expect(t, loads_after > 1, "backend.load called")

	// The adopted origin chunk was never re-loaded.
	adopted_loads := 0
	for event in interest_streamer_events(&setup.streamer) {
		if event.action == .Load && event.chunk == origin do adopted_loads += 1
	}
	testing.expect_value(t, adopted_loads, 0)
	testing.expect(t, interest_streamer_is_resident(&setup.streamer, origin))

	// Releasing interest unloads through the backend.
	interest_manager_set_position(&setup.manager, Client_ID(1), {10000, 0, 0})
	interest_manager_update(&setup.manager, 3)
	interest_streamer_update(&setup.streamer, 3)
	testing.expect(t, backend.unloads > 0, "backend.unload called")
	testing.expect_value(t, int(interest_streamer_resident_count(&setup.streamer)), 0)
	testing.expect(t, !backend.loaded[origin], "backend released the chunk")
}
