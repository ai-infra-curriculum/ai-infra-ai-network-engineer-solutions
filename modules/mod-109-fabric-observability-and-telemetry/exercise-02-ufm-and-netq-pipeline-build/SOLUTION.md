# exercise-02 — UFM and NetQ Pipeline Build — Reference Solution

Reference implementation for the [exercise-02 brief](../../../lessons/mod-109-fabric-observability-and-telemetry/exercises/exercise-02-ufm-and-netq-pipeline-build.md). Target end state: a reproducible pipeline that fans in from UFM Telemetry (IB storage side) and NetQ (Spectrum-X compute side) into a single Prometheus with the common-label schema, with two SLIs (CRC rate IB-side, PFC pause Ethernet-side) visible end-to-end in a Grafana panel.

## 1. Solution overview

The exercise is implementation, not design — the deliverable is working config plus a counter-to-panel walk, not a rationale document. Three substrates are acceptable:

- **Real pod** — UFM Enterprise + NetQ server actually deployed. Preferred.
- **Lab substitute** — UFM Simulator image + NetQ demo from the NVIDIA developer portal.
- **Minimal substitute** — `ib-utils`-based counter emitter + NetQ mock producing the Protobuf envelope on a known gRPC endpoint.

The pipeline shape does not change across substrates; only the targets differ. The reference solution below is written for the minimal substrate because it is reproducible on a laptop and because the real-pod version is a straight substitution of host names and credentials.

Two SLIs walked:

- **SLI A** (IB side) — `fabric.link.crc_error_rate_per_1e9` on a representative storage-leaf port, sourced from UFM Telemetry's `PortCounters.port_rcv_errors` and `PortCounters.port_rcv_packets`.
- **SLI B** (Ethernet side) — `fabric.lossless.pfc_pause_duration_ns_per_minute` at priority 3 on a representative compute-leaf port, sourced from NetQ's `prio3_pause_duration_ns` counter (or the version-correct equivalent).

Target directory layout — place in the `exercise-02/` tree expected by the brief:

```
exercise-02/
├── ufm-telemetry.yaml
├── netq-remote-write.yaml
├── prometheus.yaml
├── grafana-dashboard.json
├── walk.md
└── README.md
```

## 2. Worked answer or implementation

### 2.1 `ufm-telemetry.yaml` — UFM Telemetry collector config

UFM Telemetry (the `telemetry` service bundled with UFM Enterprise) emits counters as a Prometheus-format endpoint when `prometheus_exporter` is enabled. The relevant counters — `port_rcv_errors`, `port_rcv_packets`, `symbol_error_counter`, and friends — are the IBTA performance counters documented in IBTA Vol. 1 Chapter 16.

```yaml
# UFM Telemetry configuration (storage-side IB SM host)
#
# Scope: compute-storage leaves; emits IBTA PortCounters as a
# Prometheus-format endpoint on :9001.
#
# Official docs: https://docs.nvidia.com/networking/display/ufmenterpriseumlatest/
# Counter definitions: IBTA Vol. 1 Rel. 1.5 Chapter 16 "Performance Management".

telemetry:
  sampling:
    interval_seconds: 1            # catalogue rate_s for CRC is 1 s
  prometheus_exporter:
    enabled: true
    listen: "0.0.0.0:9001"
    path: "/metrics"
    namespace: "ufm"              # series prefix, e.g. ufm_port_rcv_errors
  counters:
    # Minimum set for SLI A and the Family 1 neighbours
    - port_rcv_errors
    - port_rcv_packets
    - port_xmit_packets
    - symbol_error_counter
    - link_downed
    - port_rcv_discards
    - port_xmit_discards
  include_ports:
    switch_roles: [storage-leaf, storage-spine]
  labels_emitted:
    - switch        # IB switch GUID resolved to the pod inventory name
    - port          # LID-port pair; relabel to the pod's port id
    - port_num      # raw LID port (kept for debug, dropped at scrape)
```

A `docker-compose.yml` snippet for the lab substitute (UFM Simulator variant):

```yaml
version: "3.9"
services:
  ufm-sim:
    image: nvcr.io/nvidia/ufm-simulator:latest   # <!-- needs-research: pin exact tag you used -->
    container_name: ufm-sim
    environment:
      - UFM_SIM_SWITCHES=storage-leaf-01,storage-leaf-02,storage-spine-01
      - UFM_SIM_COUNTERS_FILE=/opt/ufm/counters.yaml
    volumes:
      - ./ufm-telemetry.yaml:/opt/ufm/telemetry.yaml:ro
    ports:
      - "9001:9001"
```

### 2.2 `netq-remote-write.yaml` — NetQ to Prometheus bridge

NetQ emits a Protobuf stream from each agent to the NetQ server. The production path is `netq-server` → Prometheus remote-write. If the installed NetQ build does not include a native remote-write (versions vary), a thin bridge (Python `netq-to-prom` or similar) converts the Protobuf stream to a Prometheus-scrape endpoint. Both paths produce the same series.

Counter name caveat: Cumulus/SONiC and NetQ have shipped `prio3_pause_duration`, `prio3_pause_duration_ns`, and `prio3_pause_duration_nsec` in different releases. Pin the exact release and the exact counter name.

```yaml
# NetQ server → Prometheus bridge configuration (compute-fabric side)
#
# Scope: compute leaves and spines (Spectrum-X SN5600 running Cumulus).
# Emits Spectrum/Cumulus counters as a Prometheus endpoint on :9002.

netq:
  server_endpoint: "netq-server.pod-01.local:31980"    # gRPC listener
  auth:
    mode: mtls
    client_cert: /etc/netq/client.crt
    client_key: /etc/netq/client.key
    ca: /etc/netq/ca.crt
  stream:
    sample_interval_seconds: 1       # catalogue rate_s for PFC is 1 s
    counters:
      # Minimum set for SLI B
      - prio3_pause_duration_ns      # <!-- needs-research: confirm this spelling on your NetQ version -->
      - prio3_tx_packets
      - prio3_rx_packets
      - tx_ecn_marked_prio3
      # Family 3 + 4 neighbours (kept for correlation panels)
      - rx_prio3_discards
      - tx_prio3_discards
      - ar_reroutes

prometheus_bridge:
  listen: "0.0.0.0:9002"
  path: "/metrics"
  series_namespace: "netq"           # yields netq_prio3_pause_duration_ns, etc.
  labels_emitted:
    - switch        # from NetQ "hostname" field
    - port          # from NetQ "ifname" field; already in Cumulus port id form
    - priority      # from NetQ "prio" field
```

### 2.3 `prometheus.yaml` — scrape and relabel

`metric_relabel_configs` enforces the common-label schema from Chapter 4 of the module: `pod`, `rail`, `switch`, `switch_role`, `port`, `priority`. The pod and rail mappings are injected via `relabel_configs` (at scrape-target discovery time) because they are static per target. The per-priority label falls out of the series label on the Ethernet side; the priority is implicit `0` on IB counters that do not carry a VL label.

```yaml
global:
  scrape_interval: 10s
  scrape_timeout: 5s
  external_labels:
    pod: ai-fabric-pod-01

scrape_configs:
  # ────────────────────────── UFM Telemetry (IB storage side)
  - job_name: ufm-telemetry
    scrape_interval: 10s
    static_configs:
      - targets: ["ufm-sim:9001"]       # or the real UFM host
        labels:
          source_system: ufm
          rail: storage                 # storage overlay rail label
    relabel_configs:
      # Static target → common labels
      - target_label: switch_role
        replacement: storage-leaf
    metric_relabel_configs:
      # ufm_port_rcv_errors{switch=..., port_num=...}
      #   → fabric_port_rcv_errors_total{pod,rail,switch,switch_role,port}
      - source_labels: [__name__]
        regex: ufm_(.*)
        target_label: __name__
        replacement: fabric_${1}_total
      - source_labels: [port_num]
        target_label: port
        regex: (.+)
        replacement: ib-port-${1}
      - regex: port_num
        action: labeldrop

  # ────────────────────────── NetQ bridge (compute Ethernet side)
  - job_name: netq-remote-write-receiver
    scrape_interval: 10s
    static_configs:
      - targets: ["netq-bridge:9002"]
        labels:
          source_system: netq
          rail: "3"                      # representative rail for the demo
    relabel_configs:
      - target_label: switch_role
        replacement: compute-leaf
    metric_relabel_configs:
      - source_labels: [__name__]
        regex: netq_(.*)
        target_label: __name__
        replacement: fabric_${1}_total
      - source_labels: [prio]
        target_label: priority
      - regex: prio
        action: labeldrop
      # Drop vendor-ephemeral labels that explode cardinality
      - regex: (hostname|ifname_raw)
        action: labeldrop
```

Resulting Prometheus series (for the two SLIs):

- IB side: `fabric_port_rcv_errors_total{pod,rail,switch,switch_role,port}`, `fabric_port_rcv_packets_total{...}`.
- Ethernet side: `fabric_prio3_pause_duration_ns_total{pod,rail,switch,switch_role,port,priority}` (or whichever counter name the pinned NetQ release emits).

### 2.4 `grafana-dashboard.json` — two-panel dashboard

Minimal dashboard: two panels, shared time cursor, threshold bands overlaid from the catalogue.

```json
{
  "title": "mod-109 ex-02 — UFM + NetQ SLI walk",
  "uid": "mod109-ex02",
  "schemaVersion": 38,
  "time": { "from": "now-1h", "to": "now" },
  "panels": [
    {
      "type": "timeseries",
      "title": "SLI A — CRC error rate (per 1e9 frames)",
      "gridPos": { "h": 9, "w": 12, "x": 0, "y": 0 },
      "targets": [
        {
          "expr": "1e9 * rate(fabric_port_rcv_errors_total{pod=\"ai-fabric-pod-01\", switch_role=\"storage-leaf\"}[1m]) / rate(fabric_port_rcv_packets_total{pod=\"ai-fabric-pod-01\", switch_role=\"storage-leaf\"}[1m])",
          "legendFormat": "{{switch}}/{{port}}"
        }
      ],
      "fieldConfig": {
        "defaults": {
          "unit": "none",
          "thresholds": {
            "mode": "absolute",
            "steps": [
              { "color": "green", "value": null },
              { "color": "yellow", "value": 1 },
              { "color": "red", "value": 10 }
            ]
          }
        }
      }
    },
    {
      "type": "timeseries",
      "title": "SLI B — PFC pause duration (ms per minute, priority 3)",
      "gridPos": { "h": 9, "w": 12, "x": 12, "y": 0 },
      "targets": [
        {
          "expr": "rate(fabric_prio3_pause_duration_ns_total{pod=\"ai-fabric-pod-01\", switch_role=\"compute-leaf\", priority=\"3\"}[1m]) * 60 / 1e6",
          "legendFormat": "{{switch}}/{{port}}"
        }
      ],
      "fieldConfig": {
        "defaults": {
          "unit": "ms",
          "thresholds": {
            "mode": "absolute",
            "steps": [
              { "color": "green", "value": null },
              { "color": "yellow", "value": 1 },
              { "color": "red", "value": 10 }
            ]
          }
        }
      }
    }
  ]
}
```

### 2.5 `walk.md` — counter-to-panel walk (abridged; full version is 300–500 words per SLI)

```markdown
## SLI A — fabric.link.crc_error_rate_per_1e9 (IB storage-leaf port)

1. Device counter. UFM exposes `PortCounters.port_rcv_errors` and
   `PortCounters.port_rcv_packets` per port per VL (see IBTA
   Vol. 1 Rel. 1.5 Chapter 16 "Performance Management"). Verify
   the counter is actually incrementing on the target port with
   `ibdiagnet --pc` or the UFM counter browser.

2. Transport. UFM Telemetry's `prometheus_exporter` serves the
   counter as `ufm_port_rcv_errors` / `ufm_port_rcv_packets` on
   port 9001. Sampling interval is 1 s (configured in
   `ufm-telemetry.yaml`); Prometheus scrapes at 10 s.

3. Prometheus series. After the `metric_relabel_configs` rewrite:
   `fabric_port_rcv_errors_total{pod,rail,switch,switch_role,port}`.

4. Labels. `pod` from `external_labels`; `rail="storage"` and
   `switch_role="storage-leaf"` from the target `relabel_configs`;
   `switch` and `port` carried through from UFM. `priority` is not
   set on IB-side CRC series.

5. PromQL (catalogue-defined SLI, per 10^9 frames):
   `1e9 * rate(fabric_port_rcv_errors_total{...}[1m])
          / rate(fabric_port_rcv_packets_total{...}[1m])`

6. Grafana panel. Dashboard uid `mod109-ex02`, panel "SLI A — CRC".
   Threshold bands at 1 (warning) and 10 (critical) matching the
   Chapter 2 catalogue.

## SLI B — fabric.lossless.pfc_pause_duration_ns_per_minute (compute leaf, prio 3)

1. Device counter. On Cumulus/Spectrum-X the counter is
   `prio3_pause_duration_ns` (verify version: it has shipped as
   `prio3_pause_duration`, `..._ns`, and `..._nsec` across
   releases; check with `ethtool -S swpN | grep pause`).
   Definition is per IEEE 802.1Qbb — pause time in 512-bit-time
   quanta accumulated per priority per port.

2. Transport. NetQ agent on each leaf pushes the counter as
   Protobuf over gRPC to the NetQ server. The NetQ→Prometheus
   bridge exposes the stream as `netq_prio3_pause_duration_ns` on
   port 9002. Sampling interval 1 s.

3. Prometheus series. After rewrite:
   `fabric_prio3_pause_duration_ns_total
       {pod,rail,switch,switch_role,port,priority}`.
   Note the `priority` label is `"3"` here.

4. Labels. Same `pod` external label. `rail="3"` and
   `switch_role="compute-leaf"` from `relabel_configs`.
   `priority` is relabelled from NetQ's `prio` field.

5. PromQL (ms per minute, matching the catalogue unit):
   `rate(fabric_prio3_pause_duration_ns_total{priority="3"}[1m])
      * 60 / 1e6`

6. Grafana panel. Dashboard uid `mod109-ex02`, panel "SLI B — PFC".
   Thresholds at 1 ms and 10 ms matching the catalogue.

## Pipeline-liveness

Three alerts cover the pipeline itself (Chapter 7 "SLI on the SLI"):

- `up{job="ufm-telemetry"} == 0` for 2 scrapes → critical.
- `up{job="netq-remote-write-receiver"} == 0` for 2 scrapes → critical.
- `time() - timestamp(fabric_port_rcv_errors_total{...}) > 60s`
  or the matching NetQ series → freshness breach.

Plus a TSDB growth tracker (`prometheus_tsdb_head_series`) to
catch cardinality blow-ups introduced by future relabel changes.

## Issues and fixes encountered

- **Lost `rail` label on NetQ series.** First `prometheus.yaml`
  put the rail mapping in `metric_relabel_configs`; the relabel
  action was too late (series had already been ingested without
  the label on a prior scrape). Moved to `relabel_configs` and
  restarted Prometheus.
- **NetQ counter spelling.** On the lab build the counter emitted
  as `prio3_pause_duration_nsec`, not `_ns`. Added a rename rule
  to the bridge until the pod runs a release where the newer
  spelling is canonical.
- **UFM sampling at 1 s caused SM-host CPU load** on the simulator
  substrate; on real UFM this is documented as safe at 1 s on
  supported hardware per the NVIDIA UFM Telemetry docs, but the
  simulator is slower. Kept 1 s (matches catalogue) with a note.
- **Prometheus cardinality warning** after enabling per-port
  storage-leaf series on 128 leaves. `prometheus_tsdb_head_series`
  grew by ~45k. Within budget; no action taken, logged for the
  cardinality-audit stretch.
```

### 2.6 `README.md` — reproduction

```markdown
# exercise-02 — reproduction

Substrate used: minimal (mock UFM + mock NetQ + Prometheus + Grafana
docker-compose). Versions pinned in `docker-compose.yml`.

Reproduce:
1. `docker compose up -d`
2. Wait 60 s for Prometheus to warm up.
3. Open Grafana at http://localhost:3000, import
   `grafana-dashboard.json`. Both panels should populate within
   30 s.
4. Validate the pipeline-liveness alerts fire by stopping the
   NetQ bridge container (`docker compose stop netq-bridge`);
   the freshness alert should fire within ~90 s.
```

## 3. Validation steps

1. **Counter sanity on the device side.** Before touching any downstream config, confirm the counter exists on the live target with the vendor tool: `ibdiagnet --pc` or UFM's counter browser for the IB side; `ethtool -S <iface> | grep pause` for the Ethernet side. If the counter is zero and non-incrementing with workload applied, the pipeline will look like it is broken even though it is not.
2. **Scrape health.** `curl -s http://ufm-sim:9001/metrics | head`, `curl -s http://netq-bridge:9002/metrics | head`. Both must return Prometheus-format lines without error.
3. **Common-label completeness.** Run `count(fabric_prio3_pause_duration_ns_total{pod="",rail=""}) > 0`. An empty-label result means the relabel did not fire; non-zero means some series has missing labels. Fix before claiming completion.
4. **SLI query returns a value.** `histogram_quantile` is not needed here; the SLIs are gauges derived by `rate()`. Confirm both PromQL queries in `walk.md` return non-null data with `--query.lookback-delta=5m`.
5. **Dashboard panels render.** Open the Grafana URL for `mod109-ex02`; both panels show data within 30 s; threshold bands visible.
6. **Pipeline-liveness alerts fire on induced failure.** Stop the bridge container; the `up{} == 0` alert and the freshness alert must both fire within their configured windows.

## 4. Rubric or review checklist

| Dimension | Weight | Pass bar |
|---|---|---|
| UFM Telemetry config | 15% | 1-second sampling, Prometheus exporter enabled, counter set covers SLI A |
| NetQ remote-write / bridge config | 15% | Emits SLI B source counter; version-correct counter name declared |
| Prometheus relabel | 20% | Common labels present on both sides; `fabric_*` namespace applied; no label leaks |
| Grafana dashboard | 10% | Two panels; catalogue threshold bands overlaid; shared time cursor |
| Counter-to-panel walk | 15% | 300–500 words per SLI; every step named; PromQL included verbatim |
| Pipeline-liveness section | 10% | `up{}` plus freshness; alert names and thresholds explicit |
| Issues & fixes | 5% | At least one issue noted, or an explicit "setup was clean" statement |
| Substrate annotation | 5% | Real / simulator / mock named; versions pinned or marked `needs-research` |
| Reproducibility | 5% | README reproduces the pipeline from committed configs |

Fail bar: missing common-label enforcement, missing pipeline-liveness, or a PromQL query that cannot be copy-pasted into a running Prometheus.

## 5. Common mistakes

- **Scraping NetQ remote-write as if it were a scrape target.** Remote-write is push; scrape is pull. Use a receiver (`remote_write_receiver` on Prometheus 2.33+) or run a Prometheus-format bridge in front. Mixing them produces zero data.
- **Dropping `priority` via a greedy `labeldrop`.** Regex `prio.*` will delete both the vendor `prio` label (correct) and the common-schema `priority` label (wrong). Relabel `prio → priority` first, then drop the raw field.
- **PromQL unit mismatch.** NetQ emits nanoseconds; the catalogue threshold is milliseconds per minute. The PromQL divides by 1e6 and multiplies by 60. Omitting either produces panels that look two or three orders of magnitude off from the catalogue.
- **Confusing `relabel_configs` with `metric_relabel_configs`.** The former runs at scrape-target discovery; the latter per sample. Rail/pod/switch-role mappings belong in `relabel_configs` because they are static per target. Per-sample rewrites of `__name__` and label renames belong in `metric_relabel_configs`.
- **Pinning UFM sampling faster than 1 s.** The NVIDIA UFM Telemetry docs set 1 s as the production floor on supported hardware; faster sampling can load the subnet manager. The catalogue's `rate_s: 1` is the correct value; do not push to 100 ms "for resolution."
- **No counter-name verification.** NetQ and Cumulus release notes have changed `prio3_pause_duration` spelling multiple times. The one source of ground truth is `ethtool -S` on the actual switch at the time of build. Omit this step and the pipeline silently emits zero after a NOS upgrade.
- **Missing pipeline-liveness.** A Chapter 7 failure-mode-2 solution without it is incomplete regardless of the rest of the build.

## 6. References

- Module material — `lessons/mod-109-fabric-observability-and-telemetry/03-platform-native-telemetry-ufm-netq-doca.md` (UFM/NetQ/DTS primers), `.../04-vendor-neutral-streams-gnmi-openconfig-prometheus.md` (common-label schema), `.../02-the-ai-fabric-sli-catalogue.md` (SLI A/B thresholds).
- NVIDIA, *UFM Enterprise Documentation* — <https://docs.nvidia.com/networking/display/ufmenterpriseumlatest/>.
- NVIDIA, *NetQ Documentation* — <https://docs.nvidia.com/networking-ethernet-software/cumulus-netq/>.
- NVIDIA, *DOCA Telemetry Service* — <https://docs.nvidia.com/doca/sdk/nvidia-doca-telemetry-service-guide/>.
- IBTA, *InfiniBand Architecture Specification, Vol. 1, Rel. 1.5*, Chapter 16 "Performance Management" — <https://www.infinibandta.org/ibta-specifications-download/>.
- IEEE 802.1Q-2022 (PFC / 802.1Qbb) — <https://standards.ieee.org/standard/802_1Q-2022.html>.
- Prometheus, *Configuration — relabel_configs / metric_relabel_configs* — <https://prometheus.io/docs/prometheus/latest/configuration/configuration/#relabel_config>.
- Grafana, *Dashboard JSON model* — <https://grafana.com/docs/grafana/latest/dashboards/build-dashboards/view-dashboard-json-model/>.
