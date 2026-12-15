// BF_REP/Terrain_Deform.odin
//
// Terrain deformation networking. Brush commands are quantized and
// replicated reliable-ordered per region to subscribers of the affected chunks;
// multiple dabs submitted in one tick are coalesced into one batch per client
// and region. Per-page delta checkpoints (i16 samples plus offset/scale and
// sequence) are carried in chunk snapshots and periodically resent as the
// authoritative baseline. Compaction persists dirty pages and bumps the chunk
// epochs of bound chunks so subscribers resync against a fresh checkpoint.
//
// BF_REP owns the wire format, sequencing, coalescing, budgeting, interest
// scoping and chunk integration. The actual brush kernel and delta page storage
// live behind the callbacks in Terrain_Deform_Backend so the editor and runtime
// share one deformation implementation.

package BF_REP

import "base:runtime"
import "core:math"
import "core:mem"
import ECS "../BF_ECS"

TERRAIN_BRUSH_POSITION_SCALE :: f32(1024)

// Quantization ranges. Centres are already quantized to 1/1024 m by the shared
// brush command; the remaining continuous fields use u16 bounded scalars whose
// worst-case errors are well below the terrain sample spacing.
TERRAIN_BRUSH_RADIUS_MAX :: f32(512)
TERRAIN_BRUSH_STRENGTH_MAX :: f32(64)
TERRAIN_BRUSH_FALLOFF_MAX :: f32(1)
TERRAIN_BRUSH_NOISE_AMPLITUDE_MAX :: f32(8)
TERRAIN_BRUSH_NOISE_FREQUENCY_MAX :: f32(64)
TERRAIN_BRUSH_RIM_MAX :: f32(8)
TERRAIN_BRUSH_MAX_DEPTH_MAX :: f32(256)
TERRAIN_BRUSH_MAX_NOISE_OCTAVES :: u32(16)

// Delta checkpoints store 64x64 i16 sample pages, matching the editor's
// TERRAIN_DELTA_PAGE_CELLS tile layout.
TERRAIN_DEFORM_PAGE_CELLS :: u32(64)
TERRAIN_DEFORM_MAX_PAGE_SAMPLES :: int(TERRAIN_DEFORM_PAGE_CELLS * TERRAIN_DEFORM_PAGE_CELLS)
TERRAIN_CHECKPOINT_VERSION :: u8(1)

// Reserved chunk record component for a terrain page checkpoint carried inside
// a chunk snapshot stream. Regular components live well below this value.
REP_CHUNK_COMPONENT_TERRAIN_PAGE :: ECS.Component_ID(0xFFFF)

TERRAIN_COMMAND_RECORD_BYTES :: 50
REP_TERRAIN_MAX_COMMANDS_PER_MESSAGE :: 256

Terrain_Brush_Tool :: enum u8 {
	Raise,
	Lower,
	Smooth,
	Flatten,
	Stamp,
	Squash,
}

// Terrain_Brush_Command mirrors BF_Editor_Level.Terrain_Brush_Command on the
// wire. `sequence` orders commands within a region and makes replays
// idempotent; 0 asks the server to assign the next sequence.
Terrain_Brush_Command :: struct {
	tool:            Terrain_Brush_Tool,
	center_x:        i32,
	center_z:        i32,
	radius:          f32,
	strength:        f32,
	falloff:         f32,
	sequence:        u64,
	region:          u32,
	seed:            u32,
	profile_id:      u32,
	noise_amplitude: f32,
	noise_frequency: f32,
	noise_octaves:   u32,
	rim_offset:      f32,
	rim_width:       f32,
	rim_gain:        f32,
	max_depth:       f32,
}

Terrain_Page_Key :: struct {
	region: u32,
	page_x: u32,
	page_z: u32,
}

// Terrain_Deform_Page is a decoded per-page delta checkpoint. `samples` is
// borrowed from the caller's scratch buffer for the duration of a callback.
Terrain_Deform_Page :: struct {
	key:      Terrain_Page_Key,
	width:    u16,
	height:   u16,
	offset:   f32,
	scale:    f32,
	sequence: u64,
	samples:  []i16,
}

Terrain_Apply_Command_Proc :: proc(
	user: rawptr,
	command: Terrain_Brush_Command,
) -> bool

Terrain_Collect_Pages_Proc :: proc(
	user: rawptr,
	command: Terrain_Brush_Command,
	out: ^[dynamic]Terrain_Page_Key,
) -> bool

// Terrain_Capture_Page_Proc fills width/height/offset/scale and sets `samples`
// to a backend-owned buffer of width*height i16 samples. The server fills in
// `key` and `sequence`.
Terrain_Capture_Page_Proc :: proc(
	user: rawptr,
	key: Terrain_Page_Key,
	out: ^Terrain_Deform_Page,
) -> bool

Terrain_Apply_Page_Proc :: proc(
	user: rawptr,
	page: ^Terrain_Deform_Page,
) -> bool

Terrain_Persist_Page_Proc :: proc(
	user: rawptr,
	key: Terrain_Page_Key,
	data: []u8,
) -> bool

Terrain_Load_Page_Proc :: proc(
	user: rawptr,
	key: Terrain_Page_Key,
	out: ^[dynamic]u8,
) -> bool

Terrain_Deform_Backend :: struct {
	user:                  rawptr,
	apply_command:         Terrain_Apply_Command_Proc,
	collect_command_pages: Terrain_Collect_Pages_Proc,
	capture_page:          Terrain_Capture_Page_Proc,
	apply_page:            Terrain_Apply_Page_Proc,
	persist_page:          Terrain_Persist_Page_Proc,
	load_page:             Terrain_Load_Page_Proc,
}

// ============================================================================
// Command quantization and wire codec
// ============================================================================

rep_terrain_command_quantize :: proc(command: Terrain_Brush_Command) -> Terrain_Brush_Command {
	c := command
	c.radius = rep_dequantize_u16(
		rep_quantize_u16(command.radius, 0, TERRAIN_BRUSH_RADIUS_MAX),
		0, TERRAIN_BRUSH_RADIUS_MAX,
	)
	c.strength = rep_dequantize_u16(
		rep_quantize_u16(command.strength, 0, TERRAIN_BRUSH_STRENGTH_MAX),
		0, TERRAIN_BRUSH_STRENGTH_MAX,
	)
	c.falloff = rep_dequantize_u16(
		rep_quantize_u16(command.falloff, 0, TERRAIN_BRUSH_FALLOFF_MAX),
		0, TERRAIN_BRUSH_FALLOFF_MAX,
	)
	c.noise_amplitude = rep_dequantize_u16(
		rep_quantize_u16(
			command.noise_amplitude,
			-TERRAIN_BRUSH_NOISE_AMPLITUDE_MAX,
			TERRAIN_BRUSH_NOISE_AMPLITUDE_MAX,
		),
		-TERRAIN_BRUSH_NOISE_AMPLITUDE_MAX,
		TERRAIN_BRUSH_NOISE_AMPLITUDE_MAX,
	)
	c.noise_frequency = rep_dequantize_u16(
		rep_quantize_u16(command.noise_frequency, 0, TERRAIN_BRUSH_NOISE_FREQUENCY_MAX),
		0, TERRAIN_BRUSH_NOISE_FREQUENCY_MAX,
	)
	if c.noise_octaves > TERRAIN_BRUSH_MAX_NOISE_OCTAVES {
		c.noise_octaves = TERRAIN_BRUSH_MAX_NOISE_OCTAVES
	}
	c.rim_offset = rep_dequantize_u16(
		rep_quantize_u16(command.rim_offset, 0, TERRAIN_BRUSH_RIM_MAX),
		0, TERRAIN_BRUSH_RIM_MAX,
	)
	c.rim_width = rep_dequantize_u16(
		rep_quantize_u16(command.rim_width, 0, TERRAIN_BRUSH_RIM_MAX),
		0, TERRAIN_BRUSH_RIM_MAX,
	)
	c.rim_gain = rep_dequantize_u16(
		rep_quantize_u16(command.rim_gain, -TERRAIN_BRUSH_RIM_MAX, TERRAIN_BRUSH_RIM_MAX),
		-TERRAIN_BRUSH_RIM_MAX,
		TERRAIN_BRUSH_RIM_MAX,
	)
	c.max_depth = rep_dequantize_u16(
		rep_quantize_u16(command.max_depth, 0, TERRAIN_BRUSH_MAX_DEPTH_MAX),
		0, TERRAIN_BRUSH_MAX_DEPTH_MAX,
	)
	return c
}

@(private = "file")
terrain_value_finite :: proc(value: f32) -> bool {
	return !math.is_nan(value) && !math.is_inf(value)
}

@(private = "file")
rep_terrain_command_finite :: proc(command: Terrain_Brush_Command) -> bool {
	if u8(command.tool) > u8(Terrain_Brush_Tool.Squash) do return false
	if command.noise_octaves > TERRAIN_BRUSH_MAX_NOISE_OCTAVES do return false
	return terrain_value_finite(command.radius) &&
		terrain_value_finite(command.strength) &&
		terrain_value_finite(command.falloff) &&
		terrain_value_finite(command.noise_amplitude) &&
		terrain_value_finite(command.noise_frequency) &&
		terrain_value_finite(command.rim_offset) &&
		terrain_value_finite(command.rim_width) &&
		terrain_value_finite(command.rim_gain) &&
		terrain_value_finite(command.max_depth)
}

rep_terrain_command_valid :: proc(command: Terrain_Brush_Command) -> bool {
	if !rep_terrain_command_finite(command) do return false
	if !(command.radius > 0) || command.radius > TERRAIN_BRUSH_RADIUS_MAX do return false
	if !(command.strength > 0) || command.strength > TERRAIN_BRUSH_STRENGTH_MAX do return false
	if command.falloff < 0 || command.falloff > TERRAIN_BRUSH_FALLOFF_MAX do return false
	if abs(command.noise_amplitude) > TERRAIN_BRUSH_NOISE_AMPLITUDE_MAX do return false
	if command.noise_frequency < 0 || command.noise_frequency > TERRAIN_BRUSH_NOISE_FREQUENCY_MAX {
		return false
	}
	if command.rim_offset < 0 || command.rim_offset > TERRAIN_BRUSH_RIM_MAX do return false
	if command.rim_width < 0 || command.rim_width > TERRAIN_BRUSH_RIM_MAX do return false
	if abs(command.rim_gain) > TERRAIN_BRUSH_RIM_MAX do return false
	if command.max_depth < 0 || command.max_depth > TERRAIN_BRUSH_MAX_DEPTH_MAX do return false
	return true
}

rep_terrain_command_is_cosmetic :: proc(command: Terrain_Brush_Command) -> bool {
	return command.tool == .Smooth || command.tool == .Flatten
}

@(private = "file")
Terrain_Wire_Reader :: struct {
	data:   []u8,
	offset: int,
}

@(private = "file")
terrain_put_u8 :: proc(out: ^[dynamic]u8, value: u8) {
	append(out, value)
}

@(private = "file")
terrain_put_u16 :: proc(out: ^[dynamic]u8, value: u16) {
	bytes: [2]u8
	bytes[0] = u8(value)
	bytes[1] = u8(value >> 8)
	start := len(out)
	resize(out, start + 2)
	copy(out^[start:], bytes[:])
}

@(private = "file")
terrain_put_u32 :: proc(out: ^[dynamic]u8, value: u32) {
	bytes: [4]u8
	for i in 0 ..< 4 do bytes[i] = u8(value >> (u32(i) * 8))
	start := len(out)
	resize(out, start + 4)
	copy(out^[start:], bytes[:])
}

@(private = "file")
terrain_put_u64 :: proc(out: ^[dynamic]u8, value: u64) {
	bytes: [8]u8
	for i in 0 ..< 8 do bytes[i] = u8(value >> (u64(i) * 8))
	start := len(out)
	resize(out, start + 8)
	copy(out^[start:], bytes[:])
}

@(private = "file")
terrain_put_i16 :: proc(out: ^[dynamic]u8, value: i16) {
	terrain_put_u16(out, transmute(u16)value)
}

@(private = "file")
terrain_put_f32 :: proc(out: ^[dynamic]u8, value: f32) {
	terrain_put_u32(out, transmute(u32)value)
}

@(private = "file")
terrain_read_bytes :: proc(reader: ^Terrain_Wire_Reader, count: int) -> ([]u8, bool) {
	if reader == nil || count < 0 || reader.offset + count > len(reader.data) {
		return nil, false
	}
	start := reader.offset
	reader.offset += count
	return reader.data[start:reader.offset], true
}

@(private = "file")
terrain_read_u8 :: proc(reader: ^Terrain_Wire_Reader) -> (u8, bool) {
	bytes, ok := terrain_read_bytes(reader, 1)
	if !ok do return 0, false
	return bytes[0], true
}

@(private = "file")
terrain_read_u16 :: proc(reader: ^Terrain_Wire_Reader) -> (u16, bool) {
	bytes, ok := terrain_read_bytes(reader, 2)
	if !ok do return 0, false
	return u16(bytes[0]) | (u16(bytes[1]) << 8), true
}

@(private = "file")
terrain_read_u32 :: proc(reader: ^Terrain_Wire_Reader) -> (u32, bool) {
	bytes, ok := terrain_read_bytes(reader, 4)
	if !ok do return 0, false
	value: u32
	for i in 0 ..< 4 do value |= u32(bytes[i]) << (u32(i) * 8)
	return value, true
}

@(private = "file")
terrain_read_u64 :: proc(reader: ^Terrain_Wire_Reader) -> (u64, bool) {
	bytes, ok := terrain_read_bytes(reader, 8)
	if !ok do return 0, false
	value: u64
	for i in 0 ..< 8 do value |= u64(bytes[i]) << (u64(i) * 8)
	return value, true
}

@(private = "file")
terrain_read_i16 :: proc(reader: ^Terrain_Wire_Reader) -> (i16, bool) {
	value, ok := terrain_read_u16(reader)
	if !ok do return 0, false
	return transmute(i16)value, true
}

@(private = "file")
terrain_read_f32 :: proc(reader: ^Terrain_Wire_Reader) -> (f32, bool) {
	value, ok := terrain_read_u32(reader)
	if !ok do return 0, false
	return transmute(f32)value, true
}

@(private = "file")
terrain_append_command :: proc(out: ^[dynamic]u8, command: Terrain_Brush_Command) -> bool {
	if out == nil do return false
	if !rep_terrain_command_finite(command) do return false
	c := rep_terrain_command_quantize(command)
	if !rep_terrain_command_valid(c) do return false
	terrain_put_u8(out, u8(c.tool))
	terrain_put_u8(out, u8(c.noise_octaves))
	terrain_put_u16(out, 0)
	terrain_put_u32(out, transmute(u32)c.center_x)
	terrain_put_u32(out, transmute(u32)c.center_z)
	terrain_put_u16(out, rep_quantize_u16(c.radius, 0, TERRAIN_BRUSH_RADIUS_MAX))
	terrain_put_u16(out, rep_quantize_u16(c.strength, 0, TERRAIN_BRUSH_STRENGTH_MAX))
	terrain_put_u16(out, rep_quantize_u16(c.falloff, 0, TERRAIN_BRUSH_FALLOFF_MAX))
	terrain_put_u64(out, c.sequence)
	terrain_put_u32(out, c.region)
	terrain_put_u32(out, c.seed)
	terrain_put_u32(out, c.profile_id)
	terrain_put_u16(
		out,
		rep_quantize_u16(
			c.noise_amplitude,
			-TERRAIN_BRUSH_NOISE_AMPLITUDE_MAX,
			TERRAIN_BRUSH_NOISE_AMPLITUDE_MAX,
		),
	)
	terrain_put_u16(
		out,
		rep_quantize_u16(c.noise_frequency, 0, TERRAIN_BRUSH_NOISE_FREQUENCY_MAX),
	)
	terrain_put_u16(out, rep_quantize_u16(c.rim_offset, 0, TERRAIN_BRUSH_RIM_MAX))
	terrain_put_u16(out, rep_quantize_u16(c.rim_width, 0, TERRAIN_BRUSH_RIM_MAX))
	terrain_put_u16(
		out,
		rep_quantize_u16(c.rim_gain, -TERRAIN_BRUSH_RIM_MAX, TERRAIN_BRUSH_RIM_MAX),
	)
	terrain_put_u16(out, rep_quantize_u16(c.max_depth, 0, TERRAIN_BRUSH_MAX_DEPTH_MAX))
	return true
}

@(private = "file")
terrain_read_command :: proc(reader: ^Terrain_Wire_Reader) -> (Terrain_Brush_Command, bool) {
	tool_raw, ok_tool := terrain_read_u8(reader)
	if !ok_tool || tool_raw > u8(Terrain_Brush_Tool.Squash) do return {}, false
	octaves_raw, ok_octaves := terrain_read_u8(reader)
	if !ok_octaves || u32(octaves_raw) > TERRAIN_BRUSH_MAX_NOISE_OCTAVES do return {}, false
	_, ok_reserved := terrain_read_u16(reader)
	if !ok_reserved do return {}, false
	center_x_raw, ok_cx := terrain_read_u32(reader)
	if !ok_cx do return {}, false
	center_z_raw, ok_cz := terrain_read_u32(reader)
	if !ok_cz do return {}, false
	radius_q, ok_radius := terrain_read_u16(reader)
	if !ok_radius do return {}, false
	strength_q, ok_strength := terrain_read_u16(reader)
	if !ok_strength do return {}, false
	falloff_q, ok_falloff := terrain_read_u16(reader)
	if !ok_falloff do return {}, false
	sequence, ok_sequence := terrain_read_u64(reader)
	if !ok_sequence do return {}, false
	region, ok_region := terrain_read_u32(reader)
	if !ok_region do return {}, false
	seed, ok_seed := terrain_read_u32(reader)
	if !ok_seed do return {}, false
	profile_id, ok_profile := terrain_read_u32(reader)
	if !ok_profile do return {}, false
	amp_q, ok_amp := terrain_read_u16(reader)
	if !ok_amp do return {}, false
	freq_q, ok_freq := terrain_read_u16(reader)
	if !ok_freq do return {}, false
	rim_offset_q, ok_offset := terrain_read_u16(reader)
	if !ok_offset do return {}, false
	rim_width_q, ok_width := terrain_read_u16(reader)
	if !ok_width do return {}, false
	rim_gain_q, ok_gain := terrain_read_u16(reader)
	if !ok_gain do return {}, false
	max_depth_q, ok_depth := terrain_read_u16(reader)
	if !ok_depth do return {}, false

	command := Terrain_Brush_Command {
		tool            = Terrain_Brush_Tool(tool_raw),
		center_x        = transmute(i32)center_x_raw,
		center_z        = transmute(i32)center_z_raw,
		radius          = rep_dequantize_u16(radius_q, 0, TERRAIN_BRUSH_RADIUS_MAX),
		strength        = rep_dequantize_u16(strength_q, 0, TERRAIN_BRUSH_STRENGTH_MAX),
		falloff         = rep_dequantize_u16(falloff_q, 0, TERRAIN_BRUSH_FALLOFF_MAX),
		sequence        = sequence,
		region          = region,
		seed            = seed,
		profile_id      = profile_id,
		noise_amplitude = rep_dequantize_u16(
			amp_q,
			-TERRAIN_BRUSH_NOISE_AMPLITUDE_MAX,
			TERRAIN_BRUSH_NOISE_AMPLITUDE_MAX,
		),
		noise_frequency = rep_dequantize_u16(freq_q, 0, TERRAIN_BRUSH_NOISE_FREQUENCY_MAX),
		noise_octaves   = u32(octaves_raw),
		rim_offset      = rep_dequantize_u16(rim_offset_q, 0, TERRAIN_BRUSH_RIM_MAX),
		rim_width       = rep_dequantize_u16(rim_width_q, 0, TERRAIN_BRUSH_RIM_MAX),
		rim_gain        = rep_dequantize_u16(
			rim_gain_q,
			-TERRAIN_BRUSH_RIM_MAX,
			TERRAIN_BRUSH_RIM_MAX,
		),
		max_depth       = rep_dequantize_u16(max_depth_q, 0, TERRAIN_BRUSH_MAX_DEPTH_MAX),
	}
	if !rep_terrain_command_valid(command) do return {}, false
	return command, true
}

rep_terrain_encode_commands :: proc(
	commands: []Terrain_Brush_Command,
	out: ^[dynamic]u8,
) -> bool {
	if out == nil || len(commands) == 0 do return false
	if len(commands) > REP_TERRAIN_MAX_COMMANDS_PER_MESSAGE do return false
	clear(out)
	terrain_put_u32(out, u32(len(commands)))
	for command in commands {
		if !terrain_append_command(out, command) do return false
	}
	return true
}

rep_terrain_decode_commands :: proc(
	data: []u8,
	out: ^[dynamic]Terrain_Brush_Command,
) -> bool {
	if out == nil do return false
	clear(out)
	reader := Terrain_Wire_Reader{data = data}
	count_raw, ok_count := terrain_read_u32(&reader)
	if !ok_count || count_raw == 0 || count_raw > REP_TERRAIN_MAX_COMMANDS_PER_MESSAGE {
		return false
	}
	count := int(count_raw)
	if len(data) - reader.offset != count * TERRAIN_COMMAND_RECORD_BYTES do return false
	for _ in 0 ..< count {
		command, ok := terrain_read_command(&reader)
		if !ok do return false
		append(out, command)
	}
	return reader.offset == len(data)
}

rep_terrain_encode_checkpoint :: proc(
	page: ^Terrain_Deform_Page,
	out: ^[dynamic]u8,
) -> bool {
	if page == nil || out == nil do return false
	if page.width == 0 || page.height == 0 do return false
	if page.width > u16(TERRAIN_DEFORM_PAGE_CELLS) || page.height > u16(TERRAIN_DEFORM_PAGE_CELLS) {
		return false
	}
	sample_count := int(page.width) * int(page.height)
	if sample_count > TERRAIN_DEFORM_MAX_PAGE_SAMPLES || len(page.samples) != sample_count {
		return false
	}
	if !terrain_value_finite(page.offset) || !terrain_value_finite(page.scale) || page.scale < 0 {
		return false
	}
	clear(out)
	terrain_put_u8(out, TERRAIN_CHECKPOINT_VERSION)
	terrain_put_u32(out, page.key.region)
	terrain_put_u32(out, page.key.page_x)
	terrain_put_u32(out, page.key.page_z)
	terrain_put_u16(out, page.width)
	terrain_put_u16(out, page.height)
	terrain_put_f32(out, page.offset)
	terrain_put_f32(out, page.scale)
	terrain_put_u64(out, page.sequence)
	for i in 0 ..< sample_count {
		terrain_put_i16(out, page.samples[i])
	}
	return true
}

rep_terrain_decode_checkpoint :: proc(
	data: []u8,
	out: ^Terrain_Deform_Page,
	samples: ^[dynamic]i16,
) -> bool {
	if out == nil || samples == nil do return false
	reader := Terrain_Wire_Reader{data = data}
	version, ok_version := terrain_read_u8(&reader)
	if !ok_version || version != TERRAIN_CHECKPOINT_VERSION do return false
	region, ok_region := terrain_read_u32(&reader)
	if !ok_region do return false
	page_x, ok_x := terrain_read_u32(&reader)
	if !ok_x do return false
	page_z, ok_z := terrain_read_u32(&reader)
	if !ok_z do return false
	width_raw, ok_width := terrain_read_u16(&reader)
	if !ok_width || width_raw == 0 || width_raw > u16(TERRAIN_DEFORM_PAGE_CELLS) {
		return false
	}
	height_raw, ok_height := terrain_read_u16(&reader)
	if !ok_height || height_raw == 0 || height_raw > u16(TERRAIN_DEFORM_PAGE_CELLS) {
		return false
	}
	offset, ok_offset := terrain_read_f32(&reader)
	if !ok_offset do return false
	scale, ok_scale := terrain_read_f32(&reader)
	if !ok_scale do return false
	if !terrain_value_finite(offset) || !terrain_value_finite(scale) || scale < 0 do return false
	sequence, ok_sequence := terrain_read_u64(&reader)
	if !ok_sequence do return false

	sample_count := int(width_raw) * int(height_raw)
	if sample_count > TERRAIN_DEFORM_MAX_PAGE_SAMPLES do return false
	if len(data) - reader.offset != sample_count * size_of(i16) do return false
	if cap(samples^) < sample_count do resize(samples, sample_count)
	if len(samples^) != sample_count do resize(samples, sample_count)
	for i in 0 ..< sample_count {
		sample, ok := terrain_read_i16(&reader)
		if !ok do return false
		samples^[i] = sample
	}
	out^ = Terrain_Deform_Page {
		key      = Terrain_Page_Key{region = region, page_x = page_x, page_z = page_z},
		width    = width_raw,
		height   = height_raw,
		offset   = offset,
		scale    = scale,
		sequence = sequence,
		samples  = samples^[:],
	}
	return reader.offset == len(data)
}

// ============================================================================
// Server
// ============================================================================

Terrain_Server_Settings :: struct {
	// Compact a region after this many queued brush commands. 0 disables the
	// command-count trigger.
	compaction_command_log:    u32,
	// Compact a dirty region after this many ticks. 0 disables the tick trigger.
	compaction_interval_ticks: u32,
	// Minimum ticks between periodic checkpoint resends for a dirty page. 0
	// resends as soon as allowed.
	checkpoint_resend_ticks:   u32,
	// Maximum terrain deformation wire bytes sent to one client per update.
	// 0 = uncapped (the chunk server byte budget still applies). Cosmetic
	// commands are dropped first; dropped batches schedule a checkpoint resend.
	max_bytes_per_client_tick: int,
}

TERRAIN_SERVER_DEFAULT_SETTINGS :: Terrain_Server_Settings {
	compaction_command_log     = 64,
	compaction_interval_ticks = 300,
	checkpoint_resend_ticks   = 120,
	max_bytes_per_client_tick = 0,
}

Terrain_Server_Region :: struct {
	id:                       u32,
	last_seq:                 u64,
	last_compaction_tick:     u64,
	command_log:              [dynamic]Terrain_Brush_Command,
	dirty_pages:              [dynamic]Terrain_Page_Key,
}

Terrain_Server_Page :: struct {
	key:              Terrain_Page_Key,
	chunk:            ECS.Chunk_ID,
	sequence:         u64,
	needs_resend:     bool,
	persist_pending:  bool,
	last_resend_tick: u64,
}

Terrain_Pending_Event :: struct {
	command: Terrain_Brush_Command,
	pages:   [dynamic]Terrain_Page_Key,
}

Terrain_Client_Chunk :: struct {
	client: Client_ID,
	chunk:  ECS.Chunk_ID,
}

Terrain_Client_Bytes :: struct {
	client: Client_ID,
	bytes:  int,
}

Terrain_Flush_Batch :: struct {
	client:   Client_ID,
	region:   u32,
	chunk:    ECS.Chunk_ID,
	epoch:    ECS.Chunk_Epoch,
	commands: [dynamic]Terrain_Brush_Command,
	pages:    [dynamic]Terrain_Page_Key,
}

Rep_Terrain_Server :: struct {
	allocator:          runtime.Allocator,
	world:              ^ECS.World,
	chunk_server:       ^Rep_Chunk_Server,
	backend:            Terrain_Deform_Backend,
	settings:           Terrain_Server_Settings,
	tick:               u64,
	pages:              map[Terrain_Page_Key]^Terrain_Server_Page,
	page_order:         [dynamic]Terrain_Page_Key,
	regions:            map[u32]^Terrain_Server_Region,
	region_order:       [dynamic]u32,
	pending_events:     [dynamic]Terrain_Pending_Event,
	scratch_pages:      [dynamic]Terrain_Page_Key,
	scratch_payload:    [dynamic]u8,
	scratch_filtered:   [dynamic]u8,
	scratch_checkpoint: [dynamic]u8,
	scratch_load:       [dynamic]u8,
	scratch_samples:    [dynamic]i16,
	scratch_clients:    [dynamic]Terrain_Client_Chunk,
	scratch_bytes:      [dynamic]Terrain_Client_Bytes,
	scratch_filtered_commands: [dynamic]Terrain_Brush_Command,
}

Terrain_Command_Result :: struct {
	accepted: bool,
	dirty:    bool,
	sequence: u64,
}

rep_terrain_server_init :: proc(
	server: ^Rep_Terrain_Server,
	chunk_server: ^Rep_Chunk_Server,
	backend: Terrain_Deform_Backend,
	settings: Terrain_Server_Settings = TERRAIN_SERVER_DEFAULT_SETTINGS,
	allocator := context.allocator,
) -> bool {
	if server == nil || chunk_server == nil || chunk_server.world == nil do return false
	if chunk_server.allocator.procedure == nil do return false
	if server.allocator.procedure != nil do return false
	if backend.apply_command == nil || backend.capture_page == nil || backend.apply_page == nil {
		return false
	}
	server^ = {}
	server.allocator = allocator
	server.world = chunk_server.world
	server.chunk_server = chunk_server
	server.backend = backend
	server.settings = settings
	server.pages = make(map[Terrain_Page_Key]^Terrain_Server_Page, allocator)
	server.page_order = make([dynamic]Terrain_Page_Key, 0, 16, allocator)
	server.regions = make(map[u32]^Terrain_Server_Region, allocator)
	server.region_order = make([dynamic]u32, 0, 4, allocator)
	server.pending_events = make([dynamic]Terrain_Pending_Event, 0, 16, allocator)
	server.scratch_pages = make([dynamic]Terrain_Page_Key, 0, 16, allocator)
	server.scratch_payload = make([dynamic]u8, 0, 512, allocator)
	server.scratch_filtered = make([dynamic]u8, 0, 512, allocator)
	server.scratch_checkpoint = make([dynamic]u8, 0, 16384, allocator)
	server.scratch_load = make([dynamic]u8, 0, 16384, allocator)
	server.scratch_samples = make([dynamic]i16, 0, TERRAIN_DEFORM_MAX_PAGE_SAMPLES, allocator)
	server.scratch_clients = make([dynamic]Terrain_Client_Chunk, 0, 16, allocator)
	server.scratch_bytes = make([dynamic]Terrain_Client_Bytes, 0, 16, allocator)
	server.scratch_filtered_commands = make([dynamic]Terrain_Brush_Command, 0, 16, allocator)
	return true
}

rep_terrain_server_destroy :: proc(server: ^Rep_Terrain_Server) {
	if server == nil do return
	if server.allocator.procedure == nil do return
	for &event in server.pending_events {
		delete(event.pages)
	}
	delete(server.pending_events)
	for _, page in server.pages {
		free(page, server.allocator)
	}
	delete(server.pages)
	delete(server.page_order)
	for _, region in server.regions {
		delete(region.command_log)
		delete(region.dirty_pages)
		free(region, server.allocator)
	}
	delete(server.regions)
	delete(server.region_order)
	delete(server.scratch_pages)
	delete(server.scratch_payload)
	delete(server.scratch_filtered)
	delete(server.scratch_checkpoint)
	delete(server.scratch_load)
	delete(server.scratch_samples)
	delete(server.scratch_clients)
	delete(server.scratch_bytes)
	delete(server.scratch_filtered_commands)
	server^ = {}
}

@(private = "file")
terrain_server_ensure_region :: proc(
	server: ^Rep_Terrain_Server,
	id: u32,
) -> ^Terrain_Server_Region {
	if existing, exists := server.regions[id]; exists do return existing
	region := new(Terrain_Server_Region, server.allocator)
	region^ = Terrain_Server_Region {
		id          = id,
		command_log = make([dynamic]Terrain_Brush_Command, 0, 16, server.allocator),
		dirty_pages = make([dynamic]Terrain_Page_Key, 0, 4, server.allocator),
	}
	server.regions[id] = region
	append(&server.region_order, id)
	return region
}

@(private = "file")
terrain_server_ensure_page :: proc(
	server: ^Rep_Terrain_Server,
	key: Terrain_Page_Key,
	chunk: ECS.Chunk_ID,
) -> ^Terrain_Server_Page {
	if existing, exists := server.pages[key]; exists do return existing
	page := new(Terrain_Server_Page, server.allocator)
	page^ = Terrain_Server_Page{key = key, chunk = chunk}
	server.pages[key] = page
	append(&server.page_order, key)
	return page
}

@(private = "file")
terrain_server_page_append_unique :: proc(
	server: ^Rep_Terrain_Server,
	key: Terrain_Page_Key,
) {
	if server == nil do return
	_, exists := server.pages[key]
	if !exists do return
	for existing in server.page_order {
		if existing == key do return
	}
	append(&server.page_order, key)
}

// rep_terrain_server_bind_page binds a terrain delta page to the ECS chunk
// whose subscribers receive its checkpoint and commands. Binding also restores
// a persisted checkpoint from the backend, so a restarted server converges
// before any client subscribes.
rep_terrain_server_bind_page :: proc(
	server: ^Rep_Terrain_Server,
	key: Terrain_Page_Key,
	chunk: ECS.Chunk_ID,
) -> bool {
	if server == nil || chunk == ECS.CHUNK_INVALID do return false
	page, existed := server.pages[key]
	if !existed {
		page = new(Terrain_Server_Page, server.allocator)
		page^ = Terrain_Server_Page{key = key, chunk = chunk}
		server.pages[key] = page
		append(&server.page_order, key)
	} else {
		page.chunk = chunk
	}
	if page.sequence == 0 && server.backend.load_page != nil && server.backend.apply_page != nil {
		clear(&server.scratch_load)
		if server.backend.load_page(server.backend.user, key, &server.scratch_load) {
			decoded: Terrain_Deform_Page
			if rep_terrain_decode_checkpoint(
				server.scratch_load[:], &decoded, &server.scratch_samples,
			) {
				if decoded.key == key && server.backend.apply_page(server.backend.user, &decoded) {
					page.sequence = decoded.sequence
					page.needs_resend = decoded.sequence > 0
					if decoded.sequence > 0 {
						region := terrain_server_ensure_region(server, key.region)
						if decoded.sequence > region.last_seq do region.last_seq = decoded.sequence
					}
				}
			}
		}
	}
	return true
}

rep_terrain_server_unbind_page :: proc(
	server: ^Rep_Terrain_Server,
	key: Terrain_Page_Key,
) -> bool {
	if server == nil do return false
	page, exists := server.pages[key]
	if !exists do return false
	delete_key(&server.pages, key)
	free(page, server.allocator)
	for i in 0 ..< len(server.page_order) {
		if server.page_order[i] != key do continue
		last := len(server.page_order) - 1
		if i != last do server.page_order[i] = server.page_order[last]
		pop(&server.page_order)
		break
	}
	return true
}

@(private = "file")
terrain_server_collect_pages :: proc(
	server: ^Rep_Terrain_Server,
	command: Terrain_Brush_Command,
) -> bool {
	clear(&server.scratch_pages)
	if server.backend.collect_command_pages != nil {
		return server.backend.collect_command_pages(
			server.backend.user, command, &server.scratch_pages,
		)
	}
	for key in server.page_order {
		if key.region == command.region do append(&server.scratch_pages, key)
	}
	return true
}

@(private = "file")
terrain_server_append_unique_page :: proc(
	list: ^[dynamic]Terrain_Page_Key,
	key: Terrain_Page_Key,
) {
	for existing in list^ do if existing == key do return
	append(list, key)
}

// rep_terrain_server_apply_command authoritatively applies one canonicalized
// brush command. A hard surface returns accepted=true, dirty=false and changes
// no sequence, log, page state or chunk epoch.
rep_terrain_server_apply_command :: proc(
	server: ^Rep_Terrain_Server,
	command: Terrain_Brush_Command,
) -> Terrain_Command_Result {
	if server == nil || server.backend.apply_command == nil do return {}
	if !rep_terrain_command_finite(command) do return {}
	c := rep_terrain_command_quantize(command)
	if !rep_terrain_command_valid(c) do return {}
	region := terrain_server_ensure_region(server, c.region)
	if c.sequence != 0 && c.sequence <= region.last_seq do return {}
	if c.sequence == 0 do c.sequence = region.last_seq + 1
	if !terrain_server_collect_pages(server, c) do return {}

	if !server.backend.apply_command(server.backend.user, c) {
		// Hard/rigid surface: the dab changed no sample.
		return Terrain_Command_Result{accepted = true, dirty = false, sequence = c.sequence}
	}

	region.last_seq = c.sequence
	append(&region.command_log, c)

	event_pages := make([dynamic]Terrain_Page_Key, len(server.scratch_pages), len(server.scratch_pages), server.allocator)
	for key in server.scratch_pages {
		append(&event_pages, key)
		terrain_server_append_unique_page(&region.dirty_pages, key)
		page, exists := server.pages[key]
		if !exists do continue
		page.sequence = c.sequence
		page.needs_resend = true
		page.persist_pending = true
		page.last_resend_tick = server.tick
	}
	append(&server.pending_events, Terrain_Pending_Event{command = c, pages = event_pages})
	return Terrain_Command_Result{accepted = true, dirty = true, sequence = c.sequence}
}

@(private = "file")
terrain_server_capture_page :: proc(
	server: ^Rep_Terrain_Server,
	key: Terrain_Page_Key,
	page_sequence: u64,
	out: ^[dynamic]u8,
) -> bool {
	if server.backend.capture_page == nil || out == nil do return false
	page: Terrain_Deform_Page
	if !server.backend.capture_page(server.backend.user, key, &page) do return false
	page.key = key
	page.sequence = page_sequence
	return rep_terrain_encode_checkpoint(&page, out)
}

// Called by chunk snapshot capture to append each bound terrain page checkpoint
// to the snapshot stream as a reserved record.
rep_terrain_server_capture_chunk :: proc(
	server: ^Rep_Terrain_Server,
	chunk: ECS.Chunk_ID,
	stream: ^[dynamic]u8,
	record_count: ^u32,
) -> bool {
	if server == nil || stream == nil || record_count == nil do return false
	dummy := ECS.Entity{ix = 0, gen = 0}
	for key in server.page_order {
		page, exists := server.pages[key]
		if !exists || page.chunk != chunk || page.sequence == 0 do continue
		if !terrain_server_capture_page(server, key, page.sequence, &server.scratch_checkpoint) {
			return false
		}
		if !rep_chunk_append_record(
			stream, dummy, REP_CHUNK_COMPONENT_TERRAIN_PAGE, server.scratch_checkpoint[:],
		) {
			return false
		}
		record_count^ += 1
	}
	return true
}

@(private = "file")
terrain_server_persist_dirty_pages :: proc(server: ^Rep_Terrain_Server) -> bool {
	ok := true
	for key in server.page_order {
		page, exists := server.pages[key]
		if !exists || !page.persist_pending do continue
		if !terrain_server_capture_page(server, key, page.sequence, &server.scratch_checkpoint) {
			ok = false
			continue
		}
		if server.backend.persist_page != nil {
			if !server.backend.persist_page(
				server.backend.user, key, server.scratch_checkpoint[:],
			) {
				ok = false
				continue
			}
		}
		page.persist_pending = false
	}
	return ok
}

@(private = "file")
terrain_server_compact_regions :: proc(
	server: ^Rep_Terrain_Server,
	tick: u64,
) -> (bumped: int, ok: bool) {
	ok = true
	for id in server.region_order {
		region, exists := server.regions[id]
		if !exists do continue
		if len(region.dirty_pages) == 0 && len(region.command_log) == 0 do continue
		command_trigger :=
			server.settings.compaction_command_log > 0 &&
			len(region.command_log) >= int(server.settings.compaction_command_log)
		interval := server.settings.compaction_interval_ticks
		tick_trigger :=
			interval > 0 && len(region.dirty_pages) > 0 &&
			tick >= region.last_compaction_tick + u64(interval)
		if !command_trigger && !tick_trigger do continue

		for key in region.dirty_pages {
			page, page_exists := server.pages[key]
			if !page_exists do continue
			if page.chunk != ECS.CHUNK_INVALID {
				epoch := ECS.world_chunk_bump_epoch(server.world, page.chunk)
				if epoch != ECS.CHUNK_EPOCH_NONE do bumped += 1
			}
			// Also ensure a periodic resend if the chunk resync does not happen.
			page.needs_resend = true
		}
		clear(&region.dirty_pages)
		clear(&region.command_log)
		region.last_compaction_tick = tick
	}
	return bumped, ok
}

@(private = "file")
terrain_server_find_batch :: proc(
	batches: ^[dynamic]Terrain_Flush_Batch,
	client: Client_ID,
	region: u32,
) -> ^Terrain_Flush_Batch {
	for &batch in batches^ {
		if batch.client == client && batch.region == region do return &batch
	}
	return nil
}

@(private = "file")
terrain_server_client_record_chunk :: proc(
	list: ^[dynamic]Terrain_Client_Chunk,
	client: Client_ID,
	chunk: ECS.Chunk_ID,
) {
	for existing in list^ {
		if existing.client == client do return
	}
	append(list, Terrain_Client_Chunk{client = client, chunk = chunk})
}

@(private = "file")
terrain_server_mark_pages_resend :: proc(
	server: ^Rep_Terrain_Server,
	pages: []Terrain_Page_Key,
) {
	for key in pages {
		if page, exists := server.pages[key]; exists {
			page.needs_resend = true
		}
	}
}

@(private = "file")
terrain_server_terrain_bytes_used :: proc(
	list: []Terrain_Client_Bytes,
	client: Client_ID,
) -> int {
	for entry in list {
		if entry.client == client do return entry.bytes
	}
	return 0
}

@(private = "file")
terrain_server_add_terrain_bytes :: proc(
	list: ^[dynamic]Terrain_Client_Bytes,
	client: Client_ID,
	bytes: int,
) {
	for &entry in list^ {
		if entry.client == client {
			entry.bytes += bytes
			return
		}
	}
	append(list, Terrain_Client_Bytes{client = client, bytes = bytes})
}

@(private = "file")
terrain_server_emit_batch :: proc(
	server: ^Rep_Terrain_Server,
	batch: ^Terrain_Flush_Batch,
) -> bool {
	if batch == nil || len(batch.commands) == 0 do return true
	if !rep_terrain_encode_commands(batch.commands[:], &server.scratch_payload) {
		return false
	}

	cap := server.settings.max_bytes_per_client_tick
	used := terrain_server_terrain_bytes_used(server.scratch_bytes[:], batch.client)
	wire_size := REP_CHUNK_MESSAGE_OVERHEAD + len(server.scratch_payload)
	if cap > 0 && used + wire_size > cap {
		// Drop cosmetic dabs first; the batch reduces to its displacement core.
		clear(&server.scratch_filtered_commands)
		for command in batch.commands {
			if rep_terrain_command_is_cosmetic(command) do continue
			append(&server.scratch_filtered_commands, command)
		}
		if len(server.scratch_filtered_commands) == 0 {
			terrain_server_mark_pages_resend(server, batch.pages[:])
			return false
		}
		if !rep_terrain_encode_commands(
			server.scratch_filtered_commands[:], &server.scratch_filtered,
		) {
			terrain_server_mark_pages_resend(server, batch.pages[:])
			return false
		}
		filtered_size := REP_CHUNK_MESSAGE_OVERHEAD + len(server.scratch_filtered)
		if used + filtered_size > cap {
			terrain_server_mark_pages_resend(server, batch.pages[:])
			return false
		}
		copy(server.scratch_payload[:], server.scratch_filtered[:])
		resize(&server.scratch_payload, len(server.scratch_filtered))
		wire_size = filtered_size
	}

	last_seq: u64
	for command in batch.commands do last_seq = max(last_seq, command.sequence)
	epoch := ECS.world_chunk_epoch(server.world, batch.chunk)
	if epoch == ECS.CHUNK_EPOCH_NONE do epoch = batch.epoch
	message := Chunk_Server_Message {
		client = batch.client,
		kind   = .TerrainCommand,
		chunk  = batch.chunk,
		epoch  = epoch,
		seq    = last_seq,
		bytes  = server.scratch_payload[:],
	}
	if !rep_chunk_server_emit_message(server.chunk_server, batch.client, message) {
		terrain_server_mark_pages_resend(server, batch.pages[:])
		return false
	}
	terrain_server_add_terrain_bytes(&server.scratch_bytes, batch.client, wire_size)
	return true
}

@(private = "file")
terrain_server_flush_pending_events :: proc(
	server: ^Rep_Terrain_Server,
) -> (messages: int, ok: bool) {
	ok = true
	if len(server.pending_events) == 0 do return 0, true
	if server.chunk_server.manager == nil do return 0, false

	batches := make([dynamic]Terrain_Flush_Batch, 0, 8, server.allocator)
	defer {
		for &batch in batches {
			delete(batch.commands)
			delete(batch.pages)
		}
		delete(batches)
	}

	for &event in server.pending_events {
		clear(&server.scratch_clients)
		for key in event.pages {
			page, exists := server.pages[key]
			if !exists || page.chunk == ECS.CHUNK_INVALID do continue
			subscribers := interest_manager_chunk_subscribers(
				server.chunk_server.manager, page.chunk,
			)
			for client in subscribers {
				sub := interest_manager_find_subscription(
					server.chunk_server.manager, client, page.chunk,
				)
				if sub == nil do continue
				if sub.state != .Active && sub.state != .Snapshotting do continue
				terrain_server_client_record_chunk(&server.scratch_clients, client, page.chunk)
			}
		}
		for entry in server.scratch_clients {
			batch := terrain_server_find_batch(&batches, entry.client, event.command.region)
			if batch == nil {
				append(&batches, Terrain_Flush_Batch {
					client   = entry.client,
					region   = event.command.region,
					chunk    = entry.chunk,
					epoch    = ECS.world_chunk_epoch(server.world, entry.chunk),
					commands = make([dynamic]Terrain_Brush_Command, 0, 4, server.allocator),
					pages    = make([dynamic]Terrain_Page_Key, 0, 4, server.allocator),
				})
				batch = &batches[len(batches) - 1]
			}
			append(&batch.commands, event.command)
			for key in event.pages {
				if _, exists := server.pages[key]; !exists do continue
				terrain_server_append_unique_page(&batch.pages, key)
			}
		}
	}

	// Reset terrain byte accounting for this update.
	clear(&server.scratch_bytes)
	for &batch in batches {
		if terrain_server_emit_batch(server, &batch) do messages += 1
	}
	return messages, ok
}

@(private = "file")
terrain_server_active_subscribers :: proc(
	server: ^Rep_Terrain_Server,
	chunk: ECS.Chunk_ID,
	out: ^[dynamic]Client_ID,
) {
	clear(out)
	if server.chunk_server.manager == nil do return
	subscribers := interest_manager_chunk_subscribers(server.chunk_server.manager, chunk)
	for client in subscribers {
		sub := interest_manager_find_subscription(server.chunk_server.manager, client, chunk)
		if sub == nil || sub.state != .Active do continue
		append(out, client)
	}
}

@(private = "file")
terrain_server_resend_checkpoints :: proc(
	server: ^Rep_Terrain_Server,
	tick: u64,
) -> (messages: int, ok: bool) {
	ok = true
	if server.backend.capture_page == nil do return 0, true
	subscribers := make([dynamic]Client_ID, 0, 8, server.allocator)
	defer delete(subscribers)
	interval := server.settings.checkpoint_resend_ticks
	cap := server.settings.max_bytes_per_client_tick

	for key in server.page_order {
		page, exists := server.pages[key]
		if !exists || !page.needs_resend || page.chunk == ECS.CHUNK_INVALID do continue
		if interval > 0 && tick < page.last_resend_tick + u64(interval) {
			continue
		}
		terrain_server_active_subscribers(server, page.chunk, &subscribers)
		if len(subscribers) == 0 do continue

		if !terrain_server_capture_page(server, key, page.sequence, &server.scratch_checkpoint) {
			ok = false
			continue
		}
		wire_size := REP_CHUNK_MESSAGE_OVERHEAD + len(server.scratch_checkpoint)
		epoch := ECS.world_chunk_epoch(server.world, page.chunk)
		all_sent := true
		for client in subscribers {
			if cap > 0 {
				used := terrain_server_terrain_bytes_used(server.scratch_bytes[:], client)
				if used + wire_size > cap {
					all_sent = false
					continue
				}
			}
			message := Chunk_Server_Message {
				client = client,
				kind   = .TerrainCheckpoint,
				chunk  = page.chunk,
				epoch  = epoch,
				seq    = page.sequence,
				bytes  = server.scratch_checkpoint[:],
			}
			if !rep_chunk_server_emit_message(server.chunk_server, client, message) {
				all_sent = false
				continue
			}
			terrain_server_add_terrain_bytes(&server.scratch_bytes, client, wire_size)
			messages += 1
		}
		page.last_resend_tick = tick
		if !all_sent do ok = false
		// Keep `needs_resend` set while the page has deformation: periodic
		// checkpoint resends are the convergence safety net when a command
		// batch is dropped or lost.
	}
	return messages, ok
}

// rep_terrain_server_update runs one server tick for deformation replication:
// persist dirty pages, compact regions (bumping chunk epochs), coalesce and
// emit command batches to interested subscribers, then resend checkpoints.
rep_terrain_server_update :: proc(
	server: ^Rep_Terrain_Server,
	tick: u64,
) -> (messages: int, ok: bool) {
	if server == nil || server.world == nil || server.chunk_server == nil {
		return 0, false
	}
	server.tick = tick
	ok = true
	if !terrain_server_persist_dirty_pages(server) do ok = false
	_, compact_ok := terrain_server_compact_regions(server, tick)
	if !compact_ok do ok = false

	clear(&server.scratch_bytes)
	event_messages, event_ok := terrain_server_flush_pending_events(server)
	messages += event_messages
	if !event_ok do ok = false

	// Free the drained events.
	for &event in server.pending_events do delete(event.pages)
	clear(&server.pending_events)

	resend_messages, resend_ok := terrain_server_resend_checkpoints(server, tick)
	messages += resend_messages
	if !resend_ok do ok = false
	return messages, ok
}

// ============================================================================
// Client
// ============================================================================

Rep_Terrain_Client :: struct {
	allocator:        runtime.Allocator,
	backend:          Terrain_Deform_Backend,
	regions:          map[u32]u64,
	pages:            map[Terrain_Page_Key]u64,
	deferred:         map[ECS.Chunk_ID][dynamic]Terrain_Brush_Command,
	scratch_commands: [dynamic]Terrain_Brush_Command,
	scratch_samples:  [dynamic]i16,
}

rep_terrain_client_init :: proc(
	client: ^Rep_Terrain_Client,
	backend: Terrain_Deform_Backend,
	allocator := context.allocator,
) -> bool {
	if client == nil do return false
	if client.allocator.procedure != nil do return false
	if backend.apply_command == nil && backend.apply_page == nil do return false
	client^ = {}
	client.allocator = allocator
	client.backend = backend
	client.regions = make(map[u32]u64, allocator)
	client.pages = make(map[Terrain_Page_Key]u64, allocator)
	client.deferred = make(map[ECS.Chunk_ID][dynamic]Terrain_Brush_Command, allocator)
	client.scratch_commands = make([dynamic]Terrain_Brush_Command, 0, 8, allocator)
	client.scratch_samples = make([dynamic]i16, 0, TERRAIN_DEFORM_MAX_PAGE_SAMPLES, allocator)
	return true
}

rep_terrain_client_destroy :: proc(client: ^Rep_Terrain_Client) {
	if client == nil do return
	if client.allocator.procedure == nil do return
	for chunk in client.deferred {
		list := client.deferred[chunk]
		delete(list)
	}
	delete(client.deferred)
	delete(client.regions)
	delete(client.pages)
	delete(client.scratch_commands)
	delete(client.scratch_samples)
	client^ = {}
}

rep_terrain_client_set_backend :: proc(
	client: ^Rep_Terrain_Client,
	backend: Terrain_Deform_Backend,
) -> bool {
	if client == nil do return false
	client.backend = backend
	return true
}

rep_terrain_client_apply_checkpoint :: proc(
	client: ^Rep_Terrain_Client,
	data: []u8,
) -> bool {
	if client == nil || client.backend.apply_page == nil do return false
	page: Terrain_Deform_Page
	if !rep_terrain_decode_checkpoint(data, &page, &client.scratch_samples) do return false
	known := client.pages[page.key]
	if page.sequence < known do return true
	if !client.backend.apply_page(client.backend.user, &page) do return false
	client.pages[page.key] = page.sequence
	if page.sequence > client.regions[page.key.region] {
		client.regions[page.key.region] = page.sequence
	}
	return true
}

@(private = "file")
terrain_client_apply_one :: proc(
	client: ^Rep_Terrain_Client,
	command: Terrain_Brush_Command,
) -> bool {
	current := client.regions[command.region]
	if command.sequence != 0 && command.sequence <= current {
		return true
	}
	if client.backend.apply_command == nil do return false
	_ = client.backend.apply_command(client.backend.user, command)
	if command.sequence > current {
		client.regions[command.region] = command.sequence
	}
	return true
}

rep_terrain_client_apply_commands :: proc(
	client: ^Rep_Terrain_Client,
	data: []u8,
) -> bool {
	if client == nil do return false
	if !rep_terrain_decode_commands(data, &client.scratch_commands) do return false
	for command in client.scratch_commands {
		if !terrain_client_apply_one(client, command) do return false
	}
	return true
}

// rep_terrain_client_queue_commands decodes a live command batch and holds it
// until the chunk's snapshot completes, keeping the snapshot checkpoint the
// baseline and replaying commands newer than it after SnapshotEnd.
rep_terrain_client_queue_commands :: proc(
	client: ^Rep_Terrain_Client,
	chunk: ECS.Chunk_ID,
	data: []u8,
) -> bool {
	if client == nil do return false
	if !rep_terrain_decode_commands(data, &client.scratch_commands) do return false
	list := client.deferred[chunk]
	if cap(list) == 0 {
		list = make([dynamic]Terrain_Brush_Command, 0, 4, client.allocator)
	}
	append(&list, ..client.scratch_commands[:])
	client.deferred[chunk] = list
	return true
}

rep_terrain_client_flush_deferred :: proc(
	client: ^Rep_Terrain_Client,
	chunk: ECS.Chunk_ID,
) -> bool {
	if client == nil do return true
	list, exists := client.deferred[chunk]
	if !exists do return true
	delete_key(&client.deferred, chunk)
	defer delete(list)
	for command in list {
		if !terrain_client_apply_one(client, command) do return false
	}
	return true
}

rep_terrain_client_clear_deferred :: proc(
	client: ^Rep_Terrain_Client,
	chunk: ECS.Chunk_ID,
) {
	if client == nil do return
	list, exists := client.deferred[chunk]
	if !exists do return
	delete_key(&client.deferred, chunk)
	delete(list)
}
