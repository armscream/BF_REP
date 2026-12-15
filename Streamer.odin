// BF_REP/Streamer.odin
//
// Interest-driven chunk residency streamer.
//
// `interest_manager_update` derives, per client, the ECS chunks that client is
// interested in. This layer unions that per-client interest into one
// server-side residency demand set, deduplicated across clients, and turns
// demand changes into rate-limited load / unload requests for a chunk backend
// (BF_MapDB's streamer today, a network sender in the replication layer).
//
//   interest_manager_update(manager, tick)
//   interest_streamer_update(streamer, tick)
//     -> streamer.events (Load / Unload) + residency ABI calls
//
// Properties:
//   - **Dedup**: many interested clients keep one residency record; a chunk is
//     only released when the last interested client drops it.
//   - **Hysteresis**: an undesired chunk lingers `unload_grace_ticks` before it
//     is released, so a client hovering on a chunk border does not thrash.
//   - **Budget**: `loads_per_tick` / `unloads_per_tick` bound work per tick and
//     `max_resident_chunks` caps residency. When capped, the nearest demanded
//     chunks (by client distance) load first.
//   - **Allocation-free in steady state**: records and candidate buffers are
//     reused; only a newly demanded chunk allocates (a map insert).
//
// The residency ABI is optional. With no backend the streamer still tracks the
// desired / resident sets and emits events; the caller applies them (tests use
// this to pin the event flow).

package BF_REP

import "base:runtime"
import "core:slice"
import mth "../../Core/BF_Math"
import ECS "../BF_ECS"

// ============================================================================
// Settings
// ============================================================================

Interest_Streamer_Settings :: struct {
	// Maximum load requests emitted per update. 0 = uncapped.
	loads_per_tick:      u32,
	// Maximum unload requests emitted per update. 0 = uncapped.
	unloads_per_tick:    u32,
	// Ticks an undesired chunk stays resident before an unload is requested.
	// 0 releases immediately.
	unload_grace_ticks:  u64,
	// Hard cap on resident chunks. 0 = uncapped. When the demanded set exceeds
	// it, the nearest chunks (by client distance) are admitted first.
	max_resident_chunks: u32,
}

INTEREST_STREAMER_DEFAULT_SETTINGS :: Interest_Streamer_Settings {
	loads_per_tick      = 8,
	unloads_per_tick    = 8,
	unload_grace_ticks  = 2,
	max_resident_chunks = 0,
}

// ============================================================================
// Events and residency backend
// ============================================================================

Chunk_Stream_Action :: enum u8 {
	Load,
	Unload,
}

Chunk_Stream_Event :: struct {
	chunk:  ECS.Chunk_ID,
	action: Chunk_Stream_Action,
}

// Chunk_Residency_ABI bridges the streamer to whatever actually makes a chunk
// resident. Every proc is optional; a nil `load` / `unload` is treated as
// "accepted", which lets the caller drain `events` instead.
Interest_Residency_ABI :: struct {
	userdata:    rawptr,
	// Report whether the backend already holds the chunk, so a streamer restart
	// adopts residency instead of re-loading.
	is_resident: proc(userdata: rawptr, chunk: ECS.Chunk_ID) -> bool,
	load:        proc(userdata: rawptr, chunk: ECS.Chunk_ID) -> bool,
	unload:      proc(userdata: rawptr, chunk: ECS.Chunk_ID) -> bool,
}

// ============================================================================
// Streamer
// ============================================================================

@(private)
STREAM_DIST2_MAX :: f32(3.4028234e38)

@(private)
Chunk_Stream_Record :: struct {
	demand:    u32, // interested clients this tick
	min_dist2: f32, // squared distance to the nearest interested client
	resident:  bool,
	// Tick at/after which an undesired resident chunk may unload. 0 = not
	// scheduled.
	evict_at:  u64,
}

@(private)
Stream_Load_Candidate :: struct {
	chunk: ECS.Chunk_ID,
	dist2: f32,
}

@(private)
Stream_Unload_Candidate :: struct {
	chunk:    ECS.Chunk_ID,
	evict_at: u64,
}

Interest_Streamer :: struct {
	allocator:         runtime.Allocator,
	manager:           ^Interest_Manager,
	settings:          Interest_Streamer_Settings,
	residency:         Interest_Residency_ABI,
	records:           map[ECS.Chunk_ID]Chunk_Stream_Record,
	load_candidates:   [dynamic]Stream_Load_Candidate,
	unload_candidates: [dynamic]Stream_Unload_Candidate,
	events:            [dynamic]Chunk_Stream_Event,
	resident_count:    u32,
	current_tick:      u64,
}

Interest_Stream_Error :: enum {
	None,
	Bad_Input,
	No_Manager,
	No_World,
}

// ============================================================================
// Init / destroy
// ============================================================================

interest_streamer_init :: proc(
	streamer: ^Interest_Streamer,
	manager: ^Interest_Manager,
	settings: Interest_Streamer_Settings = INTEREST_STREAMER_DEFAULT_SETTINGS,
	allocator: runtime.Allocator = context.allocator,
) -> bool {
	if streamer == nil do return false
	if !interest_manager_is_valid(manager) do return false

	streamer^ = {}
	streamer.allocator = allocator
	streamer.manager = manager
	streamer.settings = settings
	streamer.records = make(map[ECS.Chunk_ID]Chunk_Stream_Record, allocator)
	streamer.load_candidates = make([dynamic]Stream_Load_Candidate, 0, 64, allocator)
	streamer.unload_candidates = make([dynamic]Stream_Unload_Candidate, 0, 64, allocator)
	streamer.events = make([dynamic]Chunk_Stream_Event, 0, 64, allocator)
	return true
}

interest_streamer_destroy :: proc(streamer: ^Interest_Streamer) {
	if streamer == nil do return
	delete(streamer.records)
	delete(streamer.load_candidates)
	delete(streamer.unload_candidates)
	delete(streamer.events)
	streamer^ = {}
}

interest_streamer_is_valid :: #force_inline proc(streamer: ^Interest_Streamer) -> bool {
	if streamer == nil do return false
	if streamer.manager == nil do return false
	if streamer.allocator.procedure == nil do return false
	return true
}

// Install or clear the residency backend. Clearing keeps the tracked state, so
// the caller can switch to draining events without losing residency knowledge.
interest_streamer_set_residency :: proc(
	streamer: ^Interest_Streamer,
	abi: Interest_Residency_ABI,
) {
	if streamer == nil do return
	streamer.residency = abi
}

// ============================================================================
// Update
// ============================================================================

// Recompute residency demand from the manager's current per-client interest set
// and emit load / unload events. Call after `interest_manager_update` for the
// same tick.
interest_streamer_update :: proc(
	streamer: ^Interest_Streamer,
	tick: u64,
) -> Interest_Stream_Error {
	if !interest_streamer_is_valid(streamer) do return .Bad_Input
	manager := streamer.manager
	if !interest_manager_is_valid(manager) do return .No_Manager
	index := ECS.world_chunk_index(manager.world)
	if index == nil do return .No_World

	streamer.current_tick = tick
	clear(&streamer.events)
	clear(&streamer.load_candidates)
	clear(&streamer.unload_candidates)

	// Reset this tick's demand; residency and eviction state carry over.
	for _, &rec in streamer.records {
		rec.demand = 0
		rec.min_dist2 = STREAM_DIST2_MAX
	}

	chunk_size := index.settings.chunk_size

	// Union per-client interest into the shared demand set. `min_dist2` keeps
	// the nearest interested client as the load priority.
	for &client in manager.clients {
		for cid in client.interested_chunks {
			rec, exists := streamer.records[cid]
			if !exists {
				rec = Chunk_Stream_Record{min_dist2 = STREAM_DIST2_MAX}
			}
			rec.demand += 1
			d2 := stream_chunk_dist2(cid, chunk_size, client.position)
			if d2 < rec.min_dist2 do rec.min_dist2 = d2
			streamer.records[cid] = rec
		}
	}

	// Adopt chunks a backend already holds, and queue the rest. Counting first
	// lets the residency cap apply to this tick's loads.
	resident: u32
	for _, &rec in streamer.records {
		if rec.resident do resident += 1
	}
	streamer.resident_count = resident

	for cid, &rec in streamer.records {
		if rec.demand == 0 || rec.resident do continue
		if streamer.residency.is_resident != nil &&
		   streamer.residency.is_resident(streamer.residency.userdata, cid) {
			rec.resident = true
			rec.evict_at = 0
			streamer.resident_count += 1
			continue
		}
		append(
			&streamer.load_candidates,
			Stream_Load_Candidate{chunk = cid, dist2 = rec.min_dist2},
		)
	}

	slice.sort_by(streamer.load_candidates[:], stream_load_less)

	load_budget := len(streamer.load_candidates)
	if streamer.settings.loads_per_tick > 0 {
		load_budget = min(load_budget, int(streamer.settings.loads_per_tick))
	}
	if streamer.settings.max_resident_chunks > 0 {
		room := int(streamer.settings.max_resident_chunks) - int(streamer.resident_count)
		if room < 0 do room = 0
		load_budget = min(load_budget, room)
	}

	for i in 0 ..< load_budget {
		cid := streamer.load_candidates[i].chunk
		accepted := true
		if streamer.residency.load != nil {
			accepted = streamer.residency.load(streamer.residency.userdata, cid)
		}
		if !accepted do continue
		rec := streamer.records[cid]
		rec.resident = true
		rec.evict_at = 0
		streamer.records[cid] = rec
		streamer.resident_count += 1
		append(&streamer.events, Chunk_Stream_Event{chunk = cid, action = .Load})
	}

	// Schedule or queue unloads for resident chunks that lost all interest.
	for cid, &rec in streamer.records {
		if rec.demand > 0 {
			rec.evict_at = 0
			continue
		}
		if !rec.resident do continue
		if streamer.settings.unload_grace_ticks > 0 {
			if rec.evict_at == 0 do rec.evict_at = tick + streamer.settings.unload_grace_ticks
			if tick < rec.evict_at do continue
		}
		append(
			&streamer.unload_candidates,
			Stream_Unload_Candidate{chunk = cid, evict_at = rec.evict_at},
		)
	}

	slice.sort_by(streamer.unload_candidates[:], stream_unload_less)

	unload_budget := len(streamer.unload_candidates)
	if streamer.settings.unloads_per_tick > 0 {
		unload_budget = min(unload_budget, int(streamer.settings.unloads_per_tick))
	}

	for i in 0 ..< unload_budget {
		cid := streamer.unload_candidates[i].chunk
		accepted := true
		if streamer.residency.unload != nil {
			accepted = streamer.residency.unload(streamer.residency.userdata, cid)
		}
		if !accepted do continue
		if _, exists := streamer.records[cid]; !exists do continue
		if streamer.resident_count > 0 do streamer.resident_count -= 1
		append(&streamer.events, Chunk_Stream_Event{chunk = cid, action = .Unload})
		delete_key(&streamer.records, cid)
	}

	return .None
}

// ============================================================================
// Queries
// ============================================================================

@(private = "file")
stream_chunk_dist2 :: #force_inline proc(
	cid: ECS.Chunk_ID,
	chunk_size: f32,
	position: mth.Vec3,
) -> f32 {
	if chunk_size <= 0 do return 0
	bounds := ECS.chunk_calculate_bounds(cid, chunk_size)
	cx := (bounds.min.x + bounds.max.x) * 0.5
	cy := (bounds.min.y + bounds.max.y) * 0.5
	cz := (bounds.min.z + bounds.max.z) * 0.5
	dx := cx - position.x
	dy := cy - position.y
	dz := cz - position.z
	return dx * dx + dy * dy + dz * dz
}

@(private = "file")
stream_load_less :: proc(a, b: Stream_Load_Candidate) -> bool {
	if a.dist2 != b.dist2 do return a.dist2 < b.dist2
	return a.chunk < b.chunk
}

@(private = "file")
stream_unload_less :: proc(a, b: Stream_Unload_Candidate) -> bool {
	if a.evict_at != b.evict_at do return a.evict_at < b.evict_at
	return a.chunk < b.chunk
}

// Per-tick events produced by the last update. Valid until the next update.
interest_streamer_events :: #force_inline proc(
	streamer: ^Interest_Streamer,
) -> []Chunk_Stream_Event {
	if streamer == nil do return nil
	return streamer.events[:]
}

interest_streamer_clear_events :: proc(streamer: ^Interest_Streamer) {
	if streamer == nil do return
	clear(&streamer.events)
}

// Number of interested clients for `chunk` this tick.
interest_streamer_demand :: proc(
	streamer: ^Interest_Streamer,
	chunk: ECS.Chunk_ID,
) -> u32 {
	if streamer == nil do return 0
	rec, ok := streamer.records[chunk]
	if !ok do return 0
	return rec.demand
}

// Whether any client currently wants the chunk. This is the predicate a
// streaming backend consults to keep a chunk resident beyond the camera radius.
interest_streamer_is_desired :: #force_inline proc(
	streamer: ^Interest_Streamer,
	chunk: ECS.Chunk_ID,
) -> bool {
	return interest_streamer_demand(streamer, chunk) > 0
}

interest_streamer_is_resident :: proc(
	streamer: ^Interest_Streamer,
	chunk: ECS.Chunk_ID,
) -> bool {
	if streamer == nil do return false
	rec, ok := streamer.records[chunk]
	return ok && rec.resident
}

interest_streamer_resident_count :: #force_inline proc(
	streamer: ^Interest_Streamer,
) -> u32 {
	if streamer == nil do return 0
	return streamer.resident_count
}

interest_streamer_current_tick :: #force_inline proc(
	streamer: ^Interest_Streamer,
) -> u64 {
	if streamer == nil do return 0
	return streamer.current_tick
}
