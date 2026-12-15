// BF_REP/Quantization.odin
//
// Wire quantization with documented error budgets. Every helper returns a
// fixed-width value plus the maximum error the receiver can observe, and the
// generic field wrapper falls back to raw bits only when a requested tolerance
// is tighter than the quantized step.

package BF_REP

import "core:math"
import mth "../../Core/BF_Math"

REP_POSITION_STEPS :: 65535

Rep_Quantized_Vec3 :: struct {
	x, y, z: u16,
}

rep_quantize_position :: proc(v, min, max: mth.Vec3) -> Rep_Quantized_Vec3 {
	return {
		rep_quantize_axis(v.x, min.x, max.x),
		rep_quantize_axis(v.y, min.y, max.y),
		rep_quantize_axis(v.z, min.z, max.z),
	}
}

rep_dequantize_position :: proc(q: Rep_Quantized_Vec3, min, max: mth.Vec3) -> mth.Vec3 {
	return {
		rep_dequantize_axis(q.x, min.x, max.x),
		rep_dequantize_axis(q.y, min.y, max.y),
		rep_dequantize_axis(q.z, min.z, max.z),
	}
}

// rep_position_error is the maximum per-axis error after a round trip.
rep_position_error :: proc(lo, hi: mth.Vec3) -> f32 {
	extent := max(hi.x - lo.x, max(hi.y - lo.y, hi.z - lo.z))
	if extent <= 0 do return 0
	return extent * 0.5 / f32(REP_POSITION_STEPS)
}

@(private = "file")
rep_quantize_axis :: proc(value, min, max: f32) -> u16 {
	extent := max - min
	if extent <= 0 do return 0
	if math.is_nan(value) do return 0
	if value <= min do return 0
	if value >= max do return u16(REP_POSITION_STEPS)
	t := math.clamp((value - min) / extent, 0, 1)
	return u16(math.round(t * f32(REP_POSITION_STEPS)))
}

@(private = "file")
rep_dequantize_axis :: proc(q: u16, min, max: f32) -> f32 {
	extent := max - min
	if extent <= 0 do return min
	return min + f32(q) / f32(REP_POSITION_STEPS) * extent
}

// ================================
// SMALLEST-THREE QUATERNIONS
// ================================

REP_QUAT_COMPONENT_STEPS :: 1023
REP_QUAT_COMPONENT_MASK :: u32(1023)
// Conservative component error. The two stored high bits select the omitted
// component; the other three carry 10 bits each over [-1/sqrt2, 1/sqrt2].
REP_QUAT_QUANT_MAX_ERROR :: 0.002

Rep_Quantized_Quat :: struct {
	packed: u32,
}

@(private = "file")
REP_INV_SQRT2 :: f32(0.7071067811865476)
@(private = "file")
REP_SQRT2 :: f32(1.4142135623730951)

rep_quantize_rotation :: proc(q: quaternion128) -> Rep_Quantized_Quat {
	v := [4]f32{q.x, q.y, q.z, q.w}
	length := math.sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2] + v[3] * v[3])
	if math.is_nan(length) || math.is_inf(length) || length <= 1e-8 {
		return Rep_Quantized_Quat{packed = 0}
	}
	for i in 0 ..< 4 do v[i] /= length

	largest := 0
	for i in 1 ..< 4 {
		if abs(v[i]) > abs(v[largest]) do largest = i
	}
	// Force the omitted component positive so decode can reconstruct it.
	if v[largest] < 0 {
		for i in 0 ..< 4 do v[i] = -v[i]
	}

	packed := u32(largest)
	shift := u32(2)
	for i in 0 ..< 4 {
		if i == largest do continue
		// Normalise the stored component from [-1/sqrt2, 1/sqrt2] to [0, 1].
		t := math.clamp((v[i] * REP_SQRT2 + 1) * 0.5, 0, 1)
		u := u32(math.round(t * f32(REP_QUAT_COMPONENT_STEPS)))
		packed |= u << shift
		shift += 10
	}
	return Rep_Quantized_Quat{packed = packed}
}

rep_dequantize_rotation :: proc(q: Rep_Quantized_Quat) -> quaternion128 {
	largest := int(q.packed & 3)
	v: [4]f32
	sum: f32
	shift := u32(2)
	for i in 0 ..< 4 {
		if i == largest do continue
		u := (q.packed >> shift) & REP_QUAT_COMPONENT_MASK
		t := f32(u) / f32(REP_QUAT_COMPONENT_STEPS)
		c := (t * 2 - 1) * REP_INV_SQRT2
		v[i] = c
		sum += c * c
		shift += 10
	}
	v[largest] = math.sqrt(max(0, 1 - sum))
	return quaternion(w = v[3], x = v[0], y = v[1], z = v[2])
}

// ================================
// BOUNDED SCALARS
// ================================

// rep_quantize_u16 maps a scalar in [min, max] to a u16, used for health and
// other bounded values.
rep_quantize_u16 :: proc(value, min, max: f32) -> u16 {
	if max <= min do return 0
	if math.is_nan(value) do return 0
	if value <= min do return 0
	if value >= max do return u16(REP_POSITION_STEPS)
	t := math.clamp((value - min) / (max - min), 0, 1)
	return u16(math.round(t * f32(REP_POSITION_STEPS)))
}

rep_dequantize_u16 :: proc(q: u16, min, max: f32) -> f32 {
	if max <= min do return min
	return min + f32(q) / f32(REP_POSITION_STEPS) * (max - min)
}

rep_u16_error :: proc(min, max: f32) -> f32 {
	if max <= min do return 0
	return (max - min) * 0.5 / f32(REP_POSITION_STEPS)
}

// ================================
// RAW FALLBACK
// ================================

REP_FIELD_RAW_BIT :: u32(0x8000_0000)
REP_FIELD_VALUE_MASK :: u32(0x7FFF_FFFF)

Rep_Quantized_Field :: struct {
	value: u32,
}

// rep_quantize_field stores a u16 quantization, or the raw f32 bits when the
// requested tolerance is tighter than the quantized step.
rep_quantize_field :: proc(value, min, max, tolerance: f32) -> Rep_Quantized_Field {
	step_error := rep_u16_error(min, max)
	if tolerance > 0 && step_error > tolerance {
		return Rep_Quantized_Field{value = transmute(u32)value | REP_FIELD_RAW_BIT}
	}
	return Rep_Quantized_Field{value = u32(rep_quantize_u16(value, min, max))}
}

rep_dequantize_field :: proc(field: Rep_Quantized_Field, min, max: f32) -> f32 {
	if field.value & REP_FIELD_RAW_BIT != 0 {
		return transmute(f32)(field.value & REP_FIELD_VALUE_MASK)
	}
	return rep_dequantize_u16(u16(field.value), min, max)
}
