# exercise-01 — AI Fabric SLI Catalogue Authoring — Reference Solution

Reference implementation for the [exercise-01 brief](../../../lessons/mod-109-fabric-observability-and-telemetry/exercises/exercise-01-ai-fabric-sli-catalogue-authoring.md). Pod substrate: the 512-host Spectrum-X RoCE pod from the problem statement (4096 GPUs, 8 rails, 128 SN5600 leaves, 32 SN5600/SN5400 spines, ConnectX-7 at 400 Gb/s, WEKA storage overlay on TC1, UFM + NetQ + DOCA DTS + gNMI telemetry).

## 1. Solution overview

The deliverable is a two-file SLI catalogue for the pod — `sli-catalogue.yaml` (machine-readable, source of truth) and `sli-catalogue.md` (prose rationale, deficiencies, change log). The catalogue covers at least one SLI per family in Chapter 2 of the module, uses the handoff-document shape from Chapter 7, and names a concrete counter path for every measurement source.

The scoring frame for a correct solution:

- **Family coverage.** All six families are populated (links, lossless, discards, routing, collective, host-side). Required SLIs: 1.1, 1.3, 1.4, 2.1, 2.2, 2.3, 2.4, 3.1, 4.1 or 4.2, 5.1, 5.2, 6.1.
- **Per-SLI completeness.** Every entry carries `id`, `version`, `definition`, `measurement_source[]` with a concrete path, `prometheus_series`, `labels`, `rate_s`, `aggregation`, `bands`, `false_positives[]`, `correlation_peers[]`.
- **Pod-anchored thresholds.** Thresholds are Chapter 2's defaults *adjusted for this pod* (400 Gb/s Spectrum-X, TC1 storage overlay, DGX H100). The Markdown explains each adjustment in one sentence.
- **Known deficiencies.** The pod does not have INT silicon, so flow-telemetry SLIs that would otherwise live here are explicitly out of scope. Any Chapter 2 SLI with no pipeline on this pod is called out rather than invented.
- **Pipeline-liveness.** The catalogue includes "SLI on the SLI" meta-entries so a dead pipeline does not masquerade as a healthy fabric.
- **Change log.** `v1.0.0` entry with author and date.

The design posture is conservative: when a counter name differs across vendor releases (e.g. `prio3_pause_duration` vs `prio3_pause_duration_ns`), the catalogue names the version and flags the paired `needs-research` item instead of guessing.

## 2. Worked answer or implementation

### 2.1 `sli-catalogue.yaml` — machine-readable catalogue

```yaml
catalogue:
  pod: ai-fabric-pod-01
  version: 1.0.0
  substrate:
    hosts: 512
    gpus: 4096
    rails: 8
    compute_fabric:
      technology: rocev2
      leaf_platform: nvidia-sn5600
      spine_platform: nvidia-sn5600   # or sn5400; keep one choice per pod
      nic: nvidia-connectx-7-400g
      per_rail_bandwidth_gbps: 400
    storage_fabric:
      technology: shared-compute-overlay-tc1
      filesystem: weka
      storage_nics_per_host: 8
    telemetry:
      ufm_version: "needs-research-pin-pod-version"   # UFM Telemetry on storage-side IB SM
      netq_version: "needs-research-pin-pod-version"  # NetQ on compute leaves/spines
      doca_dts_version: "needs-research-pin-pod-version"
      gnmic_version: "needs-research-pin-pod-version"
      nccl_version: ">=2.21"   # profiler plugin interface present
    canonical_labels:
      - pod
      - rail
      - switch
      - switch_role     # leaf | spine | storage-leaf
      - port
      - priority
      - host
      - nic
      - tenant          # optional; only set where mapping exists

slis:

  # ─────────────────────────────────────────────── Family 1 — link integrity
  - sli:
      id: fabric.link.link_flap_count
      version: 1.0.0
      definition: >
        Count of link-state up/down transitions per port over a sliding
        5-minute window. Derived from monotonic flap counter deltas, not
        from current oper-status.
      measurement_source:
        - counter: ifOperStatus / last-change delta
          kind: gnmi
          path: openconfig:/interfaces/interface/state/counters/last-change
        - counter: netq_link_flap_count
          kind: netq
          path: netq.interfaces.state.flap_counter
      prometheus_series: fabric_link_flap_total
      labels: [pod, rail, switch, switch_role, port]
      rate_s: 10
      aggregation: per_port
      bands:
        normal: "== 0 per 5m"
        warning: "== 1 per 5m"
        critical: ">= 2 per 5m"
      false_positives:
        - "scheduled firmware upgrade on a single port — filter by maintenance_window label"
        - "SFP hot-swap during scheduled optic replacement"
      correlation_peers:
        - fabric.link.crc_error_rate_per_1e9
        - fabric.link.fec_uncorrectable_rate

  - sli:
      id: fabric.link.crc_error_rate_per_1e9
      version: 1.0.0
      definition: >
        CRC/FCS errors per 10^9 frames received on the port, computed as
        rate(in_crc_errors[1m]) / rate(in_octets[1m]/avg_frame_bytes) * 1e9.
      measurement_source:
        - counter: in-crc-errors
          kind: gnmi
          path: openconfig:/interfaces/interface/ethernet/state/counters/in-crc-errors
        - counter: rx_crc_errors
          kind: ethtool
          path: ethtool_stats.rx_crc_errors
      prometheus_series: fabric_crc_error_rate_per_1e9
      labels: [pod, rail, switch, switch_role, port]
      rate_s: 1
      aggregation: per_port
      bands:
        normal: "== 0"
        warning: "1..10"
        critical: "> 10"
      false_positives:
        - "fresh optic insertion — suppress 2 minutes post link-up"
        - "MTU misconfiguration on host — correlate with frames_too_long"
      correlation_peers:
        - fabric.link.fec_uncorrectable_rate
        - fabric.discard.port_rcv_discards_prio

  - sli:
      id: fabric.link.fec_uncorrectable_rate
      version: 1.0.0
      definition: >
        RS-FEC uncorrectable codeword rate per port; each uncorrectable
        codeword is a dropped frame. Also track corrected-codeword trend
        as a leading indicator.
      measurement_source:
        - counter: rx_uncorrectable_cnt
          kind: ethtool
          path: ethtool_stats.rx_uncorrectable_cnt
        - counter: rx_corrected_cnt
          kind: ethtool
          path: ethtool_stats.rx_corrected_cnt
      prometheus_series:
        - fabric_fec_uncorrectable_total
        - fabric_fec_corrected_total
      labels: [pod, rail, switch, switch_role, port]
      rate_s: 1
      aggregation: per_port
      bands:
        normal: "uncorrectable == 0"
        warning: "1..10 per 1e9 codewords"
        critical: "> 10 per 1e9 codewords"
      false_positives:
        - "link-training ramp during initial bring-up"
      correlation_peers:
        - fabric.link.crc_error_rate_per_1e9
        - fabric.link.link_flap_count

  # ─────────────────────────────────────────────── Family 2 — lossless fabric
  - sli:
      id: fabric.lossless.pfc_pause_duration_ns_per_minute
      version: 1.0.0
      definition: >
        Time (ns) the port spent in XOFF on the specified priority over
        the last 1-minute window.
      measurement_source:
        - counter: prio3_pause_duration_ns
          kind: netq
          path: netq.counters.pfc.prio3_pause_duration_ns
        - counter: prio7_pause_duration_ns
          kind: netq
          path: netq.counters.pfc.prio7_pause_duration_ns
      prometheus_series: fabric_pfc_pause_duration_ns_total
      labels: [pod, rail, switch, switch_role, port, priority]
      rate_s: 1
      aggregation: per_port_per_priority
      bands:
        normal: "< 1e6 (1 ms) per 1m"
        warning: "1e6..1e7 (1..10 ms) per 1m"
        critical: "> 1e7 (>10 ms) per 1m"
      false_positives:
        - "deliberate buffer-stress qualification on staging port — maintenance_window"
      correlation_peers:
        - fabric.lossless.ecn_marked_ratio
        - fabric.lossless.cnp_sent_ratio
        - fabric.discard.port_rcv_discards_prio

  - sli:
      id: fabric.lossless.ecn_marked_ratio
      version: 1.0.0
      definition: >
        Ratio of ECN-CE-marked transmitted packets to total transmitted
        packets on priority 3, averaged over 10-second bins.
      measurement_source:
        - counter: tx_ecn_marked (prio 3)
          kind: netq
          path: netq.counters.qos.tx_ecn_marked_prio3
        - counter: tx_packets (prio 3)
          kind: netq
          path: netq.counters.qos.tx_packets_prio3
      prometheus_series: fabric_ecn_marked_ratio
      labels: [pod, rail, switch, switch_role, port, priority]
      rate_s: 1
      aggregation: per_port_per_priority
      bands:
        normal: "0.001..0.05"
        warning: "< 0.001 with NCCL load present (likely under-marking)"
        critical: "> 0.05"
      false_positives:
        - "< 1-second incast bursts — aggregate over 10 s to filter"
      correlation_peers:
        - fabric.lossless.pfc_pause_duration_ns_per_minute
        - fabric.lossless.cnp_sent_ratio
        - fabric.collective.nccl_tail_latency

  - sli:
      id: fabric.lossless.cnp_sent_ratio
      version: 1.0.0
      definition: >
        Ratio of CNPs sent by the receiver NIC to RoCE packets received
        on priority 3, per NIC, per 10-second bin.
      measurement_source:
        - counter: np_cnp_sent
          kind: doca_dts
          path: /sys/class/infiniband/mlx5_X/ports/1/hw_counters/np_cnp_sent
        - counter: rx_packets_prio3
          kind: doca_dts
          path: ethtool_stats.rx_prio3_packets
      prometheus_series: fabric_cnp_sent_ratio
      labels: [pod, host, nic, priority]
      rate_s: 1
      aggregation: per_nic
      bands:
        normal: "0.0001..0.01"
        warning: "0.01..0.05"
        critical: "> 0.05"
      false_positives:
        - "configuration push that temporarily lowers min_time_between_cnps"
      correlation_peers:
        - fabric.lossless.pfc_pause_duration_ns_per_minute
        - fabric.lossless.ecn_marked_ratio
        - fabric.collective.nccl_tail_latency

  - sli:
      id: fabric.lossless.pfc_watchdog_storm_total
      version: 1.0.0
      definition: >
        Count of PFC watchdog storm-detected events per port per priority
        over the last 1-minute window. Any nonzero value pages immediately.
      measurement_source:
        - counter: pfcwd_storm_detected
          kind: netq
          path: netq.counters.pfc_watchdog.storm_detected
      prometheus_series: fabric_pfc_watchdog_storm_total
      labels: [pod, rail, switch, switch_role, port, priority]
      rate_s: 1
      aggregation: per_port_per_priority
      bands:
        normal: "== 0"
        critical: "> 0 (page immediately)"
      false_positives:
        - "staging-segment watchdog qualification tests — maintenance_window"
      correlation_peers:
        - fabric.lossless.pfc_pause_duration_ns_per_minute
        - fabric.discard.port_rcv_discards_prio
        - fabric.routing.ar_reroute_events

  # ─────────────────────────────────────────────── Family 3 — discards
  - sli:
      id: fabric.discard.port_rcv_discards_prio
      version: 1.0.0
      definition: >
        Count of packets discarded on receive per port per priority over
        1-minute bins. On lossless priority 3, any discard is critical.
      measurement_source:
        - counter: rx_prio3_discards
          kind: netq
          path: netq.counters.qos.rx_prio3_discards
        - counter: in-discards
          kind: gnmi
          path: openconfig:/interfaces/interface/state/counters/in-discards
      prometheus_series: fabric_port_rcv_discards_total
      labels: [pod, rail, switch, switch_role, port, priority]
      rate_s: 1
      aggregation: per_port_per_priority
      bands:
        normal_prio3: "== 0 per 1m"
        warning_prio3: "1..100 per 1m (tolerate single flap-flush)"
        critical_prio3: "> 100 per 1m"
        normal_prio0_prio7: "ratio to tx_packets < 1e-6"
      false_positives:
        - "link up/down flush — correlate with fabric.link.link_flap_count"
      correlation_peers:
        - fabric.lossless.pfc_pause_duration_ns_per_minute
        - fabric.link.crc_error_rate_per_1e9

  # ─────────────────────────────────────────────── Family 4 — routing
  - sli:
      id: fabric.routing.ar_reroute_events
      version: 1.0.0
      definition: >
        Count of Spectrum-X adaptive-routing reroute decisions per switch
        per 1-minute window. The SLI is the *trend*, not an absolute number.
      measurement_source:
        - counter: ar_reroutes
          kind: netq
          path: netq.counters.ar.ar_reroutes
      prometheus_series: fabric_ar_reroute_events_total
      labels: [pod, rail, switch, switch_role]
      rate_s: 10
      aggregation: per_switch
      bands:
        normal: "steady baseline per switch"
        warning: "> 3x 1-hour rolling baseline"
        critical: "> 10x 1-hour rolling baseline AND NCCL tail elevated"
      false_positives:
        - "topology change event — filter by topology_version label"
        - "AR profile reload"
      correlation_peers:
        - fabric.lossless.pfc_pause_duration_ns_per_minute
        - fabric.collective.nccl_tail_latency

  # ─────────────────────────────────────────────── Family 5 — collective
  - sli:
      id: fabric.collective.nccl_tail_latency
      version: 1.0.0
      definition: >
        p99 wall-clock completion time of a collective op per (comm, op,
        msg_bucket) over a 5-minute window, expressed as a ratio to the
        rolling-30-day median baseline.
      measurement_source:
        - counter: nccl_coll_duration_seconds
          kind: nccl_profiler
          path: "NCCL_PROFILER_PLUGIN emitted histogram (ext-profiler API)"
      prometheus_series: coll_allreduce_latency_seconds_bucket
      labels: [pod, job, comm, collective, msg_bucket, rank]
      rate_s: 1
      aggregation: per_comm_op_msgbucket
      bands:
        normal: "p99 / baseline < 1.2"
        warning: "p99 / baseline in [1.2, 2.0]"
        critical: "p99 / baseline > 2.0"
      false_positives:
        - "workload shape change (rank count, msg size) shifts baseline — bucket by (comm_size, msg_bucket)"
      correlation_peers:
        - fabric.collective.nccl_hang
        - fabric.lossless.pfc_pause_duration_ns_per_minute
        - fabric.host.dcgm_nvlink_fabric_health

  - sli:
      id: fabric.collective.nccl_hang
      version: 1.0.0
      definition: >
        Boolean per rank/comm: proxy thread has made no progress for the
        configured hang window (NCCL_IB_TIMEOUT or watchdog). Carries the
        stuck collective metadata (op, msg_size, peer, QP, nic).
      measurement_source:
        - counter: nccl_hang_detected
          kind: nccl_profiler
          path: "NCCL_ASYNC_ERROR_HANDLING=1 hang-detector event; PyTorch TORCH_NCCL_DUMP_ON_TIMEOUT flight-recorder JSON"
      prometheus_series: coll_nccl_hang_detected_total
      labels: [pod, job, comm, rank, host, nic]
      rate_s: 10
      aggregation: event
      bands:
        normal: "== 0"
        critical: "> 0 (page immediately)"
      false_positives:
        - "graceful workload shutdown — filter by job_state label"
      correlation_peers:
        - fabric.lossless.pfc_watchdog_storm_total
        - fabric.discard.port_rcv_discards_prio
        - fabric.link.link_flap_count

  # ─────────────────────────────────────────────── Family 6 — host-side
  - sli:
      id: fabric.host.dcgm_nvlink_fabric_health
      version: 1.0.0
      definition: >
        Composite of DCGM fields reflecting fabric-side GPU health:
        NVLink replay / recovery / flit-CRC errors and PCIe replay.
      measurement_source:
        - counter: DCGM_FI_DEV_NVLINK_REPLAY_ERROR_COUNT_TOTAL
          kind: dcgm
          path: dcgm-exporter:/metrics (DCGM field ID)
        - counter: DCGM_FI_DEV_NVLINK_RECOVERY_ERROR_COUNT_TOTAL
          kind: dcgm
          path: dcgm-exporter:/metrics
        - counter: DCGM_FI_DEV_NVLINK_FLIT_CRC_ERROR_COUNT_TOTAL
          kind: dcgm
          path: dcgm-exporter:/metrics
        - counter: DCGM_FI_DEV_PCIE_REPLAY_COUNTER
          kind: dcgm
          path: dcgm-exporter:/metrics
      prometheus_series:
        - DCGM_FI_DEV_NVLINK_REPLAY_ERROR_COUNT_TOTAL
        - DCGM_FI_DEV_NVLINK_RECOVERY_ERROR_COUNT_TOTAL
        - DCGM_FI_DEV_NVLINK_FLIT_CRC_ERROR_COUNT_TOTAL
        - DCGM_FI_DEV_PCIE_REPLAY_COUNTER
      labels: [pod, host, gpu]
      rate_s: 1
      aggregation: per_gpu
      bands:
        normal: "all == 0"
        warning: "any > 0 (any nonzero NVLink error on H100 is diagnostic per NVIDIA DGX H100 manual)"  # <!-- needs-research: cite the specific NVIDIA DGX H100 service manual section -->
        critical: "sustained growth > 0 across polling windows"
      false_positives:
        - "GPU reset event — filter by host_reset_event"
      correlation_peers:
        - fabric.collective.nccl_tail_latency
        - fabric.collective.nccl_hang

  # ─────────────────────────────────────────────── Pipeline-liveness ("SLI on the SLI")
  - sli:
      id: meta.pipeline.scrape_up
      version: 1.0.0
      definition: >
        Prometheus up{} liveness for each telemetry source job.
      measurement_source:
        - counter: up
          kind: prometheus
          path: up{job=~"ufm-telemetry|netq-remote-write-receiver|doca-dts|gnmic"}
      prometheus_series: up
      labels: [pod, job, instance]
      rate_s: 15
      aggregation: per_job_per_instance
      bands:
        normal: "all == 1"
        critical: "any == 0 for >= 2 scrapes"
      false_positives:
        - "scheduled telemetry-stack rollout — maintenance_window"
      correlation_peers: []

  - sli:
      id: meta.pipeline.freshness
      version: 1.0.0
      definition: >
        time() - timestamp(last_counter_sample{...}); age in seconds
        since the last counter sample arrived for each catalogue SLI.
      measurement_source:
        - counter: freshness_seconds
          kind: prometheus
          path: time() - max(timestamp(fabric_* unless on() meta.*))
      prometheus_series: fabric_counter_freshness_seconds
      labels: [pod, sli_id]
      rate_s: 15
      aggregation: per_sli
      bands:
        normal: "< 2 * configured rate_s"
        warning: "2..5 * configured rate_s"
        critical: "> 5 * configured rate_s"
      false_positives:
        - "maintenance_window for the source system"
      correlation_peers:
        - meta.pipeline.scrape_up

change_log:
  - version: 1.0.0
    date: 2026-12-08
    author: ai-network-engineer
    summary: Initial catalogue for pod ai-fabric-pod-01.
```

### 2.2 `sli-catalogue.md` — prose complement

The Markdown is the handoff document the SRE peer reads first. Suggested structure, grounded in Chapter 7's template:

```markdown
# AI Fabric SLI Catalogue — ai-fabric-pod-01

- **Version:** 1.0.0
- **Owner:** ai-network-engineer team
- **Consumer:** ai-infra-sre team
- **Reviewed:** 2026-12-08  ·  **Next review:** 2027-03-08

## 1. Pod baseline
512 DGX H100 hosts; 4096 GPUs across 8 rails. Compute fabric: NVIDIA
Spectrum-X RoCE; 128 SN5600 leaves, 32 SN5600 (or SN5400) spines;
ConnectX-7 NICs at 400 Gb/s per rail. Storage fabric: shared compute
overlay in TC1 per the mod-107 four-class policy; WEKA cluster across
8 storage NICs per host. Telemetry stack: UFM Telemetry on the
storage-side IB SM; NetQ on compute leaves and spines; DOCA Telemetry
Service on every host; gNMI as backup; Prometheus + Grafana centrally.

Declared supported versions:
- NCCL >= 2.21 (profiler-plugin API present per the NVIDIA/nccl
  ext-profiler README).
- UFM Enterprise, NetQ server, DOCA DTS — pod-local versions pinned in
  the YAML with `<!-- needs-research: ... -->` markers until confirmed
  against the pod deployment manifest.

## 2. Family-by-family rationale

### Family 1 — link integrity
The three SLIs here (1.1 link flap, 1.3 CRC rate, 1.4 FEC) are the
physical-layer signal that a cable or optic is degrading. Thresholds
follow Chapter 2 directly: 400 Gb/s on Spectrum-X uses RS-FEC(544,514)
by design, so a nonzero corrected-codeword rate is expected; the SLI
is the *trend* and the uncorrectable count. Pod customisation: none.
Chapter 2 numbers derive from IEEE 802.3-2022 BER targets and are the
correct starting point for this pod.

### Family 2 — lossless fabric
All four SLIs are populated (2.1 PFC pause, 2.2 ECN marks, 2.3 CNP
rate, 2.4 PFC watchdog). Thresholds follow Chapter 2 and the DCQCN
"goldilocks" picture from mod-107 Chapter 2. Pod customisation: the
storage overlay uses TC1 (not TC3) per the mod-107 four-class policy;
storage-leaf port SLIs are labelled with `switch_role=storage-leaf`
and queried on `priority=1` instead of `priority=3`.

### Family 3 — discards
Only 3.1 PortRcvDiscards is populated at v1.0.0; 3.2 NIC-level drops
is a v1.1.0 backlog item pending DOCA DTS counter-name confirmation
against the pod's DOCA release.

### Family 4 — routing
4.1 AR reroute events is populated via NetQ's `ar_reroutes` counter
on Spectrum-X. 4.2 congested-queue events is a backlog item: the
specific OpenConfig QoS extension path for queue-occupancy watermarks
on SN5600 is vendor-augment territory and must be verified against
the switch NOS release before being committed to the catalogue.

### Family 5 — collective
Both SLIs are populated (5.1 tail latency, 5.2 hang). The tail SLI
depends on the NCCL profiler plugin shipping a per-collective, per-rank
histogram into Prometheus. For 5.2 the carried metadata includes
`comm`, `rank`, `host`, `nic` so the Chapter 6 correlation walk can
map rank → host → NIC → port in one query.

### Family 6 — host-side
6.1 DCGM NVLink/PCIe fabric health is populated from `dcgm-exporter`.
6.2 NIC firmware / link state is tracked in the pod inventory system,
not the Prometheus series — it changes on firmware rollouts only and
does not need 1-Hz sampling. Treat as a weekly audit SLI.

## 3. Known deficiencies
- **INT / P4 flow-telemetry SLIs.** The SN5600 silicon in this pod
  does not implement full INT-MD; WJH-style drop-attribution is
  available but is a separate program (see mod-109 exercise-04).
  Dropped from v1.0.0 catalogue.
- **3.2 NIC-level drops.** Pending DOCA DTS counter-name
  verification. Backlog for v1.1.0.
- **4.2 congested-queue events.** OpenConfig vendor-augment path for
  SN5600 queue watermarks not yet pinned against the NOS release.
  Backlog for v1.1.0.
- `<!-- needs-research: confirm nccl_profiler Prometheus exporter is
  deployed on this pod; the ext-profiler plugin ships the interface
  but the exporter is operator-written. -->`
- `<!-- needs-research: pin UFM/NetQ/DOCA/NCCL versions in the YAML
  against the pod's deployment manifest. -->`

## 4. Pipeline-liveness SLIs ("SLI on the SLI")
Two meta-SLIs cover the pipeline itself:
- `meta.pipeline.scrape_up` — Prometheus `up{}` for every telemetry
  source job. Any `== 0` for ≥ 2 scrapes is critical.
- `meta.pipeline.freshness` — `time() - timestamp(...)` of the last
  sample seen for each catalogue SLI; alerts if freshness exceeds
  five times the configured sample rate. This is the Chapter 7
  "silent telemetry gap" defence.

## 5. Change log
- **v1.0.0 (2026-12-08, ai-network-engineer)** — initial catalogue
  for ai-fabric-pod-01. Covers all six families (14 SLIs + 2 meta).
  Known gaps: 3.2, 4.2, INT-class SLIs.
```

## 3. Validation steps

1. **Lint the YAML.** `yq eval '.slis[].sli.id' sli-catalogue.yaml` must list every SLI exactly once; `yq eval '.slis[].sli | keys' sli-catalogue.yaml | sort -u` must show the same key set for every entry. Any missing required key (`id`, `version`, `definition`, `measurement_source`, `prometheus_series`, `labels`, `rate_s`, `aggregation`, `bands`, `false_positives`, `correlation_peers`) is a fail.
2. **Verify family coverage.** Grep `sli-catalogue.yaml` for each Family-N required SLI id. All must appear.
3. **Verify every `measurement_source.path` is concrete.** No placeholder like `TBD` or `the counter` in the committed YAML. Any `needs-research` marker must survive into both YAML and Markdown so it blocks auto-merge.
4. **Resolve a representative counter path on the target substrate.** For at least one Ethernet SLI and one IB SLI, run (or script) the vendor command that returns the counter — e.g. `ethtool -S <iface> | grep prio3_pause_duration_ns`, `ibdiagnet --pc <counter>`. The fact that the counter exists on the pod is the catalogue's load-bearing claim.
5. **Dry-run a correlation walk from the YAML.** Pick one SLI (e.g. `fabric.lossless.pfc_pause_duration_ns_per_minute`), follow its `correlation_peers` chain through the YAML. The walk must reach at least one Family 1 SLI and one Family 5 SLI within three hops.
6. **Confirm handoff compatibility.** Hand the YAML to an SRE peer (or simulate the review): can they draft an OpenSLO spec from a single entry without needing to ask what `prometheus_series`, `labels`, or `bands` mean?

## 4. Rubric or review checklist

Grade against Chapter 7's seam:

| Dimension | Weight | Pass bar |
|---|---|---|
| Family coverage (all six) | 20% | Each required SLI id present, with concrete counter path |
| Per-SLI completeness | 20% | Every entry carries every required key; no TBD values |
| Threshold rationale | 15% | Markdown gives a one-sentence rationale per threshold band, anchored to a primary source (IEEE 802.3, IBTA, mod-107 Chapter 2) |
| Known-deficiency honesty | 10% | Explicit list of SLIs the pod cannot support; `needs-research` used instead of invented values |
| Pipeline-liveness | 10% | `meta.pipeline.*` entries present; freshness threshold is a multiple of the SLI's own `rate_s` |
| Correlation peers useful | 10% | Peers reach from Family 5 symptom to Family 1 cause in ≤ 3 hops |
| Change log | 5% | `v1.0.0` entry with author, date, scope statement |
| YAML as source of truth | 5% | Markdown describes but does not contradict the YAML |
| Length discipline | 5% | Markdown 1,500–3,000 words, YAML covers 10–15 SLIs |

An entry that fails on *any* of {family coverage, per-SLI completeness, known-deficiency honesty, pipeline-liveness} cannot pass regardless of the other scores.

## 5. Common mistakes

- **Copying Chapter 2 thresholds without noting the SLI is for a specific pod.** The thresholds are *a correct starting point*, not pod-neutral truth. The Markdown must call out any adjustment or explicitly state "Chapter 2 defaults apply because this pod matches the reference substrate."
- **Naming the counter only by English description.** `"CRC counter"` is not a measurement source; `openconfig:/interfaces/interface/ethernet/state/counters/in-crc-errors` is. Peer reviewers look for the resolvable path first.
- **Omitting the priority label on lossless SLIs.** PFC pause and ECN marks are per-port *per-priority*; a per-port-only series makes the SLI unusable when the pod runs multiple TCs. Storage TC1 vs compute TC3 traffic must be separable.
- **Inventing `np_cnp_sent` support on the switch side.** CNP generation is a NIC-side counter; the switch does not emit CNPs. If the catalogue sources `np_cnp_sent` from `switch`, the solution is wrong.
- **Missing `meta.pipeline.*`.** The Chapter 7 "SLI on the SLI" is required. Without it, a dead pipeline looks like a healthy fabric, which is Chapter 7 failure mode #2.
- **Fabricating a value instead of using `needs-research`.** If a UFM version or counter path is unverified, the correct move is a marker, not a guess. The marker blocks auto-merge; the guess ships silent fiction.
- **Thresholds expressed in prose, not comparable values.** `"PFC pause is high"` is not a threshold. `"> 1e7 ns per 1-minute window"` is.
- **No correlation peers.** A catalogue without peers forces every incident to be a blank-page exercise — the dashboard in Chapter 6 cannot be built.

## 6. References

- Module material — `lessons/mod-109-fabric-observability-and-telemetry/02-the-ai-fabric-sli-catalogue.md` (families and reference thresholds), `.../07-boundary-with-ai-infra-sre.md` (handoff-document template).
- IBTA, *InfiniBand Architecture Specification, Volume 1, Release 1.5*, Chapter 16 "Performance Management" — <https://www.infinibandta.org/ibta-specifications-download/>.
- IEEE 802.3-2022 Clause 30 (Ethernet management counters) — <https://standards.ieee.org/standard/802_3-2022.html>.
- IEEE 802.1Q-2022 (DCB / PFC priority-pause and ETS counters) — <https://standards.ieee.org/standard/802_1Q-2022.html>.
- NVIDIA, *UFM Enterprise Performance Counters* — <https://docs.nvidia.com/networking/display/ufmenterpriseumlatest/>.
- NVIDIA DCGM Field IDs — <https://docs.nvidia.com/datacenter/dcgm/latest/dcgm-api/dcgm-api-field-ids.html>.
- NCCL profiler plugin README — <http://web.archive.org/web/20251221195340/http://web.archive.org/web/20251221195340/https://github.com/NVIDIA/nccl/tree/master/ext-profiler>.
- OpenConfig interface and QoS models — <https://github.com/openconfig/public>.
- OpenSLO specification — <https://github.com/OpenSLO/OpenSLO>.
- Google SRE Workbook, Chapter 2 "Implementing SLOs" — <https://sre.google/workbook/implementing-slos/>.
