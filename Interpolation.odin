// BF_REP/Interpolation.odin
//
// Client-side snapshot interpolation. Replicated remote entities update at the
// snapshot/delta cadence; the visual transform is evaluated between the two
// most recent authoritative samples instead of snapping. This is presentation
// state only; the ECS transform remains the authoritative receive-side value.

package BF_REP

import "base:runtime"
import "core:math"
import mth "../../Core/BF_Math"
import ECS "../BF_ECS"

Rep_Interpolation_Entry :: struct {
	entity:     ECS.Entity,
	from:       ECS.Transform_Local,
	to:         ECS.Transform_Local,
	start_tick: u64,
	end_tick:   u64,
	active:     bool,
}

Rep_Interpolator :: struct {
	allocator: runtime.Allocator,
	entries:   map[ECS.Entity]Rep_Interpolation_Entry,
}

rep_interpolator_init :: proc(
	interpolator: ^Rep_Interpolator,
	allocator := context.allocator,
) -> bool {
	if interpolator == nil do return false
	if interpolator.allocator.procedure != nil do return false
	interpolator.allocator = allocator
	interpolator.entries = make(map[ECS.Entity]Rep_Interpolation_Entry, allocator)
	return true
}

rep_interpolator_destroy :: proc(interpolator: ^Rep_Interpolator) {
	if interpolator == nil do return
	delete(interpolator.entries)
	interpolator^ = {}
}

// rep_interpolator_track arms interpolation from `from` at start_tick to `to`
// at end_tick. An existing in-flight segment is replaced; if end_tick <=
// start_tick the sample snaps to `to`.
rep_interpolator_track :: proc(
	interpolator: ^Rep_Interpolator,
	entity: ECS.Entity,
	from: ECS.Transform_Local,
	to: ECS.Transform_Local,
	start_tick: u64,
	end_tick: u64,
) -> bool {
	if interpolator == nil || entity == ECS.ENTITY_INVALID do return false
	if end_tick <= start_tick {
		interpolator.entries[entity] = Rep_Interpolation_Entry {
			entity = entity, from = to, to = to,
			start_tick = start_tick, end_tick = start_tick, active = true,
		}
		return true
	}
	interpolator.entries[entity] = Rep_Interpolation_Entry {
		entity     = entity,
		from       = from,
		to         = to,
		start_tick = start_tick,
		end_tick   = end_tick,
		active     = true,
	}
	return true
}

rep_interpolator_remove :: proc(interpolator: ^Rep_Interpolator, entity: ECS.Entity) {
	if interpolator == nil do return
	delete_key(&interpolator.entries, entity)
}

rep_interpolator_sample :: proc(
	interpolator: ^Rep_Interpolator,
	entity: ECS.Entity,
	tick: u64,
) -> (sample: ECS.Transform_Local, ok: bool) {
	if interpolator == nil do return {}, false
	entry, exists := interpolator.entries[entity]
	if !exists do return {}, false
	return rep_interpolate_transform(entry, tick), true
}

rep_interpolate_transform :: proc(entry: Rep_Interpolation_Entry, tick: u64) -> ECS.Transform_Local {
	if !entry.active do return entry.to
	if entry.end_tick <= entry.start_tick || tick >= entry.end_tick do return entry.to
	if tick <= entry.start_tick do return entry.from
	span := f32(entry.end_tick - entry.start_tick)
	t := f32(tick - entry.start_tick) / span
	return ECS.Transform_Local {
		position = mth.Vec3 {
			entry.from.position.x + (entry.to.position.x - entry.from.position.x) * t,
			entry.from.position.y + (entry.to.position.y - entry.from.position.y) * t,
			entry.from.position.z + (entry.to.position.z - entry.from.position.z) * t,
		},
		rotation = rep_interpolate_quaternion(entry.from.rotation, entry.to.rotation, t),
		scale    = mth.Vec3 {
			entry.from.scale.x + (entry.to.scale.x - entry.from.scale.x) * t,
			entry.from.scale.y + (entry.to.scale.y - entry.from.scale.y) * t,
			entry.from.scale.z + (entry.to.scale.z - entry.from.scale.z) * t,
		},
	}
}

@(private = "file")
rep_interpolate_quaternion :: proc(a, b: quaternion128, t: f32) -> quaternion128 {
	dot := a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w
	bs := b
	if dot < 0 {
		bs = quaternion(w = -b.w, x = -b.x, y = -b.y, z = -b.z)
	}
	// Normalized linear interpolation is smooth and avoids the slerp
	// singularity for the small per-snapshot rotations this layer sees.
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
