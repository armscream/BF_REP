// BF_REP/Lag_Compensation.odin
//
// Server-side lag compensation. The server records a short history of entity
// transforms each fixed tick. An instant trace rewinds other entities to the
// requesting client's interpolation time, runs the trace callback against the
// historical poses and restores every transform afterward. The optional
// physics snapshot hooks rewind the deterministic physics world around the
// same window when the game mirrors entities into Box3D bodies.

package BF_REP

import "base:runtime"
import "core:math"
import Core "../../Core"
import ECS "../BF_ECS"
import ode "../BF_ECS/ode_ecs/src"
import mth "../../Core/BF_Math"

REP_LAG_DEFAULT_HISTORY_TICKS :: 64

Rep_Lag_Error :: enum {
	None,
	Bad_Input,
	No_History,
	Out_Of_Range,
}

Rep_Lag_Apply_Proc :: proc(
	entity: ECS.Entity,
	transform: ECS.Transform_Local,
	user_data: rawptr,
)

Rep_Lag_Trace_Proc :: proc(
	entity: ECS.Entity,
	transform: ECS.Transform_Local,
	user_data: rawptr,
) -> bool

Rep_Lag_Compensation_Settings :: struct {
	history_ticks:       u32,
	apply:               Rep_Lag_Apply_Proc,
	apply_data:          rawptr,
	use_physics_snapshot: bool,
}

REP_LAG_COMPENSATION_DEFAULT_SETTINGS :: Rep_Lag_Compensation_Settings {
	history_ticks = REP_LAG_DEFAULT_HISTORY_TICKS,
}

Rep_Lag_Sample :: struct {
	entity: ECS.Entity,
	local:  ECS.Transform_Local,
}

Rep_Lag_Snapshot :: struct {
	tick:    u64,
	samples: [dynamic]Rep_Lag_Sample,
}

Rep_Lag_Compensation :: struct {
	allocator: runtime.Allocator,
	world:     ^ECS.World,
	settings:  Rep_Lag_Compensation_Settings,
	history:   [dynamic]Rep_Lag_Snapshot,
	has_tick:  bool,
	last_tick: u64,
}

@(private = "file")
Rep_Lag_Saved_Transform :: struct {
	entity: ECS.Entity,
	local:  ECS.Transform_Local,
	dirty:  bool,
	applied: ECS.Transform_Local,
}

Rep_Lag_Trace_Result :: struct {
	hit:           ECS.Entity,
	hit_transform: ECS.Transform_Local,
	tested:        int,
}

rep_lag_compensation_init :: proc(
	comp: ^Rep_Lag_Compensation,
	world: ^ECS.World,
	settings: Rep_Lag_Compensation_Settings = REP_LAG_COMPENSATION_DEFAULT_SETTINGS,
	allocator := context.allocator,
) -> bool {
	if comp == nil || world == nil do return false
	if allocator.procedure != nil && comp.allocator.procedure != nil do return false
	comp^ = {}
	comp.allocator = allocator
	comp.world = world
	comp.settings = settings
	if comp.settings.history_ticks == 0 {
		comp.settings.history_ticks = REP_LAG_DEFAULT_HISTORY_TICKS
	}
	comp.history = make([dynamic]Rep_Lag_Snapshot, 0, comp.settings.history_ticks, allocator)
	return true
}

rep_lag_compensation_destroy :: proc(comp: ^Rep_Lag_Compensation) {
	if comp == nil do return
	for &snapshot in comp.history {
		delete(snapshot.samples)
	}
	delete(comp.history)
	comp^ = {}
}

rep_lag_compensation_oldest_tick :: proc(comp: ^Rep_Lag_Compensation) -> (tick: u64, ok: bool) {
	if comp == nil || len(comp.history) == 0 do return 0, false
	return comp.history[0].tick, true
}

rep_lag_compensation_latest_tick :: proc(comp: ^Rep_Lag_Compensation) -> (tick: u64, ok: bool) {
	if comp == nil || len(comp.history) == 0 do return 0, false
	return comp.history[len(comp.history) - 1].tick, true
}

rep_lag_interpolation_tick :: proc(
	server_tick: u64,
	latency_ticks: f32,
	interpolation_delay_ticks: f32,
) -> f32 {
	rewind := latency_ticks + interpolation_delay_ticks
	if math.is_nan(rewind) || rewind < 0 do rewind = 0
	return max(f32(0), f32(server_tick) - rewind)
}

// rep_lag_compensation_record captures the current transforms at `tick`. Ticks
// must advance monotonically; old snapshots are recycled at the history cap.
rep_lag_compensation_record :: proc(comp: ^Rep_Lag_Compensation, tick: u64) -> bool {
	if comp == nil || comp.world == nil do return false
	if comp.has_tick && tick <= comp.last_tick do return false
	tables := ECS.world_builtin_tables(comp.world)
	if tables == nil do return false

	snapshot: Rep_Lag_Snapshot
	reused := false
	if len(comp.history) >= int(comp.settings.history_ticks) {
		snapshot = comp.history[0]
		copy(comp.history[:], comp.history[1:])
		pop(&comp.history)
		clear(&snapshot.samples)
		reused = true
	}
	if !reused {
		snapshot.samples = make(
			[dynamic]Rep_Lag_Sample, 0, len(ode.table__slice(&tables.transform)), comp.allocator,
		)
	}
	snapshot.tick = tick
	entities := ode.table__entities_slice(&tables.transform)
	rows := ode.table__slice(&tables.transform)
	count := min(len(entities), len(rows))
	for i in 0 ..< count {
		if entities[i] == ECS.ENTITY_INVALID do continue
		append(&snapshot.samples, Rep_Lag_Sample {
			entity = entities[i],
			local  = rows[i].local,
		})
	}
	append(&comp.history, snapshot)
	comp.has_tick = true
	comp.last_tick = tick
	return true
}

@(private = "file")
rep_lag_interp_quat :: proc(a, b: quaternion128, t: f32) -> quaternion128 {
	dot := a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w
	bs := b
	if dot < 0 {
		bs = quaternion(w = -b.w, x = -b.x, y = -b.y, z = -b.z)
	}
	q := quaternion(
		w = a.w + (bs.w - a.w) * t,
		x = a.x + (bs.x - a.x) * t,
		y = a.y + (bs.y - a.y) * t,
		z = a.z + (bs.z - a.z) * t,
	)
	length := math.sqrt(q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w)
	if length <= 1e-8 do return bs
	return quaternion(w = q.w / length, x = q.x / length, y = q.y / length, z = q.z / length)
}

@(private = "file")
rep_lag_interpolate_local :: proc(
	a, b: ECS.Transform_Local,
	t: f32,
) -> ECS.Transform_Local {
	return ECS.Transform_Local {
		position = mth.Vec3 {
			a.position.x + (b.position.x - a.position.x) * t,
			a.position.y + (b.position.y - a.position.y) * t,
			a.position.z + (b.position.z - a.position.z) * t,
		},
		rotation = rep_lag_interp_quat(a.rotation, b.rotation, t),
		scale = mth.Vec3 {
			a.scale.x + (b.scale.x - a.scale.x) * t,
			a.scale.y + (b.scale.y - a.scale.y) * t,
			a.scale.z + (b.scale.z - a.scale.z) * t,
		},
	}
}

@(private = "file")
rep_lag_find_sample :: proc(snapshot: ^Rep_Lag_Snapshot, entity: ECS.Entity) -> ^Rep_Lag_Sample {
	if snapshot == nil do return nil
	for &sample in snapshot.samples {
		if sample.entity == entity do return &sample
	}
	return nil
}

@(private = "file")
rep_lag_bracket :: proc(
	comp: ^Rep_Lag_Compensation,
	target_tick: f32,
) -> (lo, hi: int, alpha: f32, ok: bool) {
	if comp == nil || len(comp.history) == 0 do return 0, 0, 0, false
	if target_tick != target_tick || math.is_inf(target_tick) do return 0, 0, 0, false
	oldest := f32(comp.history[0].tick)
	newest := f32(comp.history[len(comp.history) - 1].tick)
	if target_tick < oldest || target_tick > newest do return 0, 0, 0, false
	if target_tick == newest do return len(comp.history) - 1, len(comp.history) - 1, 0, true
	for i in 0 ..< len(comp.history) - 1 {
		a := f32(comp.history[i].tick)
		b := f32(comp.history[i + 1].tick)
		if target_tick < a || target_tick > b do continue
		span := b - a
		t := f32(0)
		if span > 0 do t = (target_tick - a) / span
		return i, i + 1, t, true
	}
	return 0, 0, 0, false
}

// rep_lag_compensation_trace rewinds other entities to `target_tick`, invokes
// `trace` on each historical pose (stopping at the first true result), then
// restores every transform and optional physics snapshot.
rep_lag_compensation_trace :: proc(
	comp: ^Rep_Lag_Compensation,
	target_tick: f32,
	exclude_entity: ECS.Entity,
	trace: Rep_Lag_Trace_Proc,
	trace_data: rawptr = nil,
) -> (result: Rep_Lag_Trace_Result, err: Rep_Lag_Error) {
	if comp == nil || comp.world == nil || trace == nil do return {}, .Bad_Input
	if len(comp.history) == 0 do return {}, .No_History
	lo_index, hi_index, alpha, bracket_ok := rep_lag_bracket(comp, target_tick)
	if !bracket_ok do return {}, .Out_Of_Range
	result.hit = ECS.ENTITY_INVALID

	physics_snapshot := Core.PHYSICS_SNAPSHOT_HANDLE_INVALID
	if comp.settings.use_physics_snapshot {
		handle, capture_result := Core.engine_physics_world_snapshot_capture()
		if capture_result.error == .None {
			physics_snapshot = handle
		}
	}
	defer {
		if physics_snapshot != Core.PHYSICS_SNAPSHOT_HANDLE_INVALID {
			_ = Core.engine_physics_world_snapshot_restore(physics_snapshot)
			_ = Core.engine_physics_world_snapshot_destroy(physics_snapshot)
		}
	}

	tables := ECS.world_builtin_tables(comp.world)
	if tables == nil do return result, .Bad_Input
	lo := &comp.history[lo_index]
	hi := &comp.history[hi_index]
	saved := make([dynamic]Rep_Lag_Saved_Transform, 0, len(lo.samples), comp.allocator)
	defer delete(saved)

	for i in 0 ..< len(lo.samples) {
		sample := lo.samples[i]
		if sample.entity == exclude_entity do continue
		transform := ode.table__get_component_by_entity(&tables.transform, sample.entity)
		if transform == nil do continue
		interpolated := sample.local
		if lo_index != hi_index {
			if other := rep_lag_find_sample(hi, sample.entity); other != nil {
				interpolated = rep_lag_interpolate_local(sample.local, other.local, alpha)
			}
		}
		append(&saved, Rep_Lag_Saved_Transform {
			entity  = sample.entity,
			local   = transform.local,
			dirty   = transform.dirty,
			applied = interpolated,
		})
		transform.local = interpolated
		transform.dirty = true
		if comp.settings.apply != nil {
			comp.settings.apply(sample.entity, interpolated, comp.settings.apply_data)
		}
	}

	for saved_transform in saved {
		result.tested += 1
		if trace(saved_transform.entity, saved_transform.applied, trace_data) {
			result.hit = saved_transform.entity
			result.hit_transform = saved_transform.applied
			break
		}
	}

	for i := len(saved) - 1; i >= 0; i -= 1 {
		saved_transform := saved[i]
		transform := ode.table__get_component_by_entity(&tables.transform, saved_transform.entity)
		if transform == nil do continue
		transform.local = saved_transform.local
		transform.dirty = saved_transform.dirty
		if comp.settings.apply != nil {
			comp.settings.apply(saved_transform.entity, saved_transform.local, comp.settings.apply_data)
		}
	}
	return result, .None
}
