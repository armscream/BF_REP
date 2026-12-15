// BF_REP/Server.odin
//
// Fixed-tick replication server session shared by HEADLESS (no renderer) and
// LOCAL (listen server with a loopback host client) builds. The session owns
// per-client connection state, policy timing and delta packets; the same record
// path serves both modes, and the loopback host applies through
// `rep_apply_packet` instead of copying state directly.

package BF_REP

import "base:runtime"
import "core:time"
import ECS "../BF_ECS"
import ode "../BF_ECS/ode_ecs/src"

Rep_Client_Status :: enum u8 {
	Connecting,
	Connected,
	Disconnecting,
}

Rep_Server_Settings :: struct {
	mode:              Server_Mode,
	// Snapshot cadence in simulation ticks. 0 and 1 snapshot every tick.
	snapshot_interval: u32,
}

REP_SERVER_DEFAULT_SETTINGS :: Rep_Server_Settings {
	mode              = .Headless,
	snapshot_interval = 1,
}

Rep_Server_Client :: struct {
	id:                 Client_ID,
	status:             Rep_Client_Status,
	connected_tick:     u64,
	send_states:        map[Rep_Send_Key]Rep_Send_State,
	packet:             Rep_Packet,
	last_snapshot_tick: u64,
	has_snapshot:       bool,
}

Rep_Server :: struct {
	allocator:          runtime.Allocator,
	world:              ^ECS.World,
	table:              ^ode.Table(Rep_Component),
	codecs:             ^Rep_Codec_Registry,
	settings:           Rep_Server_Settings,
	tick:               u64,
	clients:            [dynamic]Rep_Server_Client,
	client_index:       map[Client_ID]int,
	// Loopback host client (LOCAL mode only). Its packet is applied through the
	// normal client path on the same tick it is built.
	local_host_id:      Client_ID,
	local_host:         ^Rep_Client_State,
	local_host_codecs:  ^Rep_Codec_Registry,
	// Optional prediction authority and loopback prediction client.
	prediction:         ^Rep_Prediction_Server,
	local_prediction:   ^Rep_Prediction_Client,
	metrics:            Rep_Metrics,
}

rep_server_init :: proc(
	server: ^Rep_Server,
	world: ^ECS.World,
	table: ^ode.Table(Rep_Component),
	codecs: ^Rep_Codec_Registry,
	settings: Rep_Server_Settings = REP_SERVER_DEFAULT_SETTINGS,
	allocator := context.allocator,
) -> bool {
	if server == nil || world == nil || table == nil || codecs == nil do return false
	if server.allocator.procedure != nil do return false
	server^ = {}
	server.allocator = allocator
	server.world = world
	server.table = table
	server.codecs = codecs
	server.settings = settings
	server.clients = make([dynamic]Rep_Server_Client, 0, 8, allocator)
	server.client_index = make(map[Client_ID]int, allocator)
	return true
}

rep_server_destroy :: proc(server: ^Rep_Server) {
	if server == nil do return
	for &client in server.clients {
		delete(client.send_states)
		rep_packet_destroy(&client.packet)
	}
	delete(server.clients)
	delete(server.client_index)
	server^ = {}
}

rep_server_find_client :: proc(server: ^Rep_Server, id: Client_ID) -> ^Rep_Server_Client {
	if server == nil || id == CLIENT_SERVER do return nil
	index, ok := server.client_index[id]
	if !ok || index < 0 || index >= len(server.clients) do return nil
	return &server.clients[index]
}

rep_server_add_client :: proc(server: ^Rep_Server, id: Client_ID) -> bool {
	if server == nil || id == CLIENT_SERVER do return false
	if rep_server_find_client(server, id) != nil do return false
	client := Rep_Server_Client{id = id, status = .Connecting}
	client.send_states = make(map[Rep_Send_Key]Rep_Send_State, server.allocator)
	if !rep_packet_init(&client.packet, server.allocator) {
		delete(client.send_states)
		return false
	}
	append(&server.clients, client)
	server.client_index[id] = len(server.clients) - 1
	return true
}

rep_server_set_client_status :: proc(
	server: ^Rep_Server,
	id: Client_ID,
	status: Rep_Client_Status,
) -> bool {
	client := rep_server_find_client(server, id)
	if client == nil do return false
	if status == .Connected && client.status != .Connected {
		client.connected_tick = server.tick
	}
	client.status = status
	return true
}

rep_server_attach_prediction :: proc(
	server: ^Rep_Server,
	prediction: ^Rep_Prediction_Server,
) -> bool {
	if server == nil do return false
	server.prediction = prediction
	return true
}

rep_server_set_local_prediction :: proc(
	server: ^Rep_Server,
	prediction: ^Rep_Prediction_Client,
) -> bool {
	if server == nil do return false
	server.local_prediction = prediction
	return true
}

rep_server_remove_client :: proc(server: ^Rep_Server, id: Client_ID) -> bool {
	if server == nil || id == CLIENT_SERVER do return false
	index, ok := server.client_index[id]
	if !ok || index < 0 || index >= len(server.clients) do return false
	delete(server.clients[index].send_states)
	rep_packet_destroy(&server.clients[index].packet)
	if index < len(server.clients) - 1 {
		server.clients[index] = server.clients[len(server.clients) - 1]
		server.client_index[server.clients[index].id] = index
	}
	pop(&server.clients)
	delete_key(&server.client_index, id)
	if server.local_host_id == id {
		server.local_host_id = CLIENT_SERVER
		server.local_host = nil
		server.local_host_codecs = nil
		server.local_prediction = nil
	}
	return true
}

// rep_server_attach_local_host registers the LOCAL-mode loopback client. The
// host receives the same delta packet as a remote client and applies it with
// `rep_apply_packet`.
rep_server_attach_local_host :: proc(
	server: ^Rep_Server,
	id: Client_ID,
	client: ^Rep_Client_State,
	client_codecs: ^Rep_Codec_Registry,
) -> bool {
	if server == nil || server.settings.mode != .Local do return false
	if client == nil || client_codecs == nil || server.local_host != nil do return false
	if !rep_server_add_client(server, id) do return false
	if !rep_server_set_client_status(server, id, .Connected) {
		_ = rep_server_remove_client(server, id)
		return false
	}
	server.local_host_id = id
	server.local_host = client
	server.local_host_codecs = client_codecs
	return true
}

rep_server_snapshot_due :: proc(server: ^Rep_Server) -> bool {
	if server == nil do return false
	interval := server.settings.snapshot_interval
	if interval <= 1 do return true
	return (server.tick % u64(interval)) == 0
}

// rep_server_step advances the fixed simulation tick and, when the snapshot
// cadence is due, clears every client's previous packet and builds a new delta
// for each Connected client. In LOCAL mode the loopback host packet is applied
// immediately through the client path. The ECS dirty set is cleared once after
// all clients have been served.
rep_server_step :: proc(
	server: ^Rep_Server,
	owner_of: Rep_Owner_Query = nil,
	owner_data: rawptr = nil,
) -> (records: int, ok: bool) {
	if server == nil || server.world == nil || server.table == nil || server.codecs == nil {
		return 0, false
	}
	server.tick += 1
	server.metrics.ticks += 1
	for &client in server.clients {
		rep_packet_clear(&client.packet)
		client.has_snapshot = false
	}
	if server.prediction != nil {
		_, prediction_ok := rep_prediction_server_step(server.prediction, server.tick)
		if !prediction_ok do return records, false
	}
	if !rep_server_snapshot_due(server) do return 0, true

	keys := ECS.world_revision_dirty(server.world)
	for i in 0 ..< len(server.clients) {
		client := &server.clients[i]
		if client.status != .Connected do continue
		build_start := time.tick_now()
		count, built := rep_build_delta(
			server.world, server.table, keys, client.id,
			owner_of, owner_data, server.codecs, &client.send_states,
			server.tick, &client.packet,
		)
		build_elapsed := time.duration_nanoseconds(time.tick_since(build_start))
		if build_elapsed > 0 do server.metrics.serialize_ns += u64(build_elapsed)
		server.metrics.serialize_calls += 1
		if !built do return records, false
		records += count
		server.metrics.records_out += u64(count)
		server.metrics.messages_out += 1
		server.metrics.bytes_out += u64(len(client.packet.bytes)) +
			u64(len(client.packet.records) * REP_WIRE_RECORD_FIXED_BYTES) +
			u64(len(client.packet.prediction_records) * 32)
		if server.prediction != nil {
			_ = rep_prediction_server_write_snapshot(server.prediction, client.id, &client.packet)
		}
		client.last_snapshot_tick = server.tick
		client.has_snapshot = true
		if server.local_host != nil && client.id == server.local_host_id {
			_, applied := rep_apply_packet(server.local_host, server.local_host_codecs, &client.packet)
			if !applied do return records, false
			if server.local_prediction != nil {
				_, prediction_applied := rep_prediction_client_apply_packet(
					server.local_prediction, &client.packet,
				)
				if !prediction_applied do return records, false
			}
		}
	}
	ECS.world_revision_clear_dirty(server.world)
	return records, true
}
