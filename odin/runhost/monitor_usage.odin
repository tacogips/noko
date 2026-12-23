package runhost

// RC3 monitored usage settlement. This file owns the public settlement decision.
// The only cost authority is a terminal adapter report that carries Cost_USD.
// No rate, token count or stream event ever becomes a cost.

import agent "../../vendor/miko/agent"
import au "../agentusage"
import rc "../recovery"
import rs "../runstate"

// The receipt decided for the worker being settled. Lives only in mon_settle.
@(private)
Monitor_Claim :: struct {
	armed:  bool,
	defect: bool, // a required report is missing, invalid or wrongly bound
	key:    rs.Key,
	cost:   rc.Cost,
}

// Scalar evidence of one joined worker. A snapshot is a verified successful
// report copied after the physical join. It is required when the worker
// succeeded without a stop. Definite means the adapter proved a terminal turn
// with no outstanding effect.
Monitor_Report :: struct {
	snapshot: bool,
	required: bool,
	definite: bool,
	usage:    agent.Usage,
}

// Pending leaves the attempt unsettled. Settle yields one receipt cost.
Monitor_Verdict :: enum u8 {Pending, Settle, Missing_Report, Bad_Cost}

monitor_usage_decide :: proc(r: Monitor_Report) -> (cost: rc.Cost, verdict: Monitor_Verdict) {
	if r.snapshot {
		sample, status := au.canonical_sample(r.usage)
		if status != .Applied {
			return {}, .Bad_Cost
		}
		present := .Cost_USD in sample.present
		return rc.Cost{present = present, units = sample.cost_nano}, .Settle
	}
	if r.required {
		return {}, .Missing_Report
	}
	if r.definite {
		return {}, .Settle
	}
	return {}, .Pending
}
