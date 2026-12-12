// BF_REP/Events.odin
//
// RepNotify: client-side callbacks fired when a replicated component changes.
// Durable state changes go through Rep_Component; this is the notification half,
// not a second replication path. Collect from the ECS dirty keys, then dispatch
// after the state has been applied.

package BF_REP

import "base:runtime"
import ECS "../BF_ECS"

Rep_Notify_Proc :: proc(
	entity: ECS.Entity,
	component: ECS.Component_ID,
	revision: ECS.Component_Revision,
	user_data: rawptr,
)

Rep_Event :: struct {
	entity:    ECS.Entity,
	component: ECS.Component_ID,
	revision:  ECS.Component_Revision,
}

Rep_Notify :: struct {
	component: ECS.Component_ID,
	callback:  Rep_Notify_Proc,
}

Rep_Event_Queue :: struct {
	allocator: runtime.Allocator,
	events:    [dynamic]Rep_Event,
	notifies:  [dynamic]Rep_Notify,
}

rep_event_queue_init :: proc(
	queue: ^Rep_Event_Queue,
	allocator := context.allocator,
) -> bool {
	if queue == nil do return false
	if queue.allocator.procedure != nil do return false
	queue.allocator = allocator
	queue.events = make([dynamic]Rep_Event, 0, 32, allocator)
	queue.notifies = make([dynamic]Rep_Notify, 0, 8, allocator)
	return true
}

rep_event_queue_destroy :: proc(queue: ^Rep_Event_Queue) {
	if queue == nil do return
	delete(queue.events)
	delete(queue.notifies)
	queue^ = {}
}

// rep_event_register subscribes a callback to one component. COMPONENT_INVALID
// subscribes to every component (a wildcard used for debugging/telemetry).
rep_event_register :: proc(
	queue: ^Rep_Event_Queue,
	component: ECS.Component_ID,
	callback: Rep_Notify_Proc,
) -> bool {
	if queue == nil || callback == nil do return false
	append(&queue.notifies, Rep_Notify{component = component, callback = callback})
	return true
}

// rep_event_collect copies changed (entity, component) keys into the queue. The
// caller clears the ECS dirty set after every consumer has read it.
rep_event_collect :: proc(
	world: ^ECS.World,
	queue: ^Rep_Event_Queue,
	keys: []ECS.Revision_Key,
) -> int {
	if world == nil || queue == nil do return 0
	count := 0
	for key in keys {
		if key.component == ECS.COMPONENT_INVALID do continue
		entity := ECS.Entity {
			ix  = key.entity_ix,
			gen = key.entity_gen,
		}
		append(&queue.events, Rep_Event {
			entity    = entity,
			component = key.component,
			revision  = ECS.world_revision_get(world, entity, key.component),
		})
		count += 1
	}
	return count
}

// rep_event_dispatch fires every matching callback, then clears the queue.
rep_event_dispatch :: proc(queue: ^Rep_Event_Queue, user_data: rawptr = nil) -> int {
	if queue == nil do return 0
	fired := 0
	for event in queue.events {
		for notify in queue.notifies {
			if notify.component != ECS.COMPONENT_INVALID && notify.component != event.component do continue
			notify.callback(event.entity, event.component, event.revision, user_data)
			fired += 1
		}
	}
	clear(&queue.events)
	return fired
}
