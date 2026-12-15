// BF_REP/Net_Session.odin
//
// Transport bridge between BF_ENet and the replication sessions. The server
// session maps network connections to Client_IDs, feeds chunk requests/acks
// and interest updates into the server state machines, and drains chunk
// messages plus per-client Rep_Packets onto the wire. The client session routes
// decoded chunk messages and component packets into the normal receive path
// and sends chunk acks/requests back.

package BF_REP

import "base:runtime"
import "core:log"
import ECS "../BF_ECS"
import enet "../BF_ENet"
import mth "../../Core/BF_Math"

// ============================================================================
// Server session
// ============================================================================

Rep_Net_Server_Settings :: struct {
	transport:        enet.Net_Transport_Settings,
	host:             string,
	port:             u16,
	enable_transport: bool,
	update_interest:  bool,
	step_rep_server:  bool,
	owner_of:         Rep_Owner_Query,
	owner_data:       rawptr,
}

REP_NET_SERVER_DEFAULT_SETTINGS :: Rep_Net_Server_Settings {
	transport        = enet.NET_TRANSPORT_DEFAULT_SETTINGS,
	host             = "0.0.0.0",
	port             = 14544,
	enable_transport = true,
	update_interest  = true,
	step_rep_server  = true,
}

Rep_Net_Server_Session :: struct {
	allocator:          runtime.Allocator,
	transport:          enet.Net_Transport,
	transport_active:   bool,
	rep_server:         ^Rep_Server,
	chunk_server:       ^Rep_Chunk_Server,
	interest:           ^Interest_Manager,
	settings:           Rep_Net_Server_Settings,
	connections:        map[enet.Net_Connection_ID]Client_ID,
	client_connections: map[Client_ID]enet.Net_Connection_ID,
	next_client_id:     u32,
	local_client_id:    Client_ID,
	local_chunk_client: ^Rep_Chunk_Client,
	scratch:            [dynamic]u8,
	running:            bool,
	messages_sent:      u64,
	bytes_sent:         u64,
	messages_received:  u64,
	bytes_received:     u64,
}

rep_net_server_init :: proc(
	session: ^Rep_Net_Server_Session,
	rep_server: ^Rep_Server,
	chunk_server: ^Rep_Chunk_Server,
	settings: Rep_Net_Server_Settings = REP_NET_SERVER_DEFAULT_SETTINGS,
	allocator := context.allocator,
) -> bool {
	if session == nil || rep_server == nil do return false
	if session.allocator.procedure != nil do return false
	if settings.enable_transport && (len(settings.host) == 0 || settings.port == 0) {
		return false
	}

	session^ = {}
	session.allocator = allocator
	session.rep_server = rep_server
	session.chunk_server = chunk_server
	if chunk_server != nil do session.interest = chunk_server.manager
	session.local_client_id = rep_server.local_host_id
	session.settings = settings
	session.connections = make(map[enet.Net_Connection_ID]Client_ID, allocator)
	session.client_connections = make(map[Client_ID]enet.Net_Connection_ID, allocator)
	session.scratch = make([dynamic]u8, 0, 512, allocator)
	session.next_client_id = 1

	if settings.enable_transport {
		transport_settings := settings.transport
		transport_settings.role = .Server
		if !enet.net_transport_init(&session.transport, transport_settings, allocator) {
			rep_net_server_destroy(session)
			return false
		}
		session.transport_active = true
		if enet.net_transport_listen(&session.transport, settings.host, settings.port) != .None {
			rep_net_server_destroy(session)
			return false
		}
	}
	session.running = true
	return true
}

rep_net_server_destroy :: proc(session: ^Rep_Net_Server_Session) {
	if session == nil do return
	if session.allocator.procedure == nil do return
	if session.transport_active {
		enet.net_transport_destroy(&session.transport)
		session.transport_active = false
	}
	delete(session.connections)
	delete(session.client_connections)
	delete(session.scratch)
	session^ = {}
}

rep_net_server_set_local_client :: proc(
	session: ^Rep_Net_Server_Session,
	client_id: Client_ID,
	chunk_client: ^Rep_Chunk_Client,
) {
	if session == nil do return
	session.local_client_id = client_id
	session.local_chunk_client = chunk_client
}

@(private = "file")
rep_net_server_allocate_client_id :: proc(session: ^Rep_Net_Server_Session) -> Client_ID {
	for {
		raw := session.next_client_id
		session.next_client_id += 1
		if raw == 0 do continue
		id := Client_ID(raw)
		if rep_server_find_client(session.rep_server, id) != nil do continue
		if session.interest != nil && interest_manager_has_client(session.interest, id) {
			continue
		}
		return id
	}
	return CLIENT_SERVER
}

@(private = "file")
rep_net_server_on_connected :: proc(
	session: ^Rep_Net_Server_Session,
	connection: enet.Net_Connection_ID,
) {
	if session == nil || session.rep_server == nil do return
	if _, exists := session.connections[connection]; exists do return

	id := rep_net_server_allocate_client_id(session)
	if id == CLIENT_SERVER do return
	if !rep_server_add_client(session.rep_server, id) do return

	if session.interest != nil {
		err := interest_manager_register_client(session.interest, id)
		if err != .None && err != .Already_Exists {
			_ = rep_server_remove_client(session.rep_server, id)
			log.warnf("[REP] interest client registration failed for %d: %v", u32(id), err)
			return
		}
	}
	_ = rep_server_set_client_status(session.rep_server, id, .Connected)
	session.connections[connection] = id
	session.client_connections[id] = connection
}

@(private = "file")
rep_net_server_on_disconnected :: proc(
	session: ^Rep_Net_Server_Session,
	connection: enet.Net_Connection_ID,
) {
	if session == nil do return
	id, has := session.connections[connection]
	if !has do return

	if session.chunk_server != nil && session.interest != nil {
		// Release chunk subscriptions first so chunk_server sub_data is freed
		// alongside the interest manager indexes.
		for {
			chunks := interest_manager_client_subscriptions(session.interest, id)
			if len(chunks) == 0 do break
			chunk := chunks[len(chunks) - 1]
			if !rep_chunk_server_release_chunk(session.chunk_server, id, chunk) {
				_ = interest_manager_release_chunk(session.interest, id, chunk)
			}
		}
		_ = interest_manager_unregister_client(session.interest, id)
	}
	if session.rep_server != nil {
		_ = rep_server_remove_client(session.rep_server, id)
	}
	delete_key(&session.connections, connection)
	delete_key(&session.client_connections, id)
}

@(private = "file")
rep_net_server_handle_message :: proc(
	session: ^Rep_Net_Server_Session,
	client_id: Client_ID,
	payload: []u8,
) {
	kind, ok := rep_wire_kind(payload)
	if !ok do return

	switch kind {
	case .Chunk_Request:
		request: Chunk_Request
		if !rep_wire_decode_chunk_request(payload, &request, session.allocator) do return
		defer rep_wire_free_chunk_request(&request, session.allocator)
		if session.chunk_server != nil {
			_ = rep_chunk_server_handle_request(session.chunk_server, client_id, &request)
		}

	case .Chunk_Ack:
		chunk, seq, decoded := rep_wire_decode_chunk_ack(payload)
		if !decoded do return
		if session.chunk_server != nil {
			_ = rep_chunk_server_ack(session.chunk_server, client_id, chunk, seq)
		}

	case .Interest_Update:
		interest, decoded := rep_wire_decode_interest(payload)
		if !decoded || session.interest == nil do return
		_ = interest_manager_set_position(session.interest, client_id, interest.position)
		_ = interest_manager_set_radius(session.interest, client_id, interest.radius)

	case .Input_Packet:
		packet: Rep_Input_Packet
		if !rep_wire_decode_input_packet(payload, &packet) do return
		if session.rep_server != nil && session.rep_server.prediction != nil {
			_, _ = rep_prediction_server_ingest(session.rep_server.prediction, client_id, &packet)
		}

	case .Chunk_Message, .Rep_Packet:
		// Client -> server data messages are ignored in this slice.
	}
}

rep_net_server_update :: proc(
	session: ^Rep_Net_Server_Session,
	now_ms: u64,
	tick: u64,
) -> (sent: int, ok: bool) {
	if session == nil || !session.running do return 0, false
	ok = true

	if session.transport_active {
		enet.net_transport_update(&session.transport, now_ms)
		event: enet.Net_Event
		for enet.net_transport_poll_event(&session.transport, &event) {
			switch event.kind {
			case .Connected:
				rep_net_server_on_connected(session, event.connection)
			case .Disconnected:
				rep_net_server_on_disconnected(session, event.connection)
			case .Message:
				session.messages_received += 1
				session.bytes_received += u64(len(event.payload))
				if client_id, has := session.connections[event.connection]; has {
					rep_net_server_handle_message(session, client_id, event.payload)
				}
			}
			enet.net_event_destroy(&session.transport, &event)
		}
	}

	if session.settings.update_interest && session.interest != nil {
		if interest_manager_is_valid(session.interest) {
			_ = interest_manager_update(session.interest, tick)
		}
	}

	if session.chunk_server != nil {
		_, chunk_ok := rep_chunk_server_update(session.chunk_server, tick)
		if !chunk_ok do ok = false
		for i in 0 ..< len(session.chunk_server.outbox) {
			message := &session.chunk_server.outbox[i]
			if session.local_chunk_client != nil && message.client == session.local_client_id {
				err := rep_chunk_client_apply_message(session.local_chunk_client, message)
				if err == .None {
					sent += 1
					if message.kind == .Delta {
						_ = rep_chunk_server_ack(
							session.chunk_server, message.client, message.chunk, message.seq,
						)
					}
				}
				continue
			}
			if !session.transport_active do continue
			connection, has := session.client_connections[message.client]
			if !has do continue
			if !rep_wire_encode_chunk_message(message, &session.scratch) {
				ok = false
				continue
			}
			channel: enet.Net_Channel = .Reliable_Ordered
			if message.kind == .Delta do channel = .Unreliable_Sequenced
			send_err := enet.net_transport_send(
				&session.transport, connection, channel, session.scratch[:],
			)
			if send_err != .None {
				ok = false
			} else {
				sent += 1
				session.messages_sent += 1
				session.bytes_sent += u64(len(session.scratch))
			}
		}
		rep_chunk_server_clear_outbox(session.chunk_server)
		if !(session.settings.step_rep_server && session.rep_server != nil) {
			if world := session.chunk_server.world; world != nil {
				ECS.world_revision_clear_dirty(world)
			}
		}
	}

	if session.settings.step_rep_server && session.rep_server != nil {
		_, step_ok := rep_server_step(
			session.rep_server, session.settings.owner_of, session.settings.owner_data,
		)
		if !step_ok do ok = false
		for &client in session.rep_server.clients {
			if !client.has_snapshot ||
			   (len(client.packet.records) == 0 && len(client.packet.prediction_records) == 0) {
				continue
			}
			if client.id == session.rep_server.local_host_id do continue
			if !session.transport_active do continue
			connection, has := session.client_connections[client.id]
			if !has do continue
			if !rep_wire_encode_rep_packet(&client.packet, &session.scratch) {
				ok = false
				continue
			}
			send_err := enet.net_transport_send(
				&session.transport, connection, .Reliable_Ordered, session.scratch[:],
			)
			if send_err != .None {
				ok = false
			} else {
				sent += 1
				session.messages_sent += 1
				session.bytes_sent += u64(len(session.scratch))
			}
		}
	}

	return sent, ok
}

// ============================================================================
// Client session
// ============================================================================

Rep_Net_Client_Settings :: struct {
	transport: enet.Net_Transport_Settings,
	host:      string,
	port:      u16,
}

REP_NET_CLIENT_DEFAULT_SETTINGS :: Rep_Net_Client_Settings {
	transport = enet.NET_TRANSPORT_DEFAULT_SETTINGS,
	host      = "127.0.0.1",
	port      = 14544,
}

Rep_Net_Client_Session :: struct {
	allocator:       runtime.Allocator,
	transport:       enet.Net_Transport,
	transport_active: bool,
	state:           ^Rep_Client_State,
	chunk_client:    ^Rep_Chunk_Client,
	codecs:          ^Rep_Codec_Registry,
	prediction:      ^Rep_Prediction_Client,
	connection:      enet.Net_Connection_ID,
	connected:       bool,
	last_disconnect: enet.Net_Disconnect_Reason,
	request_seq:     u64,
	scratch:         [dynamic]u8,
	running:         bool,
	messages:        u64,
	chunk_errors:    u32,
	rep_errors:      u32,
	messages_sent:      u64,
	bytes_sent:         u64,
	messages_received:  u64,
	bytes_received:     u64,
}

rep_net_client_init :: proc(
	session: ^Rep_Net_Client_Session,
	state: ^Rep_Client_State,
	chunk_client: ^Rep_Chunk_Client,
	settings: Rep_Net_Client_Settings = REP_NET_CLIENT_DEFAULT_SETTINGS,
	allocator := context.allocator,
) -> bool {
	if session == nil || state == nil do return false
	if session.allocator.procedure != nil do return false
	if len(settings.host) == 0 || settings.port == 0 do return false

	session^ = {}
	session.allocator = allocator
	session.state = state
	session.chunk_client = chunk_client
	if chunk_client != nil do session.codecs = chunk_client.registry
	session.connection = enet.NET_CONNECTION_INVALID
	session.scratch = make([dynamic]u8, 0, 512, allocator)

	transport_settings := settings.transport
	transport_settings.role = .Client
	if !enet.net_transport_init(&session.transport, transport_settings, allocator) {
		delete(session.scratch)
		session^ = {}
		return false
	}
	session.transport_active = true
	if enet.net_transport_connect(&session.transport, settings.host, settings.port) != .None {
		enet.net_transport_destroy(&session.transport)
		delete(session.scratch)
		session^ = {}
		return false
	}
	session.running = true
	return true
}

rep_net_client_destroy :: proc(session: ^Rep_Net_Client_Session) {
	if session == nil do return
	if session.allocator.procedure == nil do return
	if session.transport_active {
		enet.net_transport_destroy(&session.transport)
		session.transport_active = false
	}
	delete(session.scratch)
	session^ = {}
}

@(private = "file")
rep_net_client_note_send :: proc(session: ^Rep_Net_Client_Session, ok: bool) {
	if !ok || session == nil do return
	session.messages_sent += 1
	session.bytes_sent += u64(len(session.scratch))
}

rep_net_client_send_ack :: proc(
	session: ^Rep_Net_Client_Session,
	chunk: ECS.Chunk_ID,
	seq: u64,
) -> bool {
	if session == nil || !session.running || !session.connected do return false
	if !rep_wire_encode_chunk_ack(chunk, seq, &session.scratch) do return false
	ok := enet.net_transport_send(
		&session.transport, session.connection, .Unreliable_Unsequenced, session.scratch[:],
	) == .None
	rep_net_client_note_send(session, ok)
	return ok
}

rep_net_client_send_request :: proc(
	session: ^Rep_Net_Client_Session,
	request: ^Chunk_Request,
) -> bool {
	if session == nil || request == nil || !session.running || !session.connected {
		return false
	}
	if !rep_wire_encode_chunk_request(request, &session.scratch) do return false
	ok := enet.net_transport_send(
		&session.transport, session.connection, .Reliable_Ordered, session.scratch[:],
	) == .None
	rep_net_client_note_send(session, ok)
	return ok
}

rep_net_client_request_chunks :: proc(
	session: ^Rep_Net_Client_Session,
	chunks: []ECS.Chunk_ID,
	release: []ECS.Chunk_ID = nil,
	epoch_hints: []ECS.Chunk_Epoch = nil,
) -> bool {
	if session == nil do return false
	session.request_seq += 1
	request := Chunk_Request {
		chunks      = chunks,
		epoch_hints = epoch_hints,
		release     = release,
		seq         = session.request_seq,
	}
	return rep_net_client_send_request(session, &request)
}

rep_net_client_send_interest :: proc(
	session: ^Rep_Net_Client_Session,
	position: mth.Vec3,
	radius: f32,
) -> bool {
	if session == nil || !session.running || !session.connected do return false
	if !rep_wire_encode_interest(position, radius, &session.scratch) do return false
	ok := enet.net_transport_send(
		&session.transport, session.connection, .Unreliable_Sequenced, session.scratch[:],
	) == .None
	rep_net_client_note_send(session, ok)
	return ok
}

rep_net_client_set_prediction :: proc(
	session: ^Rep_Net_Client_Session,
	prediction: ^Rep_Prediction_Client,
) -> bool {
	if session == nil do return false
	session.prediction = prediction
	return true
}

// rep_net_client_send_input sends the redundant input packet on an unreliable
// sequenced channel; loss is recovered by the last-N command redundancy.
rep_net_client_send_input :: proc(
	session: ^Rep_Net_Client_Session,
	packet: ^Rep_Input_Packet,
) -> bool {
	if session == nil || packet == nil || !session.running || !session.connected do return false
	if !rep_wire_encode_input_packet(packet, &session.scratch) do return false
	ok := enet.net_transport_send(
		&session.transport, session.connection, .Unreliable_Sequenced, session.scratch[:],
	) == .None
	rep_net_client_note_send(session, ok)
	return ok
}

@(private = "file")
rep_net_client_handle_message :: proc(session: ^Rep_Net_Client_Session, payload: []u8) {
	kind, ok := rep_wire_kind(payload)
	if !ok do return

	switch kind {
	case .Chunk_Message:
		message: Chunk_Server_Message
		if !rep_wire_decode_chunk_message(payload, &message, session.allocator) {
			session.chunk_errors += 1
			return
		}
		defer rep_wire_free_chunk_message(&message, session.allocator)
		if session.chunk_client == nil {
			session.chunk_errors += 1
			return
		}
		err := rep_chunk_client_apply_message(session.chunk_client, &message)
		if err != .None {
			session.chunk_errors += 1
			return
		}
		session.messages += 1
		if message.kind == .Delta {
			_ = rep_net_client_send_ack(session, message.chunk, message.seq)
		}

	case .Rep_Packet:
		packet: Rep_Packet
		if !rep_wire_decode_rep_packet(payload, &packet, session.allocator) {
			session.rep_errors += 1
			return
		}
		defer rep_wire_free_rep_packet(&packet)
		if session.state == nil || session.codecs == nil {
			session.rep_errors += 1
			return
		}
		_, applied := rep_apply_packet(session.state, session.codecs, &packet)
		if !applied {
			session.rep_errors += 1
			return
		}
		if session.prediction != nil {
			_, prediction_applied := rep_prediction_client_apply_packet(session.prediction, &packet)
			if !prediction_applied {
				session.rep_errors += 1
				return
			}
		}
		session.messages += 1

	case .Chunk_Request, .Chunk_Ack, .Interest_Update, .Input_Packet:
		// Server -> client control messages are not expected in this slice.
	}
}

rep_net_client_update :: proc(
	session: ^Rep_Net_Client_Session,
	now_ms: u64,
	tick: u64,
) -> (processed: int, ok: bool) {
	if session == nil || !session.running do return 0, false
	if session.chunk_client != nil do rep_chunk_client_set_time(session.chunk_client, tick)

	enet.net_transport_update(&session.transport, now_ms)
	event: enet.Net_Event
	for enet.net_transport_poll_event(&session.transport, &event) {
		switch event.kind {
		case .Connected:
			session.connection = event.connection
			session.connected = true
		case .Disconnected:
			session.connected = false
			session.connection = enet.NET_CONNECTION_INVALID
			session.last_disconnect = event.reason
		case .Message:
			session.messages_received += 1
			session.bytes_received += u64(len(event.payload))
			rep_net_client_handle_message(session, event.payload)
			processed += 1
		}
		enet.net_event_destroy(&session.transport, &event)
	}
	return processed, true
}
