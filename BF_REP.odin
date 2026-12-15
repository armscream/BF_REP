package BF_REP

import "core:log"
import "../../Core"

// === MODULE_IDENTITY (parsed by rbs) ===
IDENTITY :: Core.Lib_Descriptor {
	api_version      = Core.LIB_API_VERSION,
	name             = "BF_REP",
	version          = Core.Version{0, 0, 1},
	author           = "armscream",
	description      = "Server-authoritative replication: Rep_Component policies, quantization, RPC and RepNotify routing.",
	component_kind   = .Module,
	type             = .ECS,
	flags            = {.Runtime, .Provides_Service},
	capabilities     = {.ECS},
	dependencies     = {{
		name            = "BF_DAG",
		min_version     = Core.Version{0, 0, 1},
		max_version     = Core.Version{9, 9, 9},
		has_max_version = true,
		has_min_version = true,
		optional        = false,
	},
    {
       	name            = "BF_ECS",
		min_version     = Core.Version{0, 0, 1},
		max_version     = Core.Version{9, 9, 9},
		has_max_version = true,
		has_min_version = true,
		optional        = false, 
    },
    {
		name            = "BF_ENet",
		min_version     = Core.Version{0, 0, 1},
		max_version     = Core.Version{9, 9, 9},
		has_max_version = true,
		has_min_version = true,
		optional        = false,
    }},
	dependency_count = 3,
}
// === END MODULE_IDENTITY ===

MODULE_API := Core.LIB_API {
	descriptor = IDENTITY,
	load       = module_load,
	register   = module_register,
	activate   = module_activate,
	deactivate = module_deactivate,
	unload     = module_unload,
}

when #config(BUILDING_BF_REP_DLL, false) {
	@(export)
	bifrost_lib_get_api :: proc() -> ^Core.LIB_API {
		return &MODULE_API
	}
}

module_load :: proc(ctx: ^Core.Lib_Context) -> bool {
	_ = ctx
	log.info("[REP] module loaded")
	return true
}
module_register :: proc(ctx: ^Core.Lib_Context) -> bool {
	registry_raw := Core.lib_context_query(
		ctx,
		Core.CORE_LIB_INTERFACE_SERVICE_REGISTRY,
		Core.SERVICE_REGISTRY_API_VERSION,
	)
	if registry_raw != nil {
		Core.engine_sdk_bind_registry(cast(^Core.Service_Registry)registry_raw)
	}
	if !rep_register_service(ctx) {
		log.error("[REP] failed to register BF_REP.Session service")
		return false
	}
	return true
}
module_activate :: proc(ctx: ^Core.Lib_Context) -> bool {
	if !rep_register_systems(ctx) {
		log.warn("[REP] system registration skipped")
	}
	log.info("[REP] module active")
	return true
}
module_deactivate :: proc(ctx: ^Core.Lib_Context) {
	_ = ctx
	if service := rep_engine_session_service(); service != nil && service.stop_server != nil {
		service.stop_server(service.instance)
	}
}
module_unload :: proc(ctx: ^Core.Lib_Context) {
	_ = ctx
	log.warn("[REP] module unloaded")
}