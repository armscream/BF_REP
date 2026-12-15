// BF_REP/Wire.odin
//
// Compact wire encoding for replication control packets, chunk subscription
// messages and component delta packets. BF_ENet carries these blobs on its
// reliable-ordered (control/snapshot/component packets) and
// unreliable-sequenced (chunk deltas) channels.

package BF_REP

import "core:mem"
import ECS "../BF_ECS"
import mth "../../Core/BF_Math"

REP_WIRE_VERSION :: u8(3)

Rep_Wire_Kind :: enum u8 {
	Chunk_Request   = 1,
	Chunk_Ack       = 2,
	Chunk_Message   = 3,
	Rep_Packet      = 4,
	Interest_Update = 5,
	Input_Packet    = 6,
}

Rep_Wire_Interest :: struct {
	position: mth.Vec3,
	radius:   f32,
}

@(private = "file")
Rep_Wire_Reader :: struct {
	data:   []u8,
	offset: int,
}

@(private = "file")
rep_wire_put_u8 :: proc(out: ^[dynamic]u8, value: u8) {
	append(out, value)
}

@(private = "file")
rep_wire_put_bytes :: proc(out: ^[dynamic]u8, data: []u8) {
	if len(data) == 0 do return
	start := len(out)
	resize(out, start + len(data))
	copy(out^[start:], data)
}

@(private = "file")
rep_wire_put_u16 :: proc(out: ^[dynamic]u8, value: u16) {
	bytes: [2]u8
	bytes[0] = u8(value)
	bytes[1] = u8(value >> 8)
	rep_wire_put_bytes(out, bytes[:])
}

@(private = "file")
rep_wire_put_u32 :: proc(out: ^[dynamic]u8, value: u32) {
	bytes: [4]u8
	for i in 0 ..< 4 do bytes[i] = u8(value >> (u32(i) * 8))
	rep_wire_put_bytes(out, bytes[:])
}

@(private = "file")
rep_wire_put_u64 :: proc(out: ^[dynamic]u8, value: u64) {
	bytes: [8]u8
	for i in 0 ..< 8 do bytes[i] = u8(value >> (u64(i) * 8))
	rep_wire_put_bytes(out, bytes[:])
}

@(private = "file")
rep_wire_put_f32 :: proc(out: ^[dynamic]u8, value: f32) {
	rep_wire_put_u32(out, transmute(u32)value)
}

@(private = "file")
rep_wire_put_vec3 :: proc(out: ^[dynamic]u8, value: mth.Vec3) {
	rep_wire_put_f32(out, value.x)
	rep_wire_put_f32(out, value.y)
	rep_wire_put_f32(out, value.z)
}

@(private = "file")
rep_wire_read_bytes :: proc(reader: ^Rep_Wire_Reader, count: int) -> ([]u8, bool) {
	if reader == nil || count < 0 || reader.offset + count > len(reader.data) {
		return nil, false
	}
	start := reader.offset
	reader.offset += count
	return reader.data[start:reader.offset], true
}

@(private = "file")
rep_wire_read_u8 :: proc(reader: ^Rep_Wire_Reader) -> (u8, bool) {
	bytes, ok := rep_wire_read_bytes(reader, 1)
	if !ok do return 0, false
	return bytes[0], true
}

@(private = "file")
rep_wire_read_u16 :: proc(reader: ^Rep_Wire_Reader) -> (u16, bool) {
	bytes, ok := rep_wire_read_bytes(reader, 2)
	if !ok do return 0, false
	return u16(bytes[0]) | (u16(bytes[1]) << 8), true
}

@(private = "file")
rep_wire_read_u32 :: proc(reader: ^Rep_Wire_Reader) -> (u32, bool) {
	bytes, ok := rep_wire_read_bytes(reader, 4)
	if !ok do return 0, false
	value: u32
	for i in 0 ..< 4 do value |= u32(bytes[i]) << (u32(i) * 8)
	return value, true
}

@(private = "file")
rep_wire_read_u64 :: proc(reader: ^Rep_Wire_Reader) -> (u64, bool) {
	bytes, ok := rep_wire_read_bytes(reader, 8)
	if !ok do return 0, false
	value: u64
	for i in 0 ..< 8 do value |= u64(bytes[i]) << (u64(i) * 8)
	return value, true
}

@(private = "file")
rep_wire_read_i32 :: proc(reader: ^Rep_Wire_Reader) -> (i32, bool) {
	value, ok := rep_wire_read_u32(reader)
	if !ok do return 0, false
	return i32(value), true
}

@(private = "file")
rep_wire_read_f32 :: proc(reader: ^Rep_Wire_Reader) -> (f32, bool) {
	value, ok := rep_wire_read_u32(reader)
	if !ok do return 0, false
	return transmute(f32)value, true
}

@(private = "file")
rep_wire_read_vec3 :: proc(reader: ^Rep_Wire_Reader) -> (mth.Vec3, bool) {
	x, ok_x := rep_wire_read_f32(reader)
	if !ok_x do return {}, false
	y, ok_y := rep_wire_read_f32(reader)
	if !ok_y do return {}, false
	z, ok_z := rep_wire_read_f32(reader)
	if !ok_z do return {}, false
	return mth.Vec3{x, y, z}, true
}

@(private = "file")
rep_wire_begin :: proc(out: ^[dynamic]u8, kind: Rep_Wire_Kind) {
	clear(out)
	append(out, REP_WIRE_VERSION)
	append(out, u8(kind))
}

@(private = "file")
rep_wire_finish :: proc(reader: ^Rep_Wire_Reader) -> bool {
	return reader != nil && reader.offset == len(reader.data)
}

// rep_wire_read_kind validates the version and message kind and positions a
// reader at the first payload byte.
@(private = "file")
rep_wire_begin_read :: proc(data: []u8) -> (kind: Rep_Wire_Kind, reader: Rep_Wire_Reader, ok: bool) {
	if len(data) < 2 || data[0] != REP_WIRE_VERSION do return .Chunk_Request, {}, false
	raw_kind := data[1]
	if raw_kind < u8(Rep_Wire_Kind.Chunk_Request) ||
	   raw_kind > u8(Rep_Wire_Kind.Input_Packet) {
		return .Chunk_Request, {}, false
	}
	reader = Rep_Wire_Reader{data = data, offset = 2}
	return Rep_Wire_Kind(raw_kind), reader, true
}

rep_wire_kind :: proc(data: []u8) -> (kind: Rep_Wire_Kind, ok: bool) {
	parsed, _, valid := rep_wire_begin_read(data)
	return parsed, valid
}

// ============================================================================
// Chunk requests / acks / interest
// ============================================================================

MAX_REP_WIRE_LIST :: 4096

rep_wire_encode_chunk_request :: proc(request: ^Chunk_Request, out: ^[dynamic]u8) -> bool {
	if request == nil || out == nil do return false
	rep_wire_begin(out, .Chunk_Request)
	rep_wire_put_u64(out, request.seq)

	rep_wire_put_u32(out, u32(len(request.chunks)))
	for chunk in request.chunks do rep_wire_put_u64(out, u64(chunk))
	rep_wire_put_u32(out, u32(len(request.epoch_hints)))
	for epoch in request.epoch_hints do rep_wire_put_u64(out, u64(epoch))
	rep_wire_put_u32(out, u32(len(request.release)))
	for chunk in request.release do rep_wire_put_u64(out, u64(chunk))
	return true
}

rep_wire_free_chunk_request :: proc(request: ^Chunk_Request, allocator := context.allocator) {
	if request == nil do return
	if request.chunks != nil do delete(request.chunks, allocator)
	if request.epoch_hints != nil do delete(request.epoch_hints, allocator)
	if request.release != nil do delete(request.release, allocator)
	request^ = {}
}

rep_wire_decode_chunk_request :: proc(
	data: []u8,
	out: ^Chunk_Request,
	allocator := context.allocator,
) -> bool {
	if out == nil do return false
	out^ = {}
	kind, reader, ok := rep_wire_begin_read(data)
	if !ok || kind != .Chunk_Request do return false
	r := reader

	seq, ok_seq := rep_wire_read_u64(&r)
	if !ok_seq do return false
	out.seq = seq

	chunk_count, ok_chunks := rep_wire_read_u32(&r)
	if !ok_chunks || chunk_count > MAX_REP_WIRE_LIST do return false
	if r.offset + int(chunk_count) * 8 > len(r.data) do return false
	if chunk_count > 0 {
		out.chunks = make([]ECS.Chunk_ID, int(chunk_count), allocator)
		for i in 0 ..< int(chunk_count) {
			value, value_ok := rep_wire_read_u64(&r)
			if !value_ok {
				rep_wire_free_chunk_request(out, allocator)
				return false
			}
			out.chunks[i] = ECS.Chunk_ID(value)
		}
	}

	hint_count, ok_hints := rep_wire_read_u32(&r)
	if !ok_hints || hint_count > MAX_REP_WIRE_LIST {
		rep_wire_free_chunk_request(out, allocator)
		return false
	}
	if r.offset + int(hint_count) * 8 > len(r.data) {
		rep_wire_free_chunk_request(out, allocator)
		return false
	}
	if hint_count > 0 {
		out.epoch_hints = make([]ECS.Chunk_Epoch, int(hint_count), allocator)
		for i in 0 ..< int(hint_count) {
			value, value_ok := rep_wire_read_u64(&r)
			if !value_ok {
				rep_wire_free_chunk_request(out, allocator)
				return false
			}
			out.epoch_hints[i] = ECS.Chunk_Epoch(value)
		}
	}

	release_count, ok_release := rep_wire_read_u32(&r)
	if !ok_release || release_count > MAX_REP_WIRE_LIST {
		rep_wire_free_chunk_request(out, allocator)
		return false
	}
	if r.offset + int(release_count) * 8 > len(r.data) {
		rep_wire_free_chunk_request(out, allocator)
		return false
	}
	if release_count > 0 {
		out.release = make([]ECS.Chunk_ID, int(release_count), allocator)
		for i in 0 ..< int(release_count) {
			value, value_ok := rep_wire_read_u64(&r)
			if !value_ok {
				rep_wire_free_chunk_request(out, allocator)
				return false
			}
			out.release[i] = ECS.Chunk_ID(value)
		}
	}

	if !rep_wire_finish(&r) {
		rep_wire_free_chunk_request(out, allocator)
		return false
	}
	return true
}

rep_wire_encode_chunk_ack :: proc(chunk: ECS.Chunk_ID, seq: u64, out: ^[dynamic]u8) -> bool {
	if out == nil do return false
	rep_wire_begin(out, .Chunk_Ack)
	rep_wire_put_u64(out, u64(chunk))
	rep_wire_put_u64(out, seq)
	return true
}

rep_wire_decode_chunk_ack :: proc(
	data: []u8,
) -> (chunk: ECS.Chunk_ID, seq: u64, ok: bool) {
	kind, reader, valid := rep_wire_begin_read(data)
	if !valid || kind != .Chunk_Ack do return ECS.CHUNK_INVALID, 0, false
	r := reader
	chunk_value, ok_chunk := rep_wire_read_u64(&r)
	if !ok_chunk do return ECS.CHUNK_INVALID, 0, false
	seq_value, ok_seq := rep_wire_read_u64(&r)
	if !ok_seq || !rep_wire_finish(&r) do return ECS.CHUNK_INVALID, 0, false
	return ECS.Chunk_ID(chunk_value), seq_value, true
}

rep_wire_encode_interest :: proc(
	position: mth.Vec3,
	radius: f32,
	out: ^[dynamic]u8,
) -> bool {
	if out == nil do return false
	rep_wire_begin(out, .Interest_Update)
	rep_wire_put_vec3(out, position)
	rep_wire_put_f32(out, radius)
	return true
}

rep_wire_decode_interest :: proc(data: []u8) -> (interest: Rep_Wire_Interest, ok: bool) {
	kind, reader, valid := rep_wire_begin_read(data)
	if !valid || kind != .Interest_Update do return {}, false
	r := reader
	position, ok_pos := rep_wire_read_vec3(&r)
	if !ok_pos do return {}, false
	radius, ok_radius := rep_wire_read_f32(&r)
	if !ok_radius || !rep_wire_finish(&r) do return {}, false
	return Rep_Wire_Interest{position = position, radius = radius}, true
}

// ============================================================================
// Chunk server messages
// ============================================================================

rep_wire_encode_chunk_message :: proc(
	message: ^Chunk_Server_Message,
	out: ^[dynamic]u8,
) -> bool {
	if message == nil || out == nil do return false
	if u8(message.kind) > u8(Chunk_Server_Message_Kind.TerrainCheckpoint) do return false
	rep_wire_begin(out, .Chunk_Message)
	rep_wire_put_u8(out, u8(message.kind))
	rep_wire_put_u64(out, u64(message.chunk))
	rep_wire_put_u64(out, u64(message.epoch))
	rep_wire_put_u64(out, message.seq)
	rep_wire_put_u64(out, message.baseline_seq)
	rep_wire_put_u64(out, message.hash)
	rep_wire_put_u32(out, message.page)
	rep_wire_put_u32(out, message.pages)
	rep_wire_put_u32(out, message.entity_count)
	rep_wire_put_u32(out, message.record_count)
	rep_wire_put_u32(out, message.byte_size)
	rep_wire_put_u8(out, u8(message.deny_reason))
	rep_wire_put_u32(out, u32(len(message.bytes)))
	rep_wire_put_bytes(out, message.bytes)
	return true
}

rep_wire_free_chunk_message :: proc(
	message: ^Chunk_Server_Message,
	allocator := context.allocator,
) {
	if message == nil do return
	if message.bytes != nil do delete(message.bytes, allocator)
	message^ = {}
}

rep_wire_decode_chunk_message :: proc(
	data: []u8,
	out: ^Chunk_Server_Message,
	allocator := context.allocator,
) -> bool {
	if out == nil do return false
	out^ = {}
	kind, reader, ok := rep_wire_begin_read(data)
	if !ok || kind != .Chunk_Message do return false
	r := reader

	raw_kind, ok_kind := rep_wire_read_u8(&r)
	if !ok_kind || raw_kind > u8(Chunk_Server_Message_Kind.TerrainCheckpoint) do return false
	chunk, ok_chunk := rep_wire_read_u64(&r)
	if !ok_chunk do return false
	epoch, ok_epoch := rep_wire_read_u64(&r)
	if !ok_epoch do return false
	seq, ok_seq := rep_wire_read_u64(&r)
	if !ok_seq do return false
	baseline_seq, ok_baseline := rep_wire_read_u64(&r)
	if !ok_baseline do return false
	hash, ok_hash := rep_wire_read_u64(&r)
	if !ok_hash do return false
	page, ok_page := rep_wire_read_u32(&r)
	if !ok_page do return false
	pages, ok_pages := rep_wire_read_u32(&r)
	if !ok_pages do return false
	entity_count, ok_entities := rep_wire_read_u32(&r)
	if !ok_entities do return false
	record_count, ok_records := rep_wire_read_u32(&r)
	if !ok_records do return false
	byte_size, ok_bytes := rep_wire_read_u32(&r)
	if !ok_bytes do return false
	deny_reason, ok_deny := rep_wire_read_u8(&r)
	if !ok_deny || deny_reason > u8(Chunk_Deny_Reason.Rate_Limited) do return false
	payload_size, ok_size := rep_wire_read_u32(&r)
	if !ok_size do return false
	if int(payload_size) < 0 || int(payload_size) > len(r.data) - r.offset do return false
	payload, ok_payload := rep_wire_read_bytes(&r, int(payload_size))
	if !ok_payload do return false
	if !rep_wire_finish(&r) do return false

	bytes: []u8
	if payload_size > 0 {
		bytes = make([]u8, int(payload_size), allocator)
		mem.copy(raw_data(bytes), raw_data(payload), int(payload_size))
	}
	out^ = Chunk_Server_Message{
		client       = CLIENT_SERVER,
		kind         = Chunk_Server_Message_Kind(raw_kind),
		chunk        = ECS.Chunk_ID(chunk),
		epoch        = ECS.Chunk_Epoch(epoch),
		seq          = seq,
		baseline_seq = baseline_seq,
		hash         = hash,
		page         = page,
		pages        = pages,
		entity_count = entity_count,
		record_count = record_count,
		byte_size    = byte_size,
		deny_reason  = Chunk_Deny_Reason(deny_reason),
		bytes        = bytes,
	}
	return true
}

// ============================================================================
// Client input packets
// ============================================================================

rep_wire_encode_input_packet :: proc(packet: ^Rep_Input_Packet, out: ^[dynamic]u8) -> bool {
	if packet == nil || out == nil do return false
	if !rep_input_packet_valid(packet) do return false
	if packet.entity.ix < -2_147_483_648 || packet.entity.ix > 2_147_483_647 do return false
	if uint(packet.entity.gen) > 0xFFFF_FFFF do return false
	rep_wire_begin(out, .Input_Packet)
	rep_wire_put_u32(out, u32(i32(packet.entity.ix)))
	rep_wire_put_u32(out, u32(packet.entity.gen))
	rep_wire_put_u8(out, packet.count)
	for i in 0 ..< int(packet.count) {
		cmd := packet.commands[i]
		rep_wire_put_u64(out, cmd.seq)
		rep_wire_put_u16(out, transmute(u16)cmd.move_x)
		rep_wire_put_u16(out, transmute(u16)cmd.move_z)
		rep_wire_put_u16(out, cmd.yaw)
		rep_wire_put_u16(out, cmd.buttons)
	}
	return true
}

rep_wire_decode_input_packet :: proc(data: []u8, out: ^Rep_Input_Packet) -> bool {
	if out == nil do return false
	out^ = {}
	kind, reader, ok := rep_wire_begin_read(data)
	if !ok || kind != .Input_Packet do return false
	r := reader
	nx, ok_ix := rep_wire_read_i32(&r)
	if !ok_ix do return false
	gen, ok_gen := rep_wire_read_u32(&r)
	if !ok_gen do return false
	count, ok_count := rep_wire_read_u8(&r)
	if !ok_count || count == 0 || int(count) > REP_INPUT_HISTORY_MAX do return false
	out.entity = ECS.Entity{ix = int(nx), gen = uint(gen)}
	out.count = count
	for i in 0 ..< int(count) {
		seq, ok_seq := rep_wire_read_u64(&r)
		if !ok_seq do return false
		mx, ok_x := rep_wire_read_u16(&r)
		if !ok_x do return false
		mz, ok_z := rep_wire_read_u16(&r)
		if !ok_z do return false
		yaw, ok_yaw := rep_wire_read_u16(&r)
		if !ok_yaw do return false
		buttons, ok_buttons := rep_wire_read_u16(&r)
		if !ok_buttons do return false
		out.commands[i] = Rep_Input_Command {
			seq     = seq,
			move_x  = transmute(i16)mx,
			move_z  = transmute(i16)mz,
			yaw     = yaw,
			buttons = buttons,
		}
	}
	if !rep_wire_finish(&r) do return false
	if !rep_input_packet_valid(out) {
		out^ = {}
		return false
	}
	return true
}

// ============================================================================
// Component replication packets
// ============================================================================

REP_WIRE_RECORD_FIXED_BYTES :: 24

rep_wire_encode_rep_packet :: proc(packet: ^Rep_Packet, out: ^[dynamic]u8) -> bool {
	if packet == nil || out == nil do return false
	rep_wire_begin(out, .Rep_Packet)
	rep_wire_put_u32(out, u32(len(packet.records)))
	for record in packet.records {
		if record.offset < 0 || record.length < 0 do return false
		if record.offset + record.length > len(packet.bytes) do return false
		if record.entity.ix < -2_147_483_648 || record.entity.ix > 2_147_483_647 {
			return false
		}
		if uint(record.entity.gen) > 0xFFFF_FFFF do return false
		rep_wire_put_u32(out, u32(i32(record.entity.ix)))
		rep_wire_put_u32(out, u32(record.entity.gen))
		rep_wire_put_u32(out, u32(record.component))
		rep_wire_put_u64(out, u64(record.revision))
		rep_wire_put_u32(out, u32(record.length))
		rep_wire_put_bytes(out, packet.bytes[record.offset:record.offset + record.length])
	}
	rep_wire_put_u32(out, u32(len(packet.prediction_records)))
	for record in packet.prediction_records {
		if record.entity.ix < -2_147_483_648 || record.entity.ix > 2_147_483_647 {
			return false
		}
		if uint(record.entity.gen) > 0xFFFF_FFFF do return false
		rep_wire_put_u32(out, u32(i32(record.entity.ix)))
		rep_wire_put_u32(out, u32(record.entity.gen))
		rep_wire_put_u64(out, record.last_input_seq)
		rep_wire_put_u16(out, record.wire.position.x)
		rep_wire_put_u16(out, record.wire.position.y)
		rep_wire_put_u16(out, record.wire.position.z)
		rep_wire_put_u16(out, record.wire.velocity.x)
		rep_wire_put_u16(out, record.wire.velocity.y)
		rep_wire_put_u16(out, record.wire.velocity.z)
		rep_wire_put_u16(out, record.wire.yaw)
		rep_wire_put_u16(out, record.wire.interact_count)
	}
	return true
}

rep_wire_decode_rep_packet :: proc(
	data: []u8,
	out: ^Rep_Packet,
	allocator := context.allocator,
) -> bool {
	if out == nil do return false
	out^ = {}
	kind, reader, ok := rep_wire_begin_read(data)
	if !ok || kind != .Rep_Packet do return false
	r := reader

	count, ok_count := rep_wire_read_u32(&r)
	if !ok_count do return false
	if int(count) * REP_WIRE_RECORD_FIXED_BYTES > len(r.data) - r.offset do return false
	if !rep_packet_init(out, allocator) do return false

	for i in 0 ..< int(count) {
		ix, ok_ix := rep_wire_read_i32(&r)
		if !ok_ix do break
		gen, ok_gen := rep_wire_read_u32(&r)
		if !ok_gen do break
		component, ok_component := rep_wire_read_u32(&r)
		if !ok_component do break
		revision, ok_revision := rep_wire_read_u64(&r)
		if !ok_revision do break
		length, ok_length := rep_wire_read_u32(&r)
		if !ok_length do break
		if int(length) > len(r.data) - r.offset do break
		payload, ok_payload := rep_wire_read_bytes(&r, int(length))
		if !ok_payload do break

		start := len(out.bytes)
		append(&out.bytes, ..payload)
		append(&out.records, Rep_Record{
			entity    = ECS.Entity{ix = int(ix), gen = uint(gen)},
			component = ECS.Component_ID(component),
			revision  = ECS.Component_Revision(revision),
			offset    = start,
			length    = len(payload),
		})
	}

	if len(out.records) != int(count) {
		rep_packet_destroy(out)
		return false
	}
	prediction_count, ok_prediction_count := rep_wire_read_u32(&r)
	if !ok_prediction_count {
		rep_packet_destroy(out)
		return false
	}
	// 8 (entity ix/gen) + 8 (seq) + 8 * 2 bytes of state.
	if int(prediction_count) * 32 > len(r.data) - r.offset {
		rep_packet_destroy(out)
		return false
	}
	for i in 0 ..< int(prediction_count) {
		ix, ok_ix := rep_wire_read_i32(&r)
		if !ok_ix do break
		gen, ok_gen := rep_wire_read_u32(&r)
		if !ok_gen do break
		seq, ok_seq := rep_wire_read_u64(&r)
		if !ok_seq do break
		px, ok_px := rep_wire_read_u16(&r)
		if !ok_px do break
		py, ok_py := rep_wire_read_u16(&r)
		if !ok_py do break
		pz, ok_pz := rep_wire_read_u16(&r)
		if !ok_pz do break
		vx, ok_vx := rep_wire_read_u16(&r)
		if !ok_vx do break
		vy, ok_vy := rep_wire_read_u16(&r)
		if !ok_vy do break
		vz, ok_vz := rep_wire_read_u16(&r)
		if !ok_vz do break
		yaw, ok_yaw := rep_wire_read_u16(&r)
		if !ok_yaw do break
		interact, ok_interact := rep_wire_read_u16(&r)
		if !ok_interact do break
		append(&out.prediction_records, Rep_Prediction_Record {
			entity         = ECS.Entity{ix = int(ix), gen = uint(gen)},
			last_input_seq = seq,
			wire = Rep_Prediction_Wire {
				position       = Rep_Quantized_Vec3{px, py, pz},
				velocity       = Rep_Quantized_Vec3{vx, vy, vz},
				yaw            = yaw,
				interact_count = interact,
			},
		})
	}
	if len(out.prediction_records) != int(prediction_count) || !rep_wire_finish(&r) {
		rep_packet_destroy(out)
		return false
	}
	return true
}

rep_wire_free_rep_packet :: proc(packet: ^Rep_Packet) {
	rep_packet_destroy(packet)
}

