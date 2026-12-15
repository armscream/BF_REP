// BF_REP/Session.odin
//
// Engine-process replication session. BF_REP's module entry registers
// "BF_REP.Session" and a .PostUpdate game-domain DAG system. On the first game
// frame the system starts a HEADLESS server or a LOCAL listen server with a
// loopback host client, driving BF_ENet, Rep_Server, Rep_Chunk_Server and the
// interest manager on a fixed 60 Hz tick.

package BF_REP

import "base:runtime"
import "core:log"
import "core:time"
import Core "../../Core"
import ECS "../BF_ECS"
import enet "../BF_ENet"
import ode "../BF_ECS/ode_ecs/src"
import mth "../../Core/BF_Math"

REP_SERVICE_NAME :: "BF_REP.Session"

REP_ENGINE_FIXED_TICK_MS :: 1000.0 / 60.0
REP_ENGINE_DEFAULT_HOST :: "0.0.0.0"
REP_ENGINE_DEFAULT_PORT :: u16(14544)
REP_ENGINE_LOCAL_CLIENT_ID :: Client_ID(1)
REP_ENGINE_REP_COMPONENT_NAME :: "Rep_Component"

Rep_Service :: struct {
	instance:             rawptr,
	destroy:              proc(instance: rawptr),
	start_server:         proc(instance: rawptr, mode: Server_Mode, host: string, port: u16) -> bool,
	stop_server:          proc(instance: rawptr),
	server_running:       proc(instance: rawptr) -> bool,
	server_world:         proc(instance: rawptr) -> rawptr,
	local_world:          proc(instance: rawptr) -> rawptr,
	request_local_chunks: proc(
		instance: rawptr,
		chunks: []ECS.Chunk_ID,
		release: []ECS.Chunk_ID,
		seq: u64,
	) -> bool,
}

Rep_Engine_Session :: struct {
	allocator:           runtime.Allocator,
	service_registry:    ^Core.Service_Registry,
	running:             bool,
	start_attempted:     bool,
	clock_start:          time.Tick,
	clock_started:        bool,
	tick:                u64,
	last_now_ms:         u64,
	has_last_now:        bool,
	accumulator_ms:      f64,

	world_bound:         bool,
	world:               ^ECS.World,
	rep_table_ready:     bool,
	rep_table:           ode.Table(Rep_Component),
	codecs_ready:        bool,
	codecs:              Rep_Codec_Registry,
	transform_config:    Rep_Transform_Codec_Config,

	manager_ready:       bool,
	manager:             Interest_Manager,
	rep_server_ready:    bool,
	rep_server:          Rep_Server,
	chunk_server_ready:  bool,
	chunk_server:        Rep_Chunk_Server,
	net_ready:           bool,
	net:                 Rep_Net_Server_Session,

	local_world:         ^ECS.World,
	local_state_ready:   bool,
	local_state:         Rep_Client_State,
	local_chunk_ready:   bool,
	local_chunk:         Rep_Chunk_Client,
	local_client_id:     Client_ID,
}

@(private)
REP_GLOBAL_ENGINE_SESSION: ^Rep_Engine_Session
@(private)
REP_GLOBAL_SERVICE: ^Rep_Service

// ============================================================================
// World setup and lifecycle
// ============================================================================

@(private = "file")
rep_engine_session_bind_world :: proc(session: ^Rep_Engine_Session) -> bool {
	if session == nil do return false
	if session.world_bound do return session.world != nil
	session.world_bound = true
	if session.service_registry == nil do return false
	handle, found := Core.service_find(session.service_registry, "BF_ECS.World")
	if !found do return false
	raw := Core.service_get(session.service_registry, handle)
	if raw == nil do return false
	session.world = cast(^ECS.World)raw
	return true
}

@(private = "file")
rep_engine_session_ensure_world_resources :: proc(session: ^Rep_Engine_Session) -> bool {
	if session == nil do return false
	if !rep_engine_session_bind_world(session) do return false
	if session.world == nil do return false

	if !session.rep_table_ready {
		descriptor := ECS.component_find_by_name(
			&session.world.registry, REP_ENGINE_REP_COMPONENT_NAME,
		)
		if descriptor == nil {
			if ode.table__init(&session.rep_table, &session.world.gameplay.ecs, 1024) != nil {
				return false
			}
			id := ECS.world_register_component(
				Rep_Component,
				session.world,
				.Gameplay,
				REP_ENGINE_REP_COMPONENT_NAME,
				&session.rep_table,
				{.Runtime, .Replicable},
			)
			if id == ECS.COMPONENT_INVALID do return false
		} else {
			binding := ECS.component_binding_get(
				&session.world.registry, descriptor.id, .Gameplay,
			)
			if binding == nil || binding.table != cast(rawptr)&session.rep_table {
				log.error("[REP] Rep_Component is already registered by another owner")
				return false
			}
		}
		session.rep_table_ready = true
	}

	if !session.codecs_ready {
		if !rep_codec_registry_init(&session.codecs, session.allocator) do return false
		transform_descriptor := ECS.component_find_by_name(
			&session.world.registry, ECS.COMPONENT_NAME_TRANSFORM,
		)
		if transform_descriptor == nil {
			rep_codec_registry_destroy(&session.codecs)
			return false
		}
		session.transform_config = Rep_Transform_Codec_Config {
			position_min = {-4096, -4096, -4096},
			position_max = {4096, 4096, 4096},
			scale_min    = {0.01, 0.01, 0.01},
			scale_max    = {256, 256, 256},
		}
		codec := rep_transform_codec(&session.transform_config)
		if !rep_codec_register(&session.codecs, transform_descriptor.id, codec) {
			rep_codec_registry_destroy(&session.codecs)
			return false
		}
		session.codecs_ready = true
	}
	return true
}

@(private = "file")
rep_engine_session_stop :: proc(session: ^Rep_Engine_Session) {
	if session == nil do return
	if session.net_ready {
		rep_net_server_destroy(&session.net)
		session.net_ready = false
	}
	if session.local_chunk_ready {
		rep_chunk_client_destroy(&session.local_chunk)
		session.local_chunk_ready = false
	}
	if session.local_state_ready {
		rep_client_state_destroy(&session.local_state)
		session.local_state_ready = false
	}
	if session.local_world != nil {
		ECS.world_destroy(session.local_world)
		session.local_world = nil
	}
	if session.chunk_server_ready {
		rep_chunk_server_destroy(&session.chunk_server)
		session.chunk_server_ready = false
	}
	if session.rep_server_ready {
		rep_server_destroy(&session.rep_server)
		session.rep_server_ready = false
	}
	if session.manager_ready {
		interest_manager_destroy(&session.manager)
		session.manager_ready = false
	}
	session.local_client_id = CLIENT_SERVER
	session.running = false
	session.has_last_now = false
	session.accumulator_ms = 0
}

@(private = "file")
rep_engine_session_create_local_host :: proc(session: ^Rep_Engine_Session) -> bool {
	if session == nil || session.world == nil do return false

	client_settings := session.world.settings
	session.local_world = ECS.world_create(client_settings, session.allocator)
	if session.local_world == nil do return false
	if !rep_client_state_init(&session.local_state, session.local_world, session.allocator) {
		return false
	}
	session.local_state_ready = true
	if !rep_chunk_client_init(
		&session.local_chunk, &session.local_state, &session.codecs, session.allocator,
	) {
		return false
	}
	session.local_chunk_ready = true
	session.local_client_id = REP_ENGINE_LOCAL_CLIENT_ID

	if !rep_server_attach_local_host(
		&session.rep_server,
		session.local_client_id,
		&session.local_state,
		&session.codecs,
	) {
		return false
	}
	if interest_manager_register_client(
		&session.manager, session.local_client_id,
	) != .None {
		return false
	}
	return true
}

rep_engine_session_start :: proc(
	session: ^Rep_Engine_Session,
	mode: Server_Mode,
	host: string = REP_ENGINE_DEFAULT_HOST,
	port: u16 = REP_ENGINE_DEFAULT_PORT,
) -> bool {
	if session == nil || session.running do return session != nil && session.running
	if !rep_engine_session_ensure_world_resources(session) do return false

	if !interest_manager_init(
		&session.manager,
		session.world,
		INTEREST_MANAGER_DEFAULT_SETTINGS,
		session.allocator,
	) {
		return false
	}
	session.manager_ready = true

	rep_settings := REP_SERVER_DEFAULT_SETTINGS
	rep_settings.mode = mode
	if !rep_server_init(
		&session.rep_server,
		session.world,
		&session.rep_table,
		&session.codecs,
		rep_settings,
		session.allocator,
	) {
		rep_engine_session_stop(session)
		return false
	}
	session.rep_server_ready = true

	if !rep_chunk_server_init(
		&session.chunk_server,
		session.world,
		&session.rep_table,
		&session.codecs,
		&session.manager,
		CHUNK_SERVER_DEFAULT_SETTINGS,
		session.allocator,
	) {
		rep_engine_session_stop(session)
		return false
	}
	session.chunk_server_ready = true

	if mode == .Local {
		if !rep_engine_session_create_local_host(session) {
			rep_engine_session_stop(session)
			return false
		}
	}

	net_settings := REP_NET_SERVER_DEFAULT_SETTINGS
	net_settings.host = host
	net_settings.port = port
	net_settings.transport = enet.NET_TRANSPORT_DEFAULT_SETTINGS
	net_settings.transport.backend = .GNS
	net_settings.transport.role = .Server
	net_settings.transport.max_connections = 64

	net_ok := rep_net_server_init(
		&session.net, &session.rep_server, &session.chunk_server, net_settings, session.allocator,
	)
	if !net_ok && mode == .Local {
		net_settings.enable_transport = false
		net_ok = rep_net_server_init(
			&session.net, &session.rep_server, &session.chunk_server, net_settings, session.allocator,
		)
		if net_ok {
			log.warn("[REP] transport unavailable; LOCAL session running loopback host only")
		}
	}
	if !net_ok {
		rep_engine_session_stop(session)
		return false
	}
	session.net_ready = true
	if mode == .Local && session.local_chunk_ready {
		rep_net_server_set_local_client(
			&session.net, session.local_client_id, &session.local_chunk,
		)
	}

	session.running = true
	session.start_attempted = true
	session.tick = 0
	session.has_last_now = false
	session.accumulator_ms = 0
	session.clock_started = false
	log.infof(
		"[REP] %s server session started on %s:%d",
		mode == .Headless ? "HEADLESS" : "LOCAL", host, int(port),
	)
	return true
}

rep_engine_session_destroy :: proc(session: ^Rep_Engine_Session) {
	if session == nil do return
	rep_engine_session_stop(session)
	if session.codecs_ready {
		rep_codec_registry_destroy(&session.codecs)
		session.codecs_ready = false
	}
	session^ = {}
}

// ============================================================================
// Fixed tick
// ============================================================================

@(private = "file")
rep_engine_session_now_ms :: proc(session: ^Rep_Engine_Session) -> u64 {
	now := time.tick_now()
	if !session.clock_started {
		session.clock_start = now
		session.clock_started = true
	}
	elapsed := time.duration_milliseconds(time.tick_since(session.clock_start))
	if elapsed < 0 do return 0
	return u64(elapsed)
}

@(private = "file")
rep_engine_session_advance :: proc(session: ^Rep_Engine_Session, now_ms: u64) {
	if session == nil || !session.running do return
	if !session.has_last_now {
		session.last_now_ms = now_ms
		session.has_last_now = true
		return
	}
	delta := u64(0)
	if now_ms > session.last_now_ms do delta = now_ms - session.last_now_ms
	session.last_now_ms = now_ms
	if delta > 250 do delta = 250
	session.accumulator_ms += f64(delta)

	steps := 0
	for session.accumulator_ms >= REP_ENGINE_FIXED_TICK_MS && steps < 4 {
		session.accumulator_ms -= REP_ENGINE_FIXED_TICK_MS
		session.tick += 1
		_, _ = rep_net_server_update(&session.net, now_ms, session.tick)
		steps += 1
	}
}

rep_engine_session_system_step :: proc(raw_ctx: rawptr) {
	_ = raw_ctx
	session := REP_GLOBAL_ENGINE_SESSION
	if session == nil do return
	if !session.running {
		if session.start_attempted do return
		session.start_attempted = true
		mode := Server_Mode.Local
		when Core.RUN_HEADLESS {
			mode = .Headless
		}
		if !rep_engine_session_start(session, mode) {
			log.warnf(
				"[REP] engine session autostart failed (mode=%s)",
				mode == .Headless ? "headless" : "local",
			)
		}
		return
	}
	now_ms := rep_engine_session_now_ms(session)
	rep_engine_session_advance(session, now_ms)
}

// ============================================================================
// Service vtable
// ============================================================================

@(private = "file")
rep_service_start_server :: proc(
	instance: rawptr,
	mode: Server_Mode,
	host: string,
	port: u16,
) -> bool {
	session := cast(^Rep_Engine_Session)instance
	if session == nil do return false
	session.start_attempted = true
	return rep_engine_session_start(session, mode, host, port)
}

@(private = "file")
rep_service_stop_server :: proc(instance: rawptr) {
	session := cast(^Rep_Engine_Session)instance
	if session == nil do return
	rep_engine_session_stop(session)
}

@(private = "file")
rep_service_server_running :: proc(instance: rawptr) -> bool {
	session := cast(^Rep_Engine_Session)instance
	return session != nil && session.running
}

@(private = "file")
rep_service_server_world :: proc(instance: rawptr) -> rawptr {
	session := cast(^Rep_Engine_Session)instance
	if session == nil do return nil
	return cast(rawptr)session.world
}

@(private = "file")
rep_service_local_world :: proc(instance: rawptr) -> rawptr {
	session := cast(^Rep_Engine_Session)instance
	if session == nil do return nil
	return cast(rawptr)session.local_world
}

@(private = "file")
rep_service_request_local_chunks :: proc(
	instance: rawptr,
	chunks: []ECS.Chunk_ID,
	release: []ECS.Chunk_ID,
	seq: u64,
) -> bool {
	session := cast(^Rep_Engine_Session)instance
	if session == nil || !session.running || !session.chunk_server_ready {
		return false
	}
	if session.local_client_id == CLIENT_SERVER do return false
	request := Chunk_Request {
		chunks  = chunks,
		release = release,
		seq     = seq,
	}
	return rep_chunk_server_handle_request(
		&session.chunk_server, session.local_client_id, &request,
	)
}

@(private = "file")
rep_session_instance_destroy :: proc(instance: rawptr) {
	if instance == nil do return
	session := cast(^Rep_Engine_Session)instance
	rep_engine_session_destroy(session)
	if REP_GLOBAL_ENGINE_SESSION == session do REP_GLOBAL_ENGINE_SESSION = nil
	free(session)
}

@(private = "file")
rep_service_destroy_wrapper :: proc(instance: rawptr) {
	if instance == nil do return
	service := cast(^Rep_Service)instance
	if service.destroy != nil do service.destroy(service.instance)
	if REP_GLOBAL_SERVICE == service do REP_GLOBAL_SERVICE = nil
	free(service)
}

rep_register_service :: proc(ctx: ^Core.Lib_Context) -> bool {
	if ctx == nil do return false
	api_raw := Core.lib_context_query(
		ctx,
		Core.CORE_LIB_INTERFACE_COMPONENT_REGISTRATION,
		Core.COMPONENT_REGISTRATION_API_VERSION,
	)
	if api_raw == nil do return false
	api := cast(^Core.Component_Registration_API)api_raw

	registry_raw := Core.lib_context_query(
		ctx,
		Core.CORE_LIB_INTERFACE_SERVICE_REGISTRY,
		Core.SERVICE_REGISTRY_API_VERSION,
	)
	if registry_raw == nil do return false
	registry := cast(^Core.Service_Registry)registry_raw

	session := new(Rep_Engine_Session, context.allocator)
	session^ = Rep_Engine_Session {
		allocator        = context.allocator,
		service_registry = registry,
		local_client_id  = CLIENT_SERVER,
	}

	service := new(Rep_Service, context.allocator)
	service^ = Rep_Service {
		instance             = cast(rawptr)session,
		destroy              = rep_session_instance_destroy,
		start_server         = rep_service_start_server,
		stop_server          = rep_service_stop_server,
		server_running       = rep_service_server_running,
		server_world         = rep_service_server_world,
		local_world          = rep_service_local_world,
		request_local_chunks = rep_service_request_local_chunks,
	}

	sreg := Core.Service_Registration {
		name     = REP_SERVICE_NAME,
		instance = cast(rawptr)service,
		destroy  = rep_service_destroy_wrapper,
	}
	if !api.add_service(ctx, sreg) {
		free(service)
		free(session)
		return false
	}
	REP_GLOBAL_ENGINE_SESSION = session
	REP_GLOBAL_SERVICE = service
	log.info("[REP] service registered (BF_REP.Session)")
	return true
}

rep_register_systems :: proc(ctx: ^Core.Lib_Context) -> bool {
	if ctx == nil do return false
	api_raw := Core.lib_context_query(
		ctx,
		Core.CORE_LIB_INTERFACE_COMPONENT_REGISTRATION,
		Core.COMPONENT_REGISTRATION_API_VERSION,
	)
	if api_raw == nil do return false
	api := cast(^Core.Component_Registration_API)api_raw

	registration := Core.System_Registration {
		name    = "BF_REP.SessionTick",
		execute = rep_engine_session_system_step,
		info    = Core.System_Info {
			read_mask  = Core.access_mask_empty(),
			write_mask = Core.access_mask_empty(),
			stage      = .PostUpdate,
			domain     = .Game,
		},
	}
	if !api.add_system(ctx, registration) {
		log.error("[REP] failed to register BF_REP.SessionTick system")
		return false
	}
	log.info("[REP] registered BF_REP.SessionTick (.PostUpdate, game)")
	return true
}

rep_engine_session_service :: proc() -> ^Rep_Service {
	return REP_GLOBAL_SERVICE
}

rep_engine_session_local_interest :: proc(
	position: mth.Vec3,
	radius: f32,
) -> bool {
	session := REP_GLOBAL_ENGINE_SESSION
	if session == nil || !session.running || !session.manager_ready {
		return false
	}
	if session.local_client_id == CLIENT_SERVER do return false
	if interest_manager_set_position(
		&session.manager, session.local_client_id, position,
	) != .None {
		return false
	}
	return interest_manager_set_radius(
		&session.manager, session.local_client_id, radius,
	) == .None
}
