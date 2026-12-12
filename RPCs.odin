// BF_REP/RPCs.odin
//
// Unreal-style RPC routing. Calls are categorized by target:
//
//   Server    - client -> server (transient input/requests)
//   Client    - server -> one owning client
//   Multicast - server -> server + every interested client
//
// Durable state belongs in a Rep_Component; RPCs carry one-off data only. The
// transport (BF_ENet) owns packets and retries; this router only decides whether
// a call is legal for an endpoint and which handler to invoke.

package BF_REP

import "base:runtime"

Rep_RPC_ID :: distinct u32

Rep_RPC_Target :: enum u8 {
	Server,
	Client,
	Multicast,
}

Rep_RPC_Message :: struct {
	id:    Rep_RPC_ID,
	target: Rep_RPC_Target,
	sender: Client_ID,
	// Only meaningful for .Client: the recipient the server addressed.
	target_client: Client_ID,
	// Borrowed; valid for the duration of the handler call.
	payload: []u8,
}

Rep_RPC_Handler :: proc(message: ^Rep_RPC_Message, user_data: rawptr) -> bool

Rep_Router :: struct {
	allocator:    runtime.Allocator,
	is_server:    bool,
	local_client: Client_ID,
	handlers:     map[Rep_RPC_ID]Rep_RPC_Handler,
	user_data:    rawptr,
}

rep_router_init :: proc(
	router: ^Rep_Router,
	is_server: bool,
	local_client: Client_ID,
	allocator := context.allocator,
) -> bool {
	if router == nil do return false
	if router.allocator.procedure != nil do return false
	router.allocator = allocator
	router.is_server = is_server
	router.local_client = local_client
	router.handlers = make(map[Rep_RPC_ID]Rep_RPC_Handler, allocator)
	return true
}

rep_router_destroy :: proc(router: ^Rep_Router) {
	if router == nil do return
	delete(router.handlers)
	router^ = {}
}

rep_router_register :: proc(
	router: ^Rep_Router,
	id: Rep_RPC_ID,
	handler: Rep_RPC_Handler,
	user_data: rawptr = nil,
) -> bool {
	if router == nil || handler == nil do return false
	router.handlers[id] = handler
	if user_data != nil do router.user_data = user_data
	return true
}

// rep_router_send_allowed reports whether this endpoint may originate `target`.
// Clients may only call Server RPCs; servers only send to clients.
rep_router_send_allowed :: proc(router: ^Rep_Router, target: Rep_RPC_Target) -> bool {
	if router == nil do return false
	switch target {
	case .Server:
		return !router.is_server
	case .Client, .Multicast:
		return router.is_server
	}
	return false
}

// rep_router_send validates and builds an outbound call. The caller hands the
// message to the transport; `payload` stays owned by the caller.
rep_router_send :: proc(
	router: ^Rep_Router,
	id: Rep_RPC_ID,
	target: Rep_RPC_Target,
	target_client: Client_ID = CLIENT_SERVER,
	payload: []u8 = nil,
) -> (Rep_RPC_Message, bool) {
	if router == nil || !rep_router_send_allowed(router, target) {
		return {}, false
	}
	if target == .Client && target_client == CLIENT_SERVER {
		return {}, false
	}
	return Rep_RPC_Message {
		id            = id,
		target        = target,
		sender        = router.local_client,
		target_client = target_client,
		payload       = payload,
	}, true
}

// rep_router_receive dispatches one inbound call to its handler. Returns false
// when the call is not addressed to this endpoint or no handler is registered.
rep_router_receive :: proc(router: ^Rep_Router, message: ^Rep_RPC_Message) -> bool {
	if router == nil || message == nil do return false
	switch message.target {
	case .Server:
		if !router.is_server do return false
	case .Client:
		if router.is_server do return false
		if message.target_client != router.local_client do return false
	case .Multicast:
		// Delivered everywhere, including the listening server.
	}
	handler, ok := router.handlers[message.id]
	if !ok || handler == nil do return false
	return handler(message, router.user_data)
}
