// Pins terrain deformation networking: quantized brush commands replicate
// reliable-ordered to interested subscribers, coalesce per region and tick,
// hard surfaces are true no-ops, seeded noise is deterministic across clients,
// per-page checkpoints converge late joiners, periodic checkpoint resends
// recover loss, budgets drop cosmetic dabs first, and compaction bumps chunk
// epochs while persisting pages for restart.

package BF_REP

import "base:runtime"
import "core:math"
import "core:testing"
import mth "../../Core/BF_Math"
import ECS "../BF_ECS"
import ode "../BF_ECS/ode_ecs/src"

@(private)
Deform_Test_Page :: struct {
	width:   u16,
	height:  u16,
	samples: [dynamic]f32,
}

@(private)
Deform_Test_Data :: struct {
	allocator:   runtime.Allocator,
	pages:       map[Terrain_Page_Key]^Deform_Test_Page,
	capture:     [dynamic]i16,
	hard:        bool,
	cell_size:   f32,
	page_cells:  u32,
	dirty_count: int,
}

@(private)
Deform_Test_Disk :: struct {
	allocator: runtime.Allocator,
	files:     map[Terrain_Page_Key][]u8,
}

@(private)
Deform_Test_Server_Context :: struct {
	data: ^Deform_Test_Data,
	disk: ^Deform_Test_Disk,
}

@(private)
deform_test_data_init :: proc(data: ^Deform_Test_Data, allocator := context.allocator) {
	data^ = {}
	data.allocator = allocator
	data.pages = make(map[Terrain_Page_Key]^Deform_Test_Page, allocator)
	data.capture = make([dynamic]i16, 0, TERRAIN_DEFORM_MAX_PAGE_SAMPLES, allocator)
	data.cell_size = 1
	data.page_cells = TERRAIN_DEFORM_PAGE_CELLS
}

@(private)
deform_test_data_destroy :: proc(data: ^Deform_Test_Data) {
	if data == nil || data.allocator.procedure == nil do return
	for _, page in data.pages {
		delete(page.samples)
		free(page, data.allocator)
	}
	delete(data.pages)
	delete(data.capture)
	data^ = {}
}

@(private)
deform_test_data_ensure_page :: proc(
	data: ^Deform_Test_Data,
	key: Terrain_Page_Key,
) -> ^Deform_Test_Page {
	if existing, exists := data.pages[key]; exists do return existing
	page := new(Deform_Test_Page, data.allocator)
	page.width = u16(data.page_cells)
	page.height = u16(data.page_cells)
	page.samples = make(
		[dynamic]f32,
		int(page.width) * int(page.height),
		int(page.width) * int(page.height),
		data.allocator,
	)
	for &v in page.samples do v = 0
	data.pages[key] = page
	return page
}

@(private)
deform_test_disk_init :: proc(disk: ^Deform_Test_Disk, allocator := context.allocator) {
	disk^ = {}
	disk.allocator = allocator
	disk.files = make(map[Terrain_Page_Key][]u8, allocator)
}

@(private)
deform_test_disk_destroy :: proc(disk: ^Deform_Test_Disk) {
	if disk == nil || disk.allocator.procedure == nil do return
	for _, bytes in disk.files do delete(bytes, disk.allocator)
	delete(disk.files)
	disk^ = {}
}

@(private)
deform_test_noise :: proc(seed: u32, x, z: f32, octaves: u32) -> f32 {
	oct := octaves == 0 ? u32(1) : octaves
	sum, norm, amp, freq: f32 = 0, 0, 1, 1
	for o in 0 ..< oct {
		ix := i32(math.floor(x * freq))
		iz := i32(math.floor(z * freq))
		h := u64(seed) * 0x9E3779B97F4A7C15
		h ~= u64(u32(ix)) * 0xBF58476D1CE4E5B9
		h ~= u64(u32(iz)) * 0x94D049BB133111EB
		h = (h ~ (h >> 30)) * 0xBF58476D1CE4E5B9
		h = (h ~ (h >> 27)) * 0x94D049BB133111EB
		h = h ~ (h >> 31)
		v := f32(h & 0xFFFF) / f32(0xFFFF) * 2 - 1
		sum += v * amp
		norm += amp
		amp *= 0.5
		freq *= 2
	}
	return norm > 0 ? sum / norm : 0
}

@(private)
deform_test_apply_command :: proc(data: ^Deform_Test_Data, command: Terrain_Brush_Command) -> bool {
	if data == nil || data.hard do return false
	center_x := f32(command.center_x) / TERRAIN_BRUSH_POSITION_SCALE
	center_z := f32(command.center_z) / TERRAIN_BRUSH_POSITION_SCALE
	changed := false
	for key, page in data.pages {
		for z in 0 ..< int(page.height) {
			wz := f32(key.page_z * data.page_cells + u32(z)) * data.cell_size
			for x in 0 ..< int(page.width) {
				wx := f32(key.page_x * data.page_cells + u32(x)) * data.cell_size
				dx := wx - center_x
				dz := wz - center_z
				d := math.sqrt(dx * dx + dz * dz) / command.radius
				if d >= 1 do continue
				w := 1 - d
				edge := clamp(command.falloff, 0, 1)
				weight := w * (1 - edge) + w * w * (3 - 2 * w) * edge
				if weight <= 0 do continue
				idx := z * int(page.width) + x
				old := page.samples[idx]
				delta := old
				noise: f32 = 1
				if command.noise_amplitude != 0 {
					n := deform_test_noise(
						command.seed,
						wx * command.noise_frequency,
						wz * command.noise_frequency,
						command.noise_octaves,
					)
					noise = 1 + command.noise_amplitude * n
				}
				switch command.tool {
				case .Raise:
					delta += command.strength * weight * noise
				case .Lower:
					delta -= command.strength * weight * noise
				case .Stamp:
					delta += command.strength * weight * weight * noise
				case .Squash:
					delta -= command.strength * weight * noise
				case .Smooth:
					delta += command.strength * 0.05 * weight * noise
				case .Flatten:
					delta += command.strength * 0.02 * weight * noise
				}
				switch command.tool {
				case .Raise, .Lower, .Stamp, .Squash:
					if command.max_depth > 0 {
						delta = clamp(delta, -command.max_depth, command.max_depth)
					}
				case .Smooth, .Flatten:
				}
				if delta == old do continue
				page.samples[idx] = delta
				changed = true
			}
		}
	}
	if changed do data.dirty_count += 1
	return changed
}

@(private)
deform_test_collect_pages :: proc(
	data: ^Deform_Test_Data,
	command: Terrain_Brush_Command,
	out: ^[dynamic]Terrain_Page_Key,
) -> bool {
	center_x := f32(command.center_x) / TERRAIN_BRUSH_POSITION_SCALE
	center_z := f32(command.center_z) / TERRAIN_BRUSH_POSITION_SCALE
	radius := command.radius
	span := f32(data.page_cells) * data.cell_size
	for key in data.pages {
		x0 := f32(key.page_x) * span
		x1 := f32(key.page_x + 1) * span
		z0 := f32(key.page_z) * span
		z1 := f32(key.page_z + 1) * span
		if center_x + radius < x0 || center_x - radius >= x1 do continue
		if center_z + radius < z0 || center_z - radius >= z1 do continue
		append(out, key)
	}
	return true
}

@(private)
deform_test_capture_page :: proc(
	data: ^Deform_Test_Data,
	key: Terrain_Page_Key,
	out: ^Terrain_Deform_Page,
) -> bool {
	page := deform_test_data_ensure_page(data, key)
	n := len(page.samples)
	if n == 0 do return false
	min_v, max_v := page.samples[0], page.samples[0]
	for v in page.samples[1:] {
		min_v = min(min_v, v)
		max_v = max(max_v, v)
	}
	offset := (min_v + max_v) * 0.5
	scale := (max_v - min_v) / (2 * 32767)
	if scale < 1e-8 do scale = 0
	if len(data.capture) != n do resize(&data.capture, n)
	for i in 0 ..< n {
		q: i32
		if scale > 0 {
			q = i32(math.floor((page.samples[i] - offset) / scale + 0.5))
		}
		data.capture[i] = i16(clamp(q, -32768, 32767))
	}
	out^ = Terrain_Deform_Page {
		width   = page.width,
		height  = page.height,
		offset  = offset,
		scale   = scale,
		samples = data.capture[:],
	}
	return true
}

@(private)
deform_test_apply_page :: proc(data: ^Deform_Test_Data, src: ^Terrain_Deform_Page) -> bool {
	if data == nil || src == nil do return false
	dst := deform_test_data_ensure_page(data, src.key)
	count := int(src.width) * int(src.height)
	if int(dst.width) != int(src.width) || int(dst.height) != int(src.height) ||
	   len(dst.samples) != count {
		dst.width = src.width
		dst.height = src.height
		resize(&dst.samples, count)
		for &v in dst.samples do v = 0
	}
	for i in 0 ..< min(len(dst.samples), len(src.samples)) {
		dst.samples[i] = src.offset + f32(src.samples[i]) * src.scale
	}
	return true
}

@(private)
deform_test_sb_apply_command :: proc(user: rawptr, command: Terrain_Brush_Command) -> bool {
	ctx := cast(^Deform_Test_Server_Context)user
	if ctx == nil do return false
	return deform_test_apply_command(ctx.data, command)
}

@(private)
deform_test_sb_collect_pages :: proc(
	user: rawptr,
	command: Terrain_Brush_Command,
	out: ^[dynamic]Terrain_Page_Key,
) -> bool {
	ctx := cast(^Deform_Test_Server_Context)user
	if ctx == nil do return false
	return deform_test_collect_pages(ctx.data, command, out)
}

@(private)
deform_test_sb_capture_page :: proc(
	user: rawptr,
	key: Terrain_Page_Key,
	out: ^Terrain_Deform_Page,
) -> bool {
	ctx := cast(^Deform_Test_Server_Context)user
	if ctx == nil do return false
	return deform_test_capture_page(ctx.data, key, out)
}

@(private)
deform_test_sb_apply_page :: proc(user: rawptr, page: ^Terrain_Deform_Page) -> bool {
	ctx := cast(^Deform_Test_Server_Context)user
	if ctx == nil do return false
	return deform_test_apply_page(ctx.data, page)
}

@(private)
deform_test_sb_persist_page :: proc(
	user: rawptr,
	key: Terrain_Page_Key,
	data: []u8,
) -> bool {
	ctx := cast(^Deform_Test_Server_Context)user
	if ctx == nil || ctx.disk == nil do return false
	if old, exists := ctx.disk.files[key]; exists {
		delete(old, ctx.disk.allocator)
		delete_key(&ctx.disk.files, key)
	}
	copied := make([]u8, len(data), ctx.disk.allocator)
	copy(copied, data)
	ctx.disk.files[key] = copied
	return true
}

@(private)
deform_test_sb_load_page :: proc(
	user: rawptr,
	key: Terrain_Page_Key,
	out: ^[dynamic]u8,
) -> bool {
	ctx := cast(^Deform_Test_Server_Context)user
	if ctx == nil || ctx.disk == nil do return false
	bytes, exists := ctx.disk.files[key]
	if !exists do return false
	clear(out)
	append(out, ..bytes)
	return true
}

@(private)
deform_test_cb_apply_command :: proc(user: rawptr, command: Terrain_Brush_Command) -> bool {
	return deform_test_apply_command(cast(^Deform_Test_Data)user, command)
}

@(private)
deform_test_cb_apply_page :: proc(user: rawptr, page: ^Terrain_Deform_Page) -> bool {
	return deform_test_apply_page(cast(^Deform_Test_Data)user, page)
}

@(private)
deform_test_server_backend :: proc(
	ctx: ^Deform_Test_Server_Context,
) -> Terrain_Deform_Backend {
	return Terrain_Deform_Backend {
		user                  = rawptr(ctx),
		apply_command         = deform_test_sb_apply_command,
		collect_command_pages = deform_test_sb_collect_pages,
		capture_page          = deform_test_sb_capture_page,
		apply_page            = deform_test_sb_apply_page,
		persist_page          = deform_test_sb_persist_page,
		load_page             = deform_test_sb_load_page,
	}
}

@(private)
deform_test_client_backend :: proc(data: ^Deform_Test_Data) -> Terrain_Deform_Backend {
	return Terrain_Deform_Backend {
		user          = rawptr(data),
		apply_command = deform_test_cb_apply_command,
		apply_page    = deform_test_cb_apply_page,
	}
}

@(private)
Deform_Test_Client :: struct {
	id:      Client_ID,
	world:   ^ECS.World,
	state:   Rep_Client_State,
	chunk:   Rep_Chunk_Client,
	terrain: Rep_Terrain_Client,
	data:    Deform_Test_Data,
	codecs:  Rep_Codec_Registry,
}

@(private)
Deform_Test_Env :: struct {
	allocator:        runtime.Allocator,
	server_world:     ^ECS.World,
	rep_table:        ode.Table(Rep_Component),
	server_codecs:    Rep_Codec_Registry,
	manager:          Interest_Manager,
	server:           Rep_Chunk_Server,
	server_data:      Deform_Test_Data,
	server_disk:      Deform_Test_Disk,
	server_ctx:       Deform_Test_Server_Context,
	server_terrain:   Rep_Terrain_Server,
	terrain_attached: bool,
	clients:          map[Client_ID]^Deform_Test_Client,
	tick:             u64,
	request_seq:      u64,
}

@(private)
deform_test_env_init :: proc(
	env: ^Deform_Test_Env,
	terrain_settings := TERRAIN_SERVER_DEFAULT_SETTINGS,
	chunk_settings := CHUNK_SERVER_DEFAULT_SETTINGS,
	allocator := context.allocator,
) -> bool {
	env^ = {}
	env.allocator = allocator
	settings := ECS.WORLD_DEFAULT_SETTINGS
	settings.entities_capacity = 64
	settings.builtin_capacity = 16
	env.server_world = ECS.world_create(settings, allocator)
	if env.server_world == nil do return false
	if ode.table__init(&env.rep_table, &env.server_world.gameplay.ecs, 64) != nil do return false
	if !rep_codec_registry_init(&env.server_codecs, allocator) do return false
	if !interest_manager_init(
		&env.manager, env.server_world, INTEREST_MANAGER_DEFAULT_SETTINGS, allocator,
	) {
		return false
	}
	if !rep_chunk_server_init(
		&env.server, env.server_world, &env.rep_table, &env.server_codecs,
		&env.manager, chunk_settings, allocator,
	) {
		return false
	}
	deform_test_data_init(&env.server_data, allocator)
	deform_test_disk_init(&env.server_disk, allocator)
	env.server_ctx = Deform_Test_Server_Context{data = &env.server_data, disk = &env.server_disk}
	if !rep_terrain_server_init(
		&env.server_terrain, &env.server, deform_test_server_backend(&env.server_ctx),
		terrain_settings, allocator,
	) {
		return false
	}
	rep_chunk_server_set_terrain(&env.server, &env.server_terrain)
	env.terrain_attached = true
	env.clients = make(map[Client_ID]^Deform_Test_Client, allocator)
	return true
}

@(private)
deform_test_env_destroy :: proc(env: ^Deform_Test_Env) {
	if env == nil do return
	for _, client in env.clients {
		rep_chunk_client_destroy(&client.chunk)
		rep_terrain_client_destroy(&client.terrain)
		rep_client_state_destroy(&client.state)
		rep_codec_registry_destroy(&client.codecs)
		deform_test_data_destroy(&client.data)
		if client.world != nil do ECS.world_destroy(client.world)
		free(client, env.allocator)
	}
	delete(env.clients)
	if env.terrain_attached do rep_terrain_server_destroy(&env.server_terrain)
	rep_chunk_server_destroy(&env.server)
	interest_manager_destroy(&env.manager)
	rep_codec_registry_destroy(&env.server_codecs)
	deform_test_data_destroy(&env.server_data)
	deform_test_disk_destroy(&env.server_disk)
	if env.server_world != nil do ECS.world_destroy(env.server_world)
	env^ = {}
}

@(private)
deform_test_client_create :: proc(
	env: ^Deform_Test_Env,
	id: Client_ID,
) -> ^Deform_Test_Client {
	if env == nil || id == CLIENT_SERVER do return nil
	if existing, exists := env.clients[id]; exists do return existing
	client := new(Deform_Test_Client, env.allocator)
	client^ = {id = id}
	settings := ECS.WORLD_DEFAULT_SETTINGS
	settings.entities_capacity = 64
	settings.builtin_capacity = 16
	client.world = ECS.world_create(settings, env.allocator)
	if client.world == nil {
		free(client, env.allocator)
		return nil
	}
	if !rep_client_state_init(&client.state, client.world, env.allocator) do return nil
	if !rep_codec_registry_init(&client.codecs, env.allocator) do return nil
	if !rep_chunk_client_init(&client.chunk, &client.state, &client.codecs, env.allocator) {
		return nil
	}
	deform_test_data_init(&client.data, env.allocator)
	for key in env.server_data.pages do deform_test_data_ensure_page(&client.data, key)
	if !rep_terrain_client_init(
		&client.terrain, deform_test_client_backend(&client.data), env.allocator,
	) {
		return nil
	}
	rep_chunk_client_set_terrain(&client.chunk, &client.terrain)
	if interest_manager_register_client(&env.manager, id) != .None {
		return nil
	}
	env.clients[id] = client
	return client
}

@(private)
deform_test_register_chunk :: proc(env: ^Deform_Test_Env, chunk: ECS.Chunk_ID) -> bool {
	idx := ECS.world_chunk_index(env.server_world)
	if idx == nil do return false
	if ECS.chunk_index_get(idx, chunk) == nil {
		bounds := ECS.chunk_calculate_bounds(chunk, idx.settings.chunk_size)
		if ECS.chunk_index_register(idx, chunk, bounds) == nil do return false
	}
	return ECS.chunk_index_toggle_state(idx, chunk, .Replicated, true)
}

@(private)
deform_test_bind_page :: proc(
	env: ^Deform_Test_Env,
	key: Terrain_Page_Key,
	chunk: ECS.Chunk_ID,
) -> bool {
	deform_test_data_ensure_page(&env.server_data, key)
	for _, client in env.clients do deform_test_data_ensure_page(&client.data, key)
	return rep_terrain_server_bind_page(&env.server_terrain, key, chunk)
}

@(private)
Deform_Test_Drain_Result :: struct {
	applied:             int,
	errors:              int,
	first_error:         Chunk_Client_Error,
	terrain_commands:    int,
	terrain_checkpoints: int,
	snapshot_pages:      int,
}

@(private)
deform_test_drain :: proc(env: ^Deform_Test_Env, ack := true) -> Deform_Test_Drain_Result {
	result: Deform_Test_Drain_Result
	for i in 0 ..< len(env.server.outbox) {
		message := &env.server.outbox[i]
		client, has_client := env.clients[message.client]
		if !has_client do continue
		err := rep_chunk_client_apply_message(&client.chunk, message)
		if err != .None {
			result.errors += 1
			if result.first_error == .None do result.first_error = err
			continue
		}
		result.applied += 1
		switch message.kind {
		case .SnapshotPage:
			result.snapshot_pages += 1
		case .TerrainCommand:
			result.terrain_commands += 1
		case .TerrainCheckpoint:
			result.terrain_checkpoints += 1
		case .Delta:
			if ack {
				_ = rep_chunk_server_ack(
					&env.server, message.client, message.chunk, message.seq,
				)
			}
		case .Granted, .Denied, .EpochChanged, .SnapshotBegin, .SnapshotEnd:
		}
	}
	rep_chunk_server_clear_outbox(&env.server)
	return result
}

@(private)
deform_test_update :: proc(env: ^Deform_Test_Env) -> (messages: int, ok: bool) {
	env.tick += 1
	messages, ok = rep_chunk_server_update(&env.server, env.tick)
	ECS.world_revision_clear_dirty(env.server_world)
	return messages, ok
}

@(private)
deform_test_step :: proc(env: ^Deform_Test_Env) -> (messages: int, ok: bool, drain: Deform_Test_Drain_Result) {
	messages, ok = deform_test_update(env)
	drain = deform_test_drain(env)
	return
}

@(private)
deform_test_request :: proc(
	env: ^Deform_Test_Env,
	client: Client_ID,
	chunks: []ECS.Chunk_ID,
	release: []ECS.Chunk_ID = nil,
) -> bool {
	env.request_seq += 1
	request := Chunk_Request {
		chunks  = chunks,
		release = release,
		seq     = env.request_seq,
	}
	return rep_chunk_server_handle_request(&env.server, client, &request)
}

@(private)
deform_test_subscribe :: proc(
	env: ^Deform_Test_Env,
	client: Client_ID,
	chunks: []ECS.Chunk_ID,
) -> bool {
	if !deform_test_request(env, client, chunks) do return false
	for _ in 0 ..< 128 {
		_, ok, _ := deform_test_step(env)
		if !ok do return false
		all_active := true
		for chunk in chunks {
			sub := interest_manager_find_subscription(&env.manager, client, chunk)
			if sub == nil || sub.state != .Active {
				all_active = false
				break
			}
		}
		if all_active do return true
	}
	return false
}

@(private)
deform_test_chunk :: proc(x: f32) -> ECS.Chunk_ID {
	return ECS.chunk_calculate_from_position(mth.Vec3{x, 0, 0}, 64)
}

@(private)
deform_test_center :: proc(value: f32) -> i32 {
	return i32(math.floor(value * TERRAIN_BRUSH_POSITION_SCALE + 0.5))
}

@(private)
deform_test_command :: proc(
	tool: Terrain_Brush_Tool,
	center_x, center_z: f32,
	radius, strength, falloff: f32,
	sequence: u64,
	region: u32,
) -> Terrain_Brush_Command {
	return Terrain_Brush_Command {
		tool     = tool,
		center_x = deform_test_center(center_x),
		center_z = deform_test_center(center_z),
		radius   = radius,
		strength = strength,
		falloff  = falloff,
		sequence = sequence,
		region   = region,
	}
}

@(private)
deform_test_delta_at :: proc(
	data: ^Deform_Test_Data,
	region: u32,
	wx, wz: f32,
) -> f32 {
	ix := i32(math.floor(wx / data.cell_size + 0.5))
	iz := i32(math.floor(wz / data.cell_size + 0.5))
	if ix < 0 || iz < 0 do return 0
	uix := u32(ix)
	uiz := u32(iz)
	key := Terrain_Page_Key {
		region = region,
		page_x = uix / data.page_cells,
		page_z = uiz / data.page_cells,
	}
	page, exists := data.pages[key]
	if !exists do return 0
	lx := int(uix % data.page_cells)
	lz := int(uiz % data.page_cells)
	if lx >= int(page.width) || lz >= int(page.height) do return 0
	return page.samples[lz * int(page.width) + lx]
}

@(private)
deform_test_worst_diff :: proc(
	a, b: ^Deform_Test_Data,
	region: u32,
) -> f32 {
	worst: f32
	for key, pa in a.pages {
		if key.region != region do continue
		pb, exists := b.pages[key]
		if !exists {
			for v in pa.samples do worst = max(worst, abs(v))
			continue
		}
		for i in 0 ..< min(len(pa.samples), len(pb.samples)) {
			worst = max(worst, abs(pa.samples[i] - pb.samples[i]))
		}
	}
	return worst
}

@(private)
deform_test_page_diff :: proc(
	a, b: ^Deform_Test_Data,
	key: Terrain_Page_Key,
) -> f32 {
	pa := a.pages[key]
	pb := b.pages[key]
	worst: f32
	if pa == nil || pb == nil do return 1e9
	for i in 0 ..< min(len(pa.samples), len(pb.samples)) {
		worst = max(worst, abs(pa.samples[i] - pb.samples[i]))
	}
	return worst
}

@(private)
deform_test_quant_error :: proc(data: ^Deform_Test_Data, region: u32) -> f32 {
	worst: f32
	for key, page in data.pages {
		if key.region != region || len(page.samples) == 0 do continue
		min_v, max_v := page.samples[0], page.samples[0]
		for v in page.samples[1:] {
			min_v = min(min_v, v)
			max_v = max(max_v, v)
		}
		error := (max_v - min_v) / (2 * 32767)
		worst = max(worst, error)
	}
	return worst + 1e-5
}

@(private)
deform_test_first_message :: proc(
	server: ^Rep_Chunk_Server,
	kind: Chunk_Server_Message_Kind,
	client: Client_ID = CLIENT_SERVER,
) -> ^Chunk_Server_Message {
	for i in 0 ..< len(server.outbox) {
		message := &server.outbox[i]
		if message.kind != kind do continue
		if client != CLIENT_SERVER && message.client != client do continue
		return message
	}
	return nil
}

@(test)
terrain_deform_wire_roundtrip_quantization :: proc(t: ^testing.T) {
	command := deform_test_command(.Squash, 32.5, -12.25, 8, 2.5, 0.6, 42, 7)
	command.seed = 123456
	command.profile_id = 99
	command.noise_amplitude = 0.5
	command.noise_frequency = 0.35
	command.noise_octaves = 3
	command.rim_offset = 0.7
	command.rim_width = 0.2
	command.rim_gain = 1
	command.max_depth = 3

	canonical := rep_terrain_command_quantize(command)
	testing.expect(t, rep_terrain_command_valid(canonical))
	testing.expect_value(t, canonical.tool, command.tool)
	testing.expect_value(t, canonical.center_x, command.center_x)
	testing.expect_value(t, canonical.center_z, command.center_z)
	testing.expect_value(t, canonical.sequence, command.sequence)
	testing.expect_value(t, canonical.region, command.region)
	testing.expect_value(t, canonical.seed, command.seed)
	testing.expect_value(t, canonical.profile_id, command.profile_id)
	testing.expect_value(t, canonical.noise_octaves, command.noise_octaves)
	testing.expect(t, abs(canonical.radius - command.radius) < 0.01)

	out: [dynamic]u8
	defer delete(out)
	commands := [2]Terrain_Brush_Command{command, deform_test_command(.Raise, 64, 64, 16, 1, 0.5, 43, 8)}
	testing.expect(t, rep_terrain_encode_commands(commands[:], &out))
	decoded: [dynamic]Terrain_Brush_Command
	defer delete(decoded)
	testing.expect(t, rep_terrain_decode_commands(out[:], &decoded))
	testing.expect_value(t, len(decoded), 2)
	if len(decoded) == 2 {
		testing.expect_value(t, decoded[0], canonical)
		testing.expect_value(t, decoded[0].seed, u32(123456))
		testing.expect_value(t, decoded[0].profile_id, u32(99))
		testing.expect_value(t, decoded[0].rim_offset, rep_terrain_command_quantize(command).rim_offset)
	}

	// Truncated and trailing-byte payloads are rejected.
	testing.expect(t, !rep_terrain_decode_commands(out[:len(out) - 1], &decoded))
	append(&out, 0)
	testing.expect(t, !rep_terrain_decode_commands(out[:], &decoded))
	resize(&out, len(out) - 1)

	// Page checkpoint round trip.
	page := Terrain_Deform_Page {
		key      = Terrain_Page_Key{region = 7, page_x = 1, page_z = 2},
		width    = 3,
		height   = 2,
		offset   = 0.25,
		scale    = 0.001,
		sequence = 91,
		samples  = []i16{-32768, -12, 0, 17, 1024, 32767},
	}
	checkpoint_bytes: [dynamic]u8
	defer delete(checkpoint_bytes)
	testing.expect(t, rep_terrain_encode_checkpoint(&page, &checkpoint_bytes))
	decoded_page: Terrain_Deform_Page
	samples: [dynamic]i16
	defer delete(samples)
	testing.expect(t, rep_terrain_decode_checkpoint(checkpoint_bytes[:], &decoded_page, &samples))
	testing.expect_value(t, decoded_page.key, page.key)
	testing.expect_value(t, decoded_page.width, page.width)
	testing.expect_value(t, decoded_page.height, page.height)
	testing.expect_value(t, decoded_page.offset, page.offset)
	testing.expect_value(t, decoded_page.scale, page.scale)
	testing.expect_value(t, decoded_page.sequence, page.sequence)
	testing.expect_value(t, len(decoded_page.samples), len(page.samples))
	if len(decoded_page.samples) == len(page.samples) {
		for sample, i in page.samples {
			testing.expect_value(t, decoded_page.samples[i], sample)
		}
	}
	checkpoint_bytes[0] = 0
	testing.expect(t, !rep_terrain_decode_checkpoint(checkpoint_bytes[:], &decoded_page, &samples))

	// Chunk message envelope carries the new kinds with opaque payloads.
	wire_out: [dynamic]u8
	defer delete(wire_out)
	message := Chunk_Server_Message {
		client = Client_ID(3),
		kind   = .TerrainCommand,
		chunk  = ECS.Chunk_ID(12),
		epoch  = ECS.Chunk_Epoch(5),
		seq    = 44,
		bytes  = out[:],
	}
	testing.expect(t, rep_wire_encode_chunk_message(&message, &wire_out))
	wire_in: Chunk_Server_Message
	testing.expect(t, rep_wire_decode_chunk_message(wire_out[:], &wire_in))
	defer rep_wire_free_chunk_message(&wire_in)
	testing.expect_value(t, wire_in.kind, Chunk_Server_Message_Kind.TerrainCommand)
	testing.expect_value(t, wire_in.chunk, ECS.Chunk_ID(12))
	testing.expect_value(t, wire_in.epoch, ECS.Chunk_Epoch(5))
	testing.expect_value(t, len(wire_in.bytes), len(out))
}

@(test)
terrain_deform_replicates_crater_and_hard_surface_is_noop :: proc(t: ^testing.T) {
	env: Deform_Test_Env
	if !deform_test_env_init(&env) {
		testing.fail(t)
		return
	}
	defer deform_test_env_destroy(&env)

	region: u32 = 7
	page_a := Terrain_Page_Key{region = region, page_x = 0, page_z = 0}
	page_b := Terrain_Page_Key{region = region, page_x = 1, page_z = 0}
	chunk_a := deform_test_chunk(0)
	chunk_b := deform_test_chunk(128)
	testing.expect(t, deform_test_register_chunk(&env, chunk_a))
	testing.expect(t, deform_test_register_chunk(&env, chunk_b))
	testing.expect(t, deform_test_bind_page(&env, page_a, chunk_a))
	testing.expect(t, deform_test_bind_page(&env, page_b, chunk_b))
	testing.expect(t, deform_test_client_create(&env, Client_ID(1)) != nil)
	testing.expect(t, deform_test_client_create(&env, Client_ID(2)) != nil)

	chunks_a := [1]ECS.Chunk_ID{chunk_a}
	chunks_b := [1]ECS.Chunk_ID{chunk_b}
	testing.expect(t, deform_test_subscribe(&env, Client_ID(1), chunks_a[:]))
	testing.expect(t, deform_test_subscribe(&env, Client_ID(2), chunks_b[:]))

	client_a := env.clients[Client_ID(1)]
	client_b := env.clients[Client_ID(2)]
	epoch_a := ECS.world_chunk_epoch(env.server_world, chunk_a)

	// A dab on page A only reaches the subscriber of chunk A.
	command := deform_test_command(.Raise, 32, 32, 8, 2, 1, 1, region)
	result := rep_terrain_server_apply_command(&env.server_terrain, command)
	testing.expect(t, result.accepted && result.dirty)
	testing.expect_value(t, result.sequence, u64(1))
	_, ok := deform_test_update(&env)
	testing.expect(t, ok)
	if msg := deform_test_first_message(&env.server, .TerrainCommand, Client_ID(1)); msg == nil {
		testing.fail_now(t, "subscriber should receive a terrain command")
	} else {
		testing.expect_value(t, msg.client, Client_ID(1))
	}
	testing.expect(t, deform_test_first_message(&env.server, .TerrainCommand, Client_ID(2)) == nil)
	drain_ok := deform_test_drain(&env)
	testing.expect_value(t, drain_ok.errors, 0)
	testing.expect(t, deform_test_delta_at(&client_a.data, region, 32, 32) > 0.5)
	testing.expect(t, deform_test_worst_diff(&env.server_data, &client_a.data, region) < 1e-5)
	testing.expect_value(t, deform_test_delta_at(&client_b.data, region, 32, 32), f32(0))
	testing.expect_value(t, ECS.world_chunk_epoch(env.server_world, chunk_a), epoch_a)

	// Hard surface: no delta, no command, no sequence burn, no epoch bump.
	saved_server := deform_test_delta_at(&env.server_data, region, 32, 32)
	saved_client := deform_test_delta_at(&client_a.data, region, 32, 32)
	env.server_data.hard = true
	hard_result := rep_terrain_server_apply_command(
		&env.server_terrain,
		deform_test_command(.Lower, 32, 32, 8, 2, 1, 2, region),
	)
	testing.expect(t, hard_result.accepted)
	testing.expect(t, !hard_result.dirty)
	_, ok = deform_test_update(&env)
	testing.expect(t, ok)
	testing.expect(t, deform_test_first_message(&env.server, .TerrainCommand, Client_ID(1)) == nil)
	testing.expect_value(t, deform_test_delta_at(&env.server_data, region, 32, 32), saved_server)
	_ = deform_test_drain(&env)
	testing.expect_value(t, deform_test_delta_at(&client_a.data, region, 32, 32), saved_client)
	testing.expect_value(t, ECS.world_chunk_epoch(env.server_world, chunk_a), epoch_a)
	env.server_data.hard = false

	// Sequence 2 was not consumed by the hard dab, so it still applies.
	soft_result := rep_terrain_server_apply_command(
		&env.server_terrain,
		deform_test_command(.Raise, 40, 32, 4, 1, 1, 2, region),
	)
	testing.expect(t, soft_result.accepted && soft_result.dirty)
	testing.expect_value(t, soft_result.sequence, u64(2))

	// A dab straddling the page border reaches both subscribed chunks.
	span_result := rep_terrain_server_apply_command(
		&env.server_terrain,
		deform_test_command(.Raise, 63, 32, 4, 1, 1, 3, region),
	)
	testing.expect(t, span_result.accepted && span_result.dirty)
	_, ok = deform_test_update(&env)
	testing.expect(t, ok)
	testing.expect(t, deform_test_first_message(&env.server, .TerrainCommand, Client_ID(1)) != nil)
	testing.expect(t, deform_test_first_message(&env.server, .TerrainCommand, Client_ID(2)) != nil)
	span_drain := deform_test_drain(&env)
	testing.expect_value(t, span_drain.errors, 0)
	testing.expect(t, deform_test_delta_at(&client_b.data, region, 64, 32) > 0)
	testing.expect(t, deform_test_page_diff(&env.server_data, &client_b.data, page_b) < 1e-5)
}

@(test)
terrain_deform_seeded_noise_and_late_join_convergence :: proc(t: ^testing.T) {
	env: Deform_Test_Env
	if !deform_test_env_init(&env) {
		testing.fail(t)
		return
	}
	defer deform_test_env_destroy(&env)

	region: u32 = 3
	page := Terrain_Page_Key{region = region, page_x = 0, page_z = 0}
	chunk := deform_test_chunk(0)
	testing.expect(t, deform_test_register_chunk(&env, chunk))
	testing.expect(t, deform_test_bind_page(&env, page, chunk))
	testing.expect(t, deform_test_client_create(&env, Client_ID(1)) != nil)
	chunks := [1]ECS.Chunk_ID{chunk}
	testing.expect(t, deform_test_subscribe(&env, Client_ID(1), chunks[:]))
	client_one := env.clients[Client_ID(1)]

	noisy := deform_test_command(.Raise, 32, 32, 12, 1, 0.5, 1, region)
	noisy.seed = 1234
	noisy.noise_amplitude = 0.5
	noisy.noise_frequency = 0.35
	noisy.noise_octaves = 2
	testing.expect(t, rep_terrain_server_apply_command(&env.server_terrain, noisy).dirty)
	_, ok, drain := deform_test_step(&env)
	testing.expect(t, ok)
	testing.expect_value(t, drain.errors, 0)
	testing.expect(t, drain.terrain_commands >= 1)
	testing.expect(t, deform_test_worst_diff(&env.server_data, &client_one.data, region) < 1e-5)
	center := deform_test_delta_at(&env.server_data, region, 32, 32)
	off_center := deform_test_delta_at(&env.server_data, region, 27.5, 32)
	testing.expect(t, abs(center - off_center) > 1e-4, "seeded noise varied the dab")

	// Late joiner gets the quantized page checkpoint in its chunk snapshot.
	testing.expect(t, deform_test_client_create(&env, Client_ID(2)) != nil)
	late := env.clients[Client_ID(2)]
	testing.expect(t, deform_test_subscribe(&env, Client_ID(2), chunks[:]))
	testing.expect(t, deform_test_delta_at(&late.data, region, 32, 32) > 0.5)
	tolerance := deform_test_quant_error(&env.server_data, region)
	testing.expectf(
		t,
		deform_test_worst_diff(&env.server_data, &late.data, region) <= tolerance,
		"late joiner within quantization budget",
	)

	// A second dab keeps both clients in lockstep.
	second := deform_test_command(.Lower, 34, 30, 6, 0.5, 1, 2, region)
	second.seed = 4321
	second.noise_amplitude = 0.25
	second.noise_frequency = 0.5
	second.noise_octaves = 1
	testing.expect(t, rep_terrain_server_apply_command(&env.server_terrain, second).dirty)
	_, ok, drain = deform_test_step(&env)
	testing.expect(t, ok)
	testing.expect_value(t, drain.errors, 0)
	testing.expect(t, deform_test_worst_diff(&env.server_data, &late.data, region) < 1e-5)
}

@(test)
terrain_deform_loss_recovery_budget_and_stale_replay :: proc(t: ^testing.T) {
	env: Deform_Test_Env
	terrain_settings := TERRAIN_SERVER_DEFAULT_SETTINGS
	terrain_settings.compaction_interval_ticks = 0
	terrain_settings.checkpoint_resend_ticks = 2
	if !deform_test_env_init(&env, terrain_settings) {
		testing.fail(t)
		return
	}
	defer deform_test_env_destroy(&env)

	region: u32 = 5
	page := Terrain_Page_Key{region = region, page_x = 0, page_z = 0}
	chunk := deform_test_chunk(0)
	testing.expect(t, deform_test_register_chunk(&env, chunk))
	testing.expect(t, deform_test_bind_page(&env, page, chunk))
	testing.expect(t, deform_test_client_create(&env, Client_ID(1)) != nil)
	chunks := [1]ECS.Chunk_ID{chunk}
	testing.expect(t, deform_test_subscribe(&env, Client_ID(1), chunks[:]))
	client := env.clients[Client_ID(1)]
	drain: Deform_Test_Drain_Result

	command := deform_test_command(.Raise, 32, 32, 8, 2, 1, 1, region)
	testing.expect(t, rep_terrain_server_apply_command(&env.server_terrain, command).dirty)

	// First update emits the command; drop it to simulate loss.
	_, ok := deform_test_update(&env)
	testing.expect(t, ok)
	command_message := deform_test_first_message(&env.server, .TerrainCommand, Client_ID(1))
	if command_message == nil {
		testing.fail_now(t, "expected a terrain command")
	}
	stale_bytes := make([]u8, len(command_message.bytes))
	defer delete(stale_bytes)
	copy(stale_bytes, command_message.bytes)
	// Skip the terrain command: deliver nothing from this outbox.
	for i in 0 ..< len(env.server.outbox) {
		message := &env.server.outbox[i]
		if message.kind == .TerrainCommand do continue
		if _, has := env.clients[message.client]; has {
			_ = rep_chunk_client_apply_message(&client.chunk, message)
		}
	}
	rep_chunk_server_clear_outbox(&env.server)
	testing.expect_value(t, deform_test_delta_at(&client.data, region, 32, 32), f32(0))

	// Periodic checkpoint resend recovers the dropped command within the
	// configured interval; dropping that resend recovers on the next one.
	_, ok = deform_test_update(&env)
	testing.expect(t, ok)
	first_checkpoint := deform_test_first_message(&env.server, .TerrainCheckpoint, Client_ID(1))
	if first_checkpoint == nil {
		testing.fail_now(t, "expected a checkpoint resend")
	}
	rep_chunk_server_clear_outbox(&env.server)
	testing.expect_value(t, deform_test_delta_at(&client.data, region, 32, 32), f32(0))
	// One more interval tick without advancing the page's resend stem would be
	// skipped; step until the resend is due again (the fake test tick already
	// advanced by 1, so the next tick satisfies the interval).
	_, ok = deform_test_update(&env)
	testing.expect(t, ok)
	_ = deform_test_drain(&env)
	_, ok, drain = deform_test_step(&env)
	testing.expect(t, ok)
	_ = drain
	testing.expect(t, deform_test_delta_at(&client.data, region, 32, 32) > 0.5)
	testing.expect(t, deform_test_worst_diff(&env.server_data, &client.data, region) <= deform_test_quant_error(&env.server_data, region))

	// Replaying a stale command is idempotent; the server rejects stale
	// sequences as well.
	before := deform_test_delta_at(&client.data, region, 32, 32)
	testing.expect(t, rep_terrain_client_apply_commands(&client.terrain, stale_bytes))
	testing.expect_value(t, deform_test_delta_at(&client.data, region, 32, 32), before)
	stale_result := rep_terrain_server_apply_command(&env.server_terrain, command)
	testing.expect(t, !stale_result.accepted)

	// Budget: coalesced Raise + Smooth batch drops the cosmetic Smooth when the
	// displacement core fits but the full batch does not.
	env.server_terrain.settings.checkpoint_resend_ticks = 100000
	raise_cmd := deform_test_command(.Raise, 40, 40, 6, 1, 1, 2, region)
	smooth_cmd := deform_test_command(.Smooth, 40, 40, 6, 1, 1, 3, region)
	testing.expect(t, rep_terrain_server_apply_command(&env.server_terrain, raise_cmd).dirty)
	testing.expect(t, rep_terrain_server_apply_command(&env.server_terrain, smooth_cmd).dirty)
	// Measure both payload sizes under the same quantization path the server uses.
	full_commands := [2]Terrain_Brush_Command{
		rep_terrain_command_quantize(raise_cmd),
		rep_terrain_command_quantize(smooth_cmd),
	}
	filtered_commands := [1]Terrain_Brush_Command{full_commands[0]}
	full_payload: [dynamic]u8
	defer delete(full_payload)
	filtered_payload: [dynamic]u8
	defer delete(filtered_payload)
	testing.expect(t, rep_terrain_encode_commands(full_commands[:], &full_payload))
	testing.expect(t, rep_terrain_encode_commands(filtered_commands[:], &filtered_payload))
	full_size := REP_CHUNK_MESSAGE_OVERHEAD + len(full_payload)
	filtered_size := REP_CHUNK_MESSAGE_OVERHEAD + len(filtered_payload)
	testing.expect(t, full_size > filtered_size)
	env.server_terrain.settings.max_bytes_per_client_tick = filtered_size + 1
	_, ok = deform_test_update(&env)
	testing.expect(t, ok)
	budget_message := deform_test_first_message(&env.server, .TerrainCommand, Client_ID(1))
	if budget_message == nil {
		testing.fail_now(t, "expected filtered command batch")
	} else {
		testing.expect(t, REP_CHUNK_MESSAGE_OVERHEAD + len(budget_message.bytes) <= filtered_size + 1)
		sent: [dynamic]Terrain_Brush_Command
		defer delete(sent)
		testing.expect(t, rep_terrain_decode_commands(budget_message.bytes[:], &sent))
		testing.expect_value(t, len(sent), 1)
		if len(sent) == 1 do testing.expect_value(t, sent[0].tool, Terrain_Brush_Tool.Raise)
	}
	drain = deform_test_drain(&env)
	testing.expect_value(t, drain.errors, 0)

	// Budget too small for any command: batch is dropped and the next checkpoint
	// resend (once budget permits) converges the client to the server truth.
	drop_cmd := deform_test_command(.Raise, 48, 48, 6, 1.5, 1, 4, region)
	testing.expect(t, rep_terrain_server_apply_command(&env.server_terrain, drop_cmd).dirty)
	env.server_terrain.settings.max_bytes_per_client_tick = 1
	_, ok = deform_test_update(&env)
	testing.expect(t, ok)
	testing.expect(t, deform_test_first_message(&env.server, .TerrainCommand, Client_ID(1)) == nil)
	rep_chunk_server_clear_outbox(&env.server)
	env.server_terrain.settings.max_bytes_per_client_tick = 0
	env.server_terrain.settings.checkpoint_resend_ticks = 1
	_, ok, drain = deform_test_step(&env)
	testing.expect(t, ok)
	testing.expect(t, drain.errors == 0)
	testing.expect(t, deform_test_worst_diff(&env.server_data, &client.data, region) <= deform_test_quant_error(&env.server_data, region))
}

@(test)
terrain_deform_compaction_epoch_and_restart_persistence :: proc(t: ^testing.T) {
	env: Deform_Test_Env
	terrain_settings := TERRAIN_SERVER_DEFAULT_SETTINGS
	terrain_settings.compaction_interval_ticks = 2
	terrain_settings.compaction_command_log = 64
	terrain_settings.checkpoint_resend_ticks = 100000
	if !deform_test_env_init(&env, terrain_settings) {
		testing.fail(t)
		return
	}
	defer deform_test_env_destroy(&env)

	region: u32 = 9
	page := Terrain_Page_Key{region = region, page_x = 0, page_z = 0}
	chunk := deform_test_chunk(0)
	testing.expect(t, deform_test_register_chunk(&env, chunk))
	testing.expect(t, deform_test_bind_page(&env, page, chunk))
	testing.expect(t, deform_test_client_create(&env, Client_ID(1)) != nil)
	chunks := [1]ECS.Chunk_ID{chunk}
	testing.expect(t, deform_test_subscribe(&env, Client_ID(1), chunks[:]))
	client := env.clients[Client_ID(1)]
	epoch_before := ECS.world_chunk_epoch(env.server_world, chunk)

	command := deform_test_command(.Raise, 32, 32, 8, 2, 1, 1, region)
	result := rep_terrain_server_apply_command(&env.server_terrain, command)
	testing.expect(t, result.accepted && result.dirty)
	region_state, has_region := env.server_terrain.regions[region]
	testing.expect(t, has_region)
	if !has_region do return
	region_state.last_compaction_tick = env.server_terrain.tick

	// First tick persists the page but has not compacted yet.
	_, ok := deform_test_update(&env)
	testing.expect(t, ok)
	drain := deform_test_drain(&env)
	testing.expect_value(t, drain.errors, 0)
	testing.expect_value(t, ECS.world_chunk_epoch(env.server_world, chunk), epoch_before)
	persisted, has_persisted := env.server_disk.files[page]
	testing.expect(t, has_persisted && len(persisted) > 0)

	// Second tick compacts: bumps the chunk epoch and triggers a fresh snapshot.
	_, ok = deform_test_update(&env)
	testing.expect(t, ok)
	epoch_after := ECS.world_chunk_epoch(env.server_world, chunk)
	testing.expect(t, epoch_after > epoch_before)
	testing.expect(t, deform_test_first_message(&env.server, .EpochChanged, Client_ID(1)) != nil)
	// Drain the resync snapshot across updates.
	for _ in 0 ..< 16 {
		d := deform_test_drain(&env)
		if d.errors > 0 do testing.fail_now(t, "resync snapshot apply failed")
		sub := interest_manager_find_subscription(&env.manager, Client_ID(1), chunk)
		if sub != nil && sub.state == .Active {
			break
		}
		_, ok = deform_test_update(&env)
		if !ok do testing.fail_now(t, "resync update failed")
	}
	testing.expect(t, deform_test_delta_at(&client.data, region, 32, 32) > 0.5)

	// Restart: a new server terrain backend loads the persisted page and
	// restores both the deltas and the region sequence.
	saved_delta := deform_test_delta_at(&env.server_data, region, 32, 32)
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
		testing.expect(t, false, "terrain server re-init failed")
		return
	}
	rep_chunk_server_set_terrain(&env.server, &env.server_terrain)
	env.terrain_attached = true
	testing.expect(t, rep_terrain_server_bind_page(&env.server_terrain, page, chunk))
	restored := deform_test_delta_at(&env.server_data, region, 32, 32)
	testing.expect(t, restored > 0.5)
	testing.expectf(
		t,
		abs(restored - saved_delta) <= deform_test_quant_error(&env.server_data, region),
		"restart restores within checkpoint quantization",
	)
	stale := rep_terrain_server_apply_command(&env.server_terrain, command)
	testing.expect(t, !stale.accepted)
	next := deform_test_command(.Lower, 32, 32, 8, 0.5, 1, 2, region)
	next_result := rep_terrain_server_apply_command(&env.server_terrain, next)
	testing.expect(t, next_result.accepted && next_result.dirty)
	testing.expect_value(t, next_result.sequence, u64(2))
}
