// BF_REP/Metrics.odin
//
// Replication profiling counters and budget checks. The chunk server records
// gather/serialize time and wire bytes; tests and tools can check a frame or
// session against fixed budgets instead of inspecting ad-hoc fields.

package BF_REP

Rep_Metrics :: struct {
	gather_ns:        u64,
	gather_calls:     u64,
	serialize_ns:     u64,
	serialize_calls:  u64,
	records_out:      u64,
	messages_out:     u64,
	bytes_out:        u64,
	bytes_in:         u64,
	peak_client_bytes: int,
	ticks:            u64,
}

rep_metrics_reset :: proc(metrics: ^Rep_Metrics) {
	if metrics != nil do metrics^ = {}
}

Rep_Metrics_Budget :: struct {
	max_gather_ns:         u64,
	max_serialize_ns:      u64,
	max_peak_client_bytes: int,
}

Rep_Metrics_Budget_Result :: struct {
	ok:              bool,
	gather_over:     bool,
	serialize_over:  bool,
	bandwidth_over:  bool,
}

rep_metrics_check_budget :: proc(
	metrics: ^Rep_Metrics,
	budget: Rep_Metrics_Budget,
) -> Rep_Metrics_Budget_Result {
	if metrics == nil do return {}
	result := Rep_Metrics_Budget_Result{ok = true}
	if budget.max_gather_ns > 0 && metrics.gather_ns > budget.max_gather_ns {
		result.gather_over = true
		result.ok = false
	}
	if budget.max_serialize_ns > 0 && metrics.serialize_ns > budget.max_serialize_ns {
		result.serialize_over = true
		result.ok = false
	}
	if budget.max_peak_client_bytes > 0 && metrics.peak_client_bytes > budget.max_peak_client_bytes {
		result.bandwidth_over = true
		result.ok = false
	}
	return result
}
