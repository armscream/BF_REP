// Pins the BF_REP wire codec and BF_ENet transport bridge: chunk request /
// snapshot / delta traffic, component packets, acks, and the LOCAL loopback
// client path.

package BF_REP

import "core:testing"
import ECS "../BF_ECS"
import enet "../BF_ENet"
import ode "../BF_ECS/ode_ecs/src"

@(test)
rep_wire_round_trips_requests_messages_and_packets :: proc(t: ^testing.T) {
	out: [dynamic]u8
	defer delete(out)

	request := Chunk_Request {
		chunks      = []ECS.Chunk_ID{ECS.Chunk_ID(11), ECS.Chunk_ID(22)},
		epoch_hints = []ECS.Chunk_Epoch{ECS.Chunk_Epoch(7)},
		release     = []ECS.Chunk_ID{ECS.Chunk_ID(33)},
		seq         = 99,
	}
	testing.expect(t, rep_wire_encode_chunk_request(&request, &out))
	decoded_request: Chunk_Request
	testing.expect(t, rep_wire_decode_chunk_request(out[:], &decoded_request))
	defer rep_wire_free_chunk_request(&decoded_request)
	testing.expect_value(t, decoded_request.seq, u64(99))
	testing.expect_value(t, len(decoded_request.chunks), 2)
	if len(decoded_request.chunks) == 2 {
		testing.expect_value(t, decoded_request.chunks[0], ECS.Chunk_ID(11))
		testing.expect_value(t, decoded_request.chunks[1], ECS.Chunk_ID(22))
	}
	testing.expect_value(t, len(decoded_request.epoch_hints), 1)
	if len(decoded_request.epoch_hints) == 1 {
		testing.expect_value(t, decoded_request.epoch_hints[0], ECS.Chunk_Epoch(7))
	}
	testing.expect_value(t, len(decoded_request.release), 1)
	if len(decoded_request.release) == 1 {
		testing.expect_value(t, decoded_request.release[0], ECS.Chunk_ID(33))
	}

	message_bytes := [?]u8{9, 8, 7, 6, 5}
	message := Chunk_Server_Message {
		kind         = .SnapshotPage,
		chunk        = ECS.Chunk_ID(44),
		epoch        = ECS.Chunk_Epoch(12),
		seq          = 5,
		baseline_seq = 3,
		hash         = 0xCAFEBABE,
		page         = 2,
		pages        = 4,
		entity_count = 6,
		record_count = 8,
		byte_size    = 120,
		deny_reason  = .None,
		bytes        = message_bytes[:],
	}
	testing.expect(t, rep_wire_encode_chunk_message(&message, &out))
	decoded_message: Chunk_Server_Message
	testing.expect(t, rep_wire_decode_chunk_message(out[:], &decoded_message))
	defer rep_wire_free_chunk_message(&decoded_message)
	testing.expect_value(t, decoded_message.kind, Chunk_Server_Message_Kind.SnapshotPage)
	testing.expect_value(t, decoded_message.chunk, ECS.Chunk_ID(44))
	testing.expect_value(t, decoded_message.epoch, ECS.Chunk_Epoch(12))
	testing.expect_value(t, decoded_message.seq, u64(5))
	testing.expect_value(t, decoded_message.baseline_seq, u64(3))
	testing.expect_value(t, decoded_message.hash, u64(0xCAFEBABE))
	testing.expect_value(t, decoded_message.page, u32(2))
	testing.expect_value(t, decoded_message.pages, u32(4))
	testing.expect_value(t, decoded_message.entity_count, u32(6))
	testing.expect_value(t, decoded_message.record_count, u32(8))
	testing.expect_value(t, decoded_message.byte_size, u32(120))
	testing.expect_value(t, len(decoded_message.bytes), len(message_bytes))
	if len(decoded_message.bytes) == len(message_bytes) {
		for i in 0 ..< len(message_bytes) {
			testing.expect_value(t, decoded_message.bytes[i], message_bytes[i])
		}
	}

	testing.expect(t, rep_wire_encode_chunk_ack(ECS.Chunk_ID(55), 77, &out))
	ack_chunk, ack_seq, ack_ok := rep_wire_decode_chunk_ack(out[:])
	testing.expect(t, ack_ok)
	testing.expect_value(t, ack_chunk, ECS.Chunk_ID(55))
	testing.expect_value(t, ack_seq, u64(77))

	testing.expect(t, rep_wire_encode_interest({1.5, -2.25, 3}, 64, &out))
	interest, interest_ok := rep_wire_decode_interest(out[:])
	testing.expect(t, interest_ok)
	if interest_ok {
		testing.expect_value(t, interest.position.x, f32(1.5))
		testing.expect_value(t, interest.position.y, f32(-2.25))
		testing.expect_value(t, interest.position.z, f32(3))
		testing.expect_value(t, interest.radius, f32(64))
	}

	packet: Rep_Packet
	testing.expect(t, rep_packet_init(&packet, context.allocator))
	defer rep_packet_destroy(&packet)
	resize(&packet.bytes, 7)
	copy(packet.bytes[:], []u8{1, 2, 3, 4, 5, 6, 7})
	append(&packet.records, Rep_Record {
		entity    = ECS.Entity{ix = 3, gen = 2},
		component = ECS.Component_ID(4),
		revision  = ECS.Component_Revision(15),
		offset    = 0,
		length    = 3,
	})
	append(&packet.records, Rep_Record {
		entity    = ECS.Entity{ix = 9, gen = 1},
		component = ECS.Component_ID(8),
		revision  = ECS.Component_Revision(16),
		offset    = 3,
		length    = 4,
	})
	testing.expect(t, rep_wire_encode_rep_packet(&packet, &out))
	decoded_packet: Rep_Packet
	testing.expect(t, rep_wire_decode_rep_packet(out[:], &decoded_packet))
	defer rep_wire_free_rep_packet(&decoded_packet)
	testing.expect_value(t, len(decoded_packet.records), 2)
	if len(decoded_packet.records) == 2 {
		testing.expect_value(t, decoded_packet.records[0].entity.ix, 3)
		testing.expect_value(t, decoded_packet.records[0].entity.gen, uint(2))
		testing.expect_value(t, decoded_packet.records[0].component, ECS.Component_ID(4))
		testing.expect_value(t, decoded_packet.records[0].revision, ECS.Component_Revision(15))
		testing.expect_value(t, decoded_packet.records[0].offset, 0)
		testing.expect_value(t, decoded_packet.records[0].length, 3)
		testing.expect_value(t, decoded_packet.records[1].entity.ix, 9)
		testing.expect_value(t, decoded_packet.records[1].offset, 3)
		testing.expect_value(t, decoded_packet.records[1].length, 4)
	}
	testing.expect_value(t, len(decoded_packet.bytes), 7)
	if len(decoded_packet.bytes) == 7 {
		testing.expect_value(t, decoded_packet.bytes[0], u8(1))
		testing.expect_value(t, decoded_packet.bytes[6], u8(7))
	}

	// Version / truncation rejection.
	corrupt := make([]u8, len(out))
	defer delete(corrupt)
	copy(corrupt, out[:])
	corrupt[0] = 0
	bad_packet: Rep_Packet
	testing.expect(t, !rep_wire_decode_rep_packet(corrupt, &bad_packet))
	bad_message: Chunk_Server_Message
	testing.expect(t, !rep_wire_decode_chunk_message(corrupt, &bad_message))
}

@(private)
Net_Session_Env :: struct {
	stage:          Stage6_Env,
	rep_server:     Rep_Server,
	rep_ready:      bool,
	network:        enet.Loopback_Network,
	network_ready:  bool,
	server_session: Rep_Net_Server_Session,
	server_ready:   bool,
	client_session: Rep_Net_Client_Session,
	client_ready:   bool,
	now:            u64,
	tick:           u64,
}

@(private)
net_session_env_init :: proc(
	env: ^Net_Session_Env,
	step_rep_server: bool = false,
	mode: Server_Mode = .Headless,
) -> bool {
	env^ = {}
	if !stage6_env_init(&env.stage) do return false
	rep_settings := REP_SERVER_DEFAULT_SETTINGS
	rep_settings.mode = mode
	if !rep_server_init(
		&env.rep_server,
		env.stage.server_world,
		&env.stage.rep_table,
		&env.stage.server_codecs,
		rep_settings,
	) {
		stage6_env_destroy(&env.stage)
		return false
	}
	env.rep_ready = true
	if !enet.loopback_network_init(&env.network) do return false
	env.network_ready = true

	server_settings := REP_NET_SERVER_DEFAULT_SETTINGS
	server_settings.host = "127.0.0.1"
	server_settings.port = 14545
	server_settings.step_rep_server = step_rep_server
	server_settings.transport = enet.NET_TRANSPORT_DEFAULT_SETTINGS
	server_settings.transport.backend = .Loopback
	server_settings.transport.loopback_network = &env.network
	server_settings.transport.max_connections = 8
	if !rep_net_server_init(
		&env.server_session,
		&env.rep_server,
		&env.stage.server,
		server_settings,
	) {
		net_session_env_destroy(env)
		return false
	}
	env.server_ready = true

	client_settings := REP_NET_CLIENT_DEFAULT_SETTINGS
	client_settings.host = "127.0.0.1"
	client_settings.port = 14545
	client_settings.transport = enet.NET_TRANSPORT_DEFAULT_SETTINGS
	client_settings.transport.backend = .Loopback
	client_settings.transport.loopback_network = &env.network
	if !rep_net_client_init(
		&env.client_session,
		&env.stage.client_state,
		&env.stage.client,
		client_settings,
	) {
		net_session_env_destroy(env)
		return false
	}
	env.client_ready = true
	return true
}

@(private)
net_session_env_destroy :: proc(env: ^Net_Session_Env) {
	if env == nil do return
	if env.client_ready do rep_net_client_destroy(&env.client_session)
	if env.server_ready do rep_net_server_destroy(&env.server_session)
	if env.rep_ready do rep_server_destroy(&env.rep_server)
	if env.network_ready do enet.loopback_network_destroy(&env.network)
	stage6_env_destroy(&env.stage)
	env^ = {}
}

@(private)
net_session_connect :: proc(env: ^Net_Session_Env) -> (Client_ID, bool) {
	for step in 0 ..< 200 {
		env.now += 10
		env.tick += 1
		_, _ = rep_net_server_update(&env.server_session, env.now, env.tick)
		_, _ = rep_net_client_update(&env.client_session, env.now, env.tick)
		if env.client_session.connected && len(env.server_session.connections) > 0 {
			for _, id in env.server_session.connections {
				return id, true
			}
		}
	}
	return CLIENT_SERVER, false
}

@(private)
net_session_pump :: proc(env: ^Net_Session_Env, steps: int) {
	for step in 0 ..< steps {
		env.now += 10
		env.tick += 1
		_, _ = rep_net_server_update(&env.server_session, env.now, env.tick)
		_, _ = rep_net_client_update(&env.client_session, env.now, env.tick)
	}
}

@(test)
net_session_chunk_subscription_and_delta_over_transport :: proc(t: ^testing.T) {
	env: Net_Session_Env
	if !net_session_env_init(&env) {
		testing.fail(t)
		return
	}
	defer net_session_env_destroy(&env)

	chunk := stage6_chunk(0)
	testing.expect(t, stage6_register_chunk(&env.stage, chunk))
	entity := stage6_add_entity(&env.stage, chunk, {10, 2, -4}, 73.4, 3)
	if entity == ECS.ENTITY_INVALID {
		testing.fail(t)
		return
	}
	ECS.world_revision_clear_dirty(env.stage.server_world)

	client_id, connected := net_session_connect(&env)
	testing.expect(t, connected)
	if !connected do return
	testing.expect(t, interest_manager_has_client(&env.stage.manager, client_id))

	chunks := [1]ECS.Chunk_ID{chunk}
	testing.expect(t, rep_net_client_request_chunks(&env.client_session, chunks[:]))
	net_session_pump(&env, 20)

	testing.expect_value(t, len(rep_chunk_client_chunk_entities(&env.stage.client, chunk)), 1)
	client_entity, mapped := env.stage.client_state.entities[entity]
	testing.expect(t, mapped)
	client_health: ^Stage6_Health
	if mapped {
		client_transform := ode.table__get_component_by_entity(
			&env.stage.client_world.builtin.transform, client_entity,
		)
		client_health = ode.table__get_component_by_entity(&env.stage.health_client, client_entity)
		client_static := ode.table__get_component_by_entity(&env.stage.static_client, client_entity)
		if client_transform == nil || client_health == nil || client_static == nil {
			testing.fail(t)
			return
		}
		bound := rep_transform_codec(&env.stage.transform_config).max_error + 1e-4
		testing.expectf(
			t, abs(client_transform.local.position.x - 10) <= bound,
			"x=%f", client_transform.local.position.x,
		)
		testing.expectf(
			t, abs(client_health.value - 73.4) <= rep_u16_error(0, 100) + 1e-4,
			"health=%f", client_health.value,
		)
		testing.expect_value(t, client_static.bytes[0], u8(3))
	}

	sub := interest_manager_find_subscription(&env.stage.manager, client_id, chunk)
	if sub == nil {
		testing.fail(t)
		return
	}
	testing.expect_value(t, sub.state, Chunk_Subscription_State.Active)
	testing.expect(t, sub.acked_seq >= 1, "client acked a delta over transport")
	if client_health == nil {
		testing.fail(t)
		return
	}

	// Dormant health change flows as a chunk delta and updates the receive world.
	server_health := ode.table__get_component_by_entity(&env.stage.health_server, entity)
	server_health.value = 91
	ECS.world_revision_touch(env.stage.server_world, entity, env.stage.health_id)
	net_session_pump(&env, 12)
	client_health = ode.table__get_component_by_entity(&env.stage.health_client, client_entity)
	if client_health == nil {
		testing.fail(t)
		return
	}
	testing.expectf(
		t,
		abs(client_health.value - 91) <= rep_u16_error(0, 100) + 1e-4,
		"health=%f", client_health.value,
	)
}

@(test)
net_session_component_packet_and_disconnect_cleanup :: proc(t: ^testing.T) {
	env: Net_Session_Env
	if !net_session_env_init(&env, step_rep_server = true) {
		testing.fail(t)
		return
	}
	defer net_session_env_destroy(&env)

	entity := ECS.world_create_entity(env.stage.server_world)
	if entity == ECS.ENTITY_INVALID {
		testing.fail(t)
		return
	}
	transform, transform_err := ode.add_component(
		&env.stage.server_world.builtin.transform, entity,
	)
	declaration, declaration_err := ode.add_component(&env.stage.rep_table, entity)
	if transform_err != nil || declaration_err != nil {
		testing.fail(t)
		return
	}
	transform.local = ECS.Transform_Local {
		position = {12.5, -3.0, 7.25},
		rotation = quaternion(w = 1, x = 0, y = 0, z = 0),
		scale    = {1, 2, 1},
	}
	testing.expect(t, rep_component_add(declaration, Rep_Entry {
		component = env.stage.transform_id,
		ownership = .All,
		policy    = .Continuous,
	}))
	ECS.world_revision_clear_dirty(env.stage.server_world)

	client_id, connected := net_session_connect(&env)
	testing.expect(t, connected)
	if !connected do return
	net_session_pump(&env, 8)

	client_entity, mapped := env.stage.client_state.entities[entity]
	testing.expect(t, mapped)
	if mapped {
		client_transform := ode.table__get_component_by_entity(
			&env.stage.client_world.builtin.transform, client_entity,
		)
		if client_transform == nil {
			testing.fail(t)
			return
		}
		bound := rep_transform_codec(&env.stage.transform_config).max_error + 1e-4
		testing.expectf(
			t, abs(client_transform.local.position.x - 12.5) <= bound,
			"x=%f", client_transform.local.position.x,
		)
		testing.expectf(
			t, abs(client_transform.local.position.y + 3.0) <= bound,
			"y=%f", client_transform.local.position.y,
		)
		testing.expectf(
			t, abs(client_transform.local.position.z - 7.25) <= bound,
			"z=%f", client_transform.local.position.z,
		)
	}
	testing.expect_value(t, env.client_session.rep_errors, u32(0))
	testing.expect(t, rep_server_find_client(&env.rep_server, client_id) != nil)

	// Closing the client transport tears down the server-side session and
	// releases the interest client.
	_ = enet.net_transport_close(
		&env.client_session.transport, env.client_session.connection,
	)
	net_session_pump(&env, 4)
	testing.expect(t, rep_server_find_client(&env.rep_server, client_id) == nil)
	testing.expect(t, !interest_manager_has_client(&env.stage.manager, client_id))
}

@(test)
net_session_local_host_chunk_loopback_path :: proc(t: ^testing.T) {
	env: Net_Session_Env
	env = {}
	if !stage6_env_init(&env.stage) do return
	defer stage6_env_destroy(&env.stage)

	rep_settings := REP_SERVER_DEFAULT_SETTINGS
	rep_settings.mode = .Local
	if !rep_server_init(
		&env.rep_server,
		env.stage.server_world,
		&env.stage.rep_table,
		&env.stage.server_codecs,
		rep_settings,
	) {
		testing.fail(t)
		return
	}
	env.rep_ready = true
	defer rep_server_destroy(&env.rep_server)

	local_id := Client_ID(1)
	testing.expect(t, rep_server_attach_local_host(
		&env.rep_server, local_id, &env.stage.client_state, &env.stage.client_codecs,
	))
	testing.expect_value(
		t, interest_manager_register_client(&env.stage.manager, local_id), Interest_Error.None,
	)

	server_settings := REP_NET_SERVER_DEFAULT_SETTINGS
	server_settings.enable_transport = false
	server_settings.step_rep_server = false
	if !rep_net_server_init(
		&env.server_session, &env.rep_server, &env.stage.server, server_settings,
	) {
		testing.fail(t)
		return
	}
	env.server_ready = true
	defer rep_net_server_destroy(&env.server_session)
	rep_net_server_set_local_client(&env.server_session, local_id, &env.stage.client)

	chunk := stage6_chunk(0)
	testing.expect(t, stage6_register_chunk(&env.stage, chunk))
	entity := stage6_add_entity(&env.stage, chunk, {2, 1, 2}, 64, 5)
	if entity == ECS.ENTITY_INVALID {
		testing.fail(t)
		return
	}
	ECS.world_revision_clear_dirty(env.stage.server_world)

	chunks := [1]ECS.Chunk_ID{chunk}
	request := Chunk_Request{chunks = chunks[:], seq = 1}
	testing.expect(t, rep_chunk_server_handle_request(&env.stage.server, local_id, &request))

	_, ok := rep_net_server_update(&env.server_session, 10, 1)
	testing.expect(t, ok)
	testing.expect_value(t, len(rep_chunk_client_chunk_entities(&env.stage.client, chunk)), 1)
	client_entity, mapped := env.stage.client_state.entities[entity]
	testing.expect(t, mapped)
	if mapped {
		client_health := ode.table__get_component_by_entity(&env.stage.health_client, client_entity)
		if client_health == nil {
			testing.fail(t)
			return
		}
		testing.expectf(
			t, abs(client_health.value - 64) <= rep_u16_error(0, 100) + 1e-4,
			"health=%f", client_health.value,
		)
	}
	sub := interest_manager_find_subscription(&env.stage.manager, local_id, chunk)
	if sub == nil {
		testing.fail(t)
		return
	}
	testing.expect_value(t, sub.state, Chunk_Subscription_State.Active)
	testing.expect(t, sub.acked_seq >= 1)
}
