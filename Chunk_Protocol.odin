// BF_REP/Chunk_Protocol.odin
//
// Wire messages and bit-packed record framing for interest-driven chunk
// subscription (Stage 6). The ECS chunk is the network cell: entities and
// (later) terrain deformation share one chunk key. Payloads are a compact
// stream of records whose header is a 64-bit bit-packed word:
//
//   bits  0..23  entity ix
//   bits 24..31  entity generation
//   bits 32..47  component id
//   bits 48..63  payload byte length
//
// followed by the codec payload bytes. Snapshot pages are slices of one
// canonical snapshot stream whose FNV-1a hash is verified by the client.

package BF_REP

import "core:mem"
import ECS "../BF_ECS"

REP_CHUNK_PROTOCOL_VERSION :: 1

Chunk_Deny_Reason :: enum u8 {
	None,
	Bad_Request,
	Unknown_Chunk,
	Not_Authorized,
	Too_Many_Subscriptions,
	Rate_Limited,
}

Chunk_Request :: struct {
	// Requested chunks and parallel epoch hints (may be empty -> no hints).
	chunks:      []ECS.Chunk_ID,
	epoch_hints: []ECS.Chunk_Epoch,
	// Chunks the client is dropping; their server subscriptions are torn down.
	release:     []ECS.Chunk_ID,
	seq:         u64,
}

Chunk_Granted :: struct {
	chunk: ECS.Chunk_ID,
	epoch: ECS.Chunk_Epoch,
	seq:   u64,
}

Chunk_Denied :: struct {
	chunk:  ECS.Chunk_ID,
	reason: Chunk_Deny_Reason,
	seq:    u64,
}

Chunk_Epoch_Changed :: struct {
	chunk:     ECS.Chunk_ID,
	new_epoch: ECS.Chunk_Epoch,
}

Snapshot_Begin :: struct {
	chunk:        ECS.Chunk_ID,
	epoch:        ECS.Chunk_Epoch,
	entity_count: u32,
	record_count: u32,
	byte_size:    u32,
	hash:         u64,
	page:         u32,
	pages:        u32,
}

Snapshot_Page :: struct {
	chunk: ECS.Chunk_ID,
	epoch: ECS.Chunk_Epoch,
	page:  u32,
	bytes: []u8,
}

Snapshot_End :: struct {
	chunk: ECS.Chunk_ID,
	epoch: ECS.Chunk_Epoch,
	hash:  u64,
}

Chunk_Delta :: struct {
	chunk:        ECS.Chunk_ID,
	epoch:        ECS.Chunk_Epoch,
	baseline_seq: u64,
	seq:          u64,
	bitpacked:    []u8,
}

// ============================================================================
// Bit-packed record framing
// ============================================================================

REP_CHUNK_ENTITY_IX_BITS  :: 24
REP_CHUNK_ENTITY_GEN_BITS :: 8
REP_CHUNK_COMPONENT_BITS  :: 16
REP_CHUNK_LENGTH_BITS     :: 16
REP_CHUNK_RECORD_HEADER_BYTES :: 8

rep_chunk_pack_header :: proc(
	entity: ECS.Entity,
	component: ECS.Component_ID,
	payload_len: int,
) -> (word: u64, ok: bool) {
	if entity.ix < 0 || entity.ix >= (1 << REP_CHUNK_ENTITY_IX_BITS) do return 0, false
	if entity.gen >= (1 << REP_CHUNK_ENTITY_GEN_BITS) do return 0, false
	if u32(component) >= (1 << REP_CHUNK_COMPONENT_BITS) do return 0, false
	if payload_len < 0 || payload_len >= (1 << REP_CHUNK_LENGTH_BITS) do return 0, false
	word = u64(u32(entity.ix)) |
		(u64(u32(entity.gen)) << REP_CHUNK_ENTITY_IX_BITS) |
		(u64(u32(component)) << (REP_CHUNK_ENTITY_IX_BITS + REP_CHUNK_ENTITY_GEN_BITS)) |
		(u64(u32(payload_len)) << (REP_CHUNK_ENTITY_IX_BITS + REP_CHUNK_ENTITY_GEN_BITS + REP_CHUNK_COMPONENT_BITS))
	return word, true
}

rep_chunk_append_record :: proc(
	out: ^[dynamic]u8,
	entity: ECS.Entity,
	component: ECS.Component_ID,
	payload: []u8,
) -> bool {
	if out == nil do return false
	word, ok := rep_chunk_pack_header(entity, component, len(payload))
	if !ok do return false
	start := len(out)
	resize(out, start + REP_CHUNK_RECORD_HEADER_BYTES + len(payload))
	for i in 0 ..< REP_CHUNK_RECORD_HEADER_BYTES {
		out^[start + i] = u8(word >> (u64(i) * 8))
	}
	if len(payload) > 0 {
		mem.copy(raw_data(out^[start + REP_CHUNK_RECORD_HEADER_BYTES:]), raw_data(payload), len(payload))
	}
	return true
}

Chunk_Decoded_Record :: struct {
	entity:    ECS.Entity,
	component: ECS.Component_ID,
	payload:   []u8,
}

rep_chunk_decode_record :: proc(
	stream: []u8,
	offset: ^int,
) -> (record: Chunk_Decoded_Record, ok: bool) {
	if offset == nil || offset^ < 0 || offset^ + REP_CHUNK_RECORD_HEADER_BYTES > len(stream) {
		return {}, false
	}
	start := offset^
	word: u64
	for i in 0 ..< REP_CHUNK_RECORD_HEADER_BYTES {
		word |= u64(stream[start + i]) << (u64(i) * 8)
	}
	ix := int(word & ((1 << REP_CHUNK_ENTITY_IX_BITS) - 1))
	gen := uint((word >> REP_CHUNK_ENTITY_IX_BITS) & ((1 << REP_CHUNK_ENTITY_GEN_BITS) - 1))
	component := ECS.Component_ID((word >> (REP_CHUNK_ENTITY_IX_BITS + REP_CHUNK_ENTITY_GEN_BITS)) & ((1 << REP_CHUNK_COMPONENT_BITS) - 1))
	length := int((word >> (REP_CHUNK_ENTITY_IX_BITS + REP_CHUNK_ENTITY_GEN_BITS + REP_CHUNK_COMPONENT_BITS)) & ((1 << REP_CHUNK_LENGTH_BITS) - 1))
	payload_start := start + REP_CHUNK_RECORD_HEADER_BYTES
	if payload_start + length > len(stream) do return {}, false
	offset^ = payload_start + length
	return Chunk_Decoded_Record {
		entity    = ECS.Entity{ix = ix, gen = gen},
		component = component,
		payload   = stream[payload_start:payload_start + length],
	}, true
}

// ============================================================================
// Snapshot hash (FNV-1a 64)
// ============================================================================

REP_CHUNK_HASH_OFFSET :: u64(14695981039346656037)
REP_CHUNK_HASH_PRIME  :: u64(1099511628211)

@(private = "file")
rep_chunk_hash_mix :: proc(hash: u64, value: u64) -> u64 {
	h := hash
	for i in 0 ..< 8 {
		h ~= (value >> (u64(i) * 8)) & 0xFF
		h *= REP_CHUNK_HASH_PRIME
	}
	return h
}

rep_chunk_snapshot_hash :: proc(
	chunk: ECS.Chunk_ID,
	epoch: ECS.Chunk_Epoch,
	entity_count: u32,
	record_count: u32,
	stream: []u8,
) -> u64 {
	h := REP_CHUNK_HASH_OFFSET
	h = rep_chunk_hash_mix(h, u64(chunk))
	h = rep_chunk_hash_mix(h, u64(epoch))
	h = rep_chunk_hash_mix(h, u64(entity_count))
	h = rep_chunk_hash_mix(h, u64(record_count))
	h = rep_chunk_hash_mix(h, u64(len(stream)))
	for b in stream {
		h ~= u64(b)
		h *= REP_CHUNK_HASH_PRIME
	}
	return h
}
