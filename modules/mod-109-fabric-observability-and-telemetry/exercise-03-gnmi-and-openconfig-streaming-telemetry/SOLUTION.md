# exercise-03 — gNMI and OpenConfig Streaming Telemetry — Reference Solution

Reference implementation for the [exercise-03 brief](../../../lessons/mod-109-fabric-observability-and-telemetry/exercises/exercise-03-gnmi-and-openconfig-streaming-telemetry.md). Target end state: a vendor-neutral gNMI + OpenConfig + Prometheus path that lands the Ethernet-side SLIs in the same common-label schema as the UFM/NetQ path in exercise-02, with TLS trust in place and cardinality within budget.

## 1. Solution overview

The exercise is the *open* half of the pipeline. It complements the platform-native UFM/NetQ path by providing vendor-neutral coverage across heterogeneous switch vendors (Cumulus, SONiC, Arista, Cisco, Juniper). The two deliverables that matter are:

- A production-ready `gnmic.yaml` that any vendor's switch plugs into with target substitution. OpenConfig paths are the stable surface; vendor-augment paths are called out as such.
- A Prometheus wiring plus `validation.md` that proves the same catalogue SLIs land as `fabric_*` series with the common labels (`pod`, `rail`, `switch`, `switch_role`, `port`, `priority`).

Substrates:

- **Real switch** — Arista EOS 4.27+ / Cisco NX-OS 9.3+ / Juniper Junos 19.1+ / Cumulus 5.x / SONiC with gNMI gateway. Preferred.
- **Lab substitute** — `openconfig/gnmi-target` Docker image for pure vendor-neutral validation.
- **Alternative lab substitute** — `arista/ceos-lab` with gNMI enabled; closer to a production switch shape.

The reference below is written against the `openconfig/gnmi-target` image because it is the most portable baseline; a second target is declared as a placeholder to prove the vendor-neutrality claim in configuration shape.

The three catalogue SLIs walked:

- **SLI 1.1 — link flap count** from OpenConfig `/interfaces/interface/state/counters/last-change` deltas and `oper-status` transitions.
- **SLI 1.3 — CRC error rate per 10⁹ frames** from `/interfaces/interface/ethernet/state/counters/in-crc-errors`.
- **SLI 2.1 — PFC pause duration per class** from a documented vendor-augment path (reference solution uses the Arista augment; Cumulus/SONiC equivalent noted).

## 2. Worked answer or implementation

### 2.1 `gnmic.yaml` — the gNMI client config

`gnmic` is the OpenConfig project's gNMI client (<https://gnmic.openconfig.net>). Subscription modes follow the gNMI specification (gNMI v0.10.0+): `sample` for counters, `on-change` for state fields. `sample-interval` is a `time.Duration` string.

Pin OpenConfig model release: the solution references `openconfig/public` tag `v4.0.0` (or a later immutable tag; declare the pinned tag in the `README`).

```yaml
# gnmic.yaml — vendor-neutral gNMI subscription to Ethernet fabric
# OpenConfig model pin: openconfig/public release v4.0.0  # <!-- needs-research: confirm tag against pinned release date -->
# Project docs: https://gnmic.openconfig.net/
# gNMI spec:    https://github.com/openconfig/reference/blob/master/rpc/gnmi/gnmi-specification.md

username: "telemetry-reader"
password: "${GNMIC_PASSWORD}"      # or omit with mTLS

# TLS trust — committed config uses full verification
tls:
  ca-file: /etc/gnmic/ca.crt
  cert-file: /etc/gnmic/gnmic-client.crt
  key-file:  /etc/gnmic/gnmic-client.key
  skip-verify: false

targets:
  lab-leaf-01:                      # the lab switch (ceos-lab or real switch)
    address: "lab-leaf-01:6030"    # Arista gNMI default; adjust per vendor
    insecure: false
    tls:
      ca-file: /etc/gnmic/ca.crt
    subscriptions:
      - fabric-counters
      - fabric-state
      - fabric-qos
  lab-leaf-02:                      # second vendor placeholder
    address: "lab-leaf-02:50051"   # OpenConfig gnmi-target default
    insecure: false
    tls:
      ca-file: /etc/gnmic/ca.crt
    subscriptions:
      - fabric-counters
      - fabric-state
      - fabric-qos

subscriptions:
  fabric-counters:
    mode: stream
    stream-mode: sample
    sample-interval: 1s            # hot counters (CRC, discards, pause)
    encoding: json_ietf
    paths:
      - /interfaces/interface/state/counters/in-discards
      - /interfaces/interface/state/counters/out-discards
      - /interfaces/interface/state/counters/in-errors
      - /interfaces/interface/ethernet/state/counters/in-crc-errors

  fabric-state:
    mode: stream
    stream-mode: on_change
    heartbeat-interval: 60s        # keep flap SLI from going stale
    encoding: json_ietf
    paths:
      - /interfaces/interface/state/oper-status
      - /interfaces/interface/state/last-change
      - /components/component[type=TRANSCEIVER]/state/temperature/instant

  fabric-qos:
    mode: stream
    stream-mode: sample
    sample-interval: 1s
    encoding: json_ietf
    paths:
      - /qos/interfaces/interface/output/queues/queue/state/transmit-pkts
      - /qos/interfaces/interface/output/queues/queue/state/dropped-pkts
      # One vendor-augment path for PFC pause duration.
      # Reference solution uses the Arista augment path; document it:
      #   https://www.arista.com/en/support/product-documentation
      # Cumulus/SONiC augment names differ — pick one and note which.
      - /qos/interfaces/interface/output/pfc/pfc-class[priority=3]/state/pause-duration-ns   # <!-- needs-research: confirm exact augment name on your target -->

outputs:
  fabric-prom:
    type: prometheus
    listen: ":9804"
    path: /metrics
    strings-as-labels: true
    export-timestamps: true
    # Common-label additions can be done here OR in Prometheus relabel.
    # Reference solution does rewrites in Prometheus to keep gnmic.yaml
    # vendor-neutral and portable.

api-server:
  address: ":7890"
  insecure: false
  tls:
    ca-file: /etc/gnmic/ca.crt
    cert-file: /etc/gnmic/gnmic-api.crt
    key-file:  /etc/gnmic/gnmic-api.key

log: true
```

Counter path count — enumerated against the brief's "at least 10" requirement:

1. `/interfaces/interface/state/counters/in-discards`
2. `/interfaces/interface/state/counters/out-discards`
3. `/interfaces/interface/state/counters/in-errors`
4. `/interfaces/interface/ethernet/state/counters/in-crc-errors`
5. `/interfaces/interface/state/oper-status`
6. `/interfaces/interface/state/last-change`
7. `/components/component[type=TRANSCEIVER]/state/temperature/instant`
8. `/qos/interfaces/interface/output/queues/queue/state/transmit-pkts`
9. `/qos/interfaces/interface/output/queues/queue/state/dropped-pkts`
10. `/qos/interfaces/interface/output/pfc/pfc-class/.../pause-duration-ns` (vendor augment)

### 2.2 `prometheus-gnmic.yaml` — scrape and relabel

The `gnmic` Prometheus output emits series named like `gnmic_interfaces_interface_state_counters_in_crc_errors` with labels including `source` (target name), `target`, and `path`. Prometheus relabel reshapes these to the common schema.

```yaml
scrape_configs:
  - job_name: gnmic
    scrape_interval: 10s
    honor_labels: false            # we own the label namespace
    static_configs:
      - targets: ["gnmic:9804"]
        labels:
          pod: ai-fabric-pod-01
          rail: "3"               # map per switch via file_sd for real deployments

    metric_relabel_configs:
      # Rename to fabric_* namespace for join with UFM/NetQ side.
      # Keep counter semantics; rewrite the long gnmic-encoded name.
      - source_labels: [__name__]
        regex: gnmic_interfaces_interface_state_counters_in_errors
        target_label: __name__
        replacement: fabric_in_errors_total
      - source_labels: [__name__]
        regex: gnmic_interfaces_interface_ethernet_state_counters_in_crc_errors
        target_label: __name__
        replacement: fabric_in_crc_errors_total
      - source_labels: [__name__]
        regex: gnmic_interfaces_interface_state_counters_in_discards
        target_label: __name__
        replacement: fabric_in_discards_total
      - source_labels: [__name__]
        regex: gnmic_interfaces_interface_state_counters_out_discards
        target_label: __name__
        replacement: fabric_out_discards_total
      - source_labels: [__name__]
        regex: gnmic_interfaces_interface_state_oper_status
        target_label: __name__
        replacement: fabric_oper_status
      - source_labels: [__name__]
        regex: gnmic_interfaces_interface_state_last_change
        target_label: __name__
        replacement: fabric_last_change_timestamp
      - source_labels: [__name__]
        regex: gnmic_qos_interfaces_interface_output_pfc_pfc_class_state_pause_duration_ns
        target_label: __name__
        replacement: fabric_pfc_pause_duration_ns_total

      # Common-label schema
      - source_labels: [source]
        target_label: switch
      - source_labels: [interface_name]
        target_label: port
      - source_labels: [priority]       # emitted by gnmic for keyed PFC class paths
        regex: (.+)
        target_label: priority
        replacement: ${1}

      # switch_role is a static per-target mapping; use file_sd for scale
      - source_labels: [switch]
        regex: "^leaf-.*"
        target_label: switch_role
        replacement: compute-leaf
      - source_labels: [switch]
        regex: "^spine-.*"
        target_label: switch_role
        replacement: compute-spine

      # Drop gnmic-internal labels that explode cardinality
      - regex: (source|target|path|subscription_name)
        action: labeldrop
```

### 2.3 `validation.md` — SLI validation, TLS hygiene, cardinality

Expanded skeleton:

```markdown
# exercise-03 — validation

## Counter inventory

| # | OpenConfig path | OpenConfig model file | Augment status |
|---|---|---|---|
| 1 | /interfaces/interface/state/counters/in-discards | release/models/interfaces/openconfig-interfaces.yang | standard |
| 2 | /interfaces/interface/state/counters/out-discards | same | standard |
| 3 | /interfaces/interface/state/counters/in-errors | same | standard |
| 4 | /interfaces/interface/ethernet/state/counters/in-crc-errors | release/models/interfaces/openconfig-if-ethernet.yang | standard |
| 5 | /interfaces/interface/state/oper-status | openconfig-interfaces.yang | standard |
| 6 | /interfaces/interface/state/last-change | same | standard |
| 7 | /components/component[type=TRANSCEIVER]/state/temperature/instant | release/models/platform/openconfig-platform.yang | standard |
| 8 | /qos/interfaces/interface/output/queues/queue/state/transmit-pkts | release/models/qos/openconfig-qos-interfaces.yang | standard; vendor coverage varies |
| 9 | /qos/interfaces/interface/output/queues/queue/state/dropped-pkts | same | standard; vendor coverage varies |
| 10 | /qos/interfaces/interface/output/pfc/pfc-class[priority=3]/state/pause-duration-ns | vendor augment | AUGMENT (document the vendor) |

OpenConfig model source: https://github.com/openconfig/public
Pin: tag <release-vX.Y.Z>.  <!-- needs-research: pin to your release date -->

## Prometheus series mapping

| OpenConfig path | Prometheus series name (after relabel) |
|---|---|
| in-discards | fabric_in_discards_total{pod,rail,switch,switch_role,port} |
| out-discards | fabric_out_discards_total{...} |
| in-errors | fabric_in_errors_total{...} |
| in-crc-errors | fabric_in_crc_errors_total{...} |
| oper-status | fabric_oper_status{...} |
| last-change | fabric_last_change_timestamp{...} |
| transceiver temperature | gnmic_components_component_state_temperature_instant{component,source} |
| queue transmit-pkts | gnmic_qos_interfaces_interface_output_queues_queue_state_transmit_pkts{...,queue_name} |
| queue dropped-pkts | gnmic_qos_interfaces_interface_output_queues_queue_state_dropped_pkts{...,queue_name} |
| pfc pause-duration-ns | fabric_pfc_pause_duration_ns_total{...,priority} |

## Catalogue SLI PromQL (three required)

SLI 1.1 — link flap count (per 5-minute window, per port)

    changes(fabric_last_change_timestamp{pod="ai-fabric-pod-01"}[5m])

Alternative with oper-status transitions (equivalent, uses the on-change stream):

    sum by (switch, port) (
      changes(fabric_oper_status{pod="ai-fabric-pod-01"}[5m])
    )

SLI 1.3 — CRC error rate per 10⁹ frames (per-port, 1-minute rate)

    1e9 *
      rate(fabric_in_crc_errors_total{pod="ai-fabric-pod-01"}[1m]) /
      ( rate(fabric_in_frames_total{pod="ai-fabric-pod-01"}[1m]) )
    # Note: `in-frames` is derived from in-octets / avg frame size or
    # sourced from an additional OpenConfig counter if frame-count is
    # exposed by the target. On ceos-lab/arista the exact path for
    # "frames received" is in-pkts under
    # /interfaces/interface/state/counters/in-pkts.  Add that path if
    # your target supports it.

SLI 2.1 — PFC pause duration per class (ms per minute, priority 3)

    rate(fabric_pfc_pause_duration_ns_total{pod="ai-fabric-pod-01", priority="3"}[1m])
      * 60 / 1e6

## Observed vs configured cadence

Configured: sample-interval 1 s on counters; on_change (with 60 s
heartbeat) on state fields.
Observed: Prometheus `scrape_interval=10s` dominates; the scrape
resolution is 10 s. The 1 s cadence is visible in the gnmic
output ring buffer but Prometheus pulls once every 10 s.
Rationale: the catalogue rate_s=1 target is for the counter
sampling, not the Prometheus retention density; 10 s PromQL
rate() windows are within budget for rate(1m) and rate(5m)
reductions.  <!-- needs-research: confirm that Prometheus' Native
Histograms experimental ingestion is not configured; if it is, the
cadence math changes. -->

## TLS trust model

Model used: single internal CA, one issued certificate per target
switch and one per gnmic client. Client cert distributed to gnmic
via `tls.cert-file`; CA cert distributed to each target and to
gnmic via `tls.ca-file`. Committed config has `skip-verify: false`
on all targets and all outputs. No per-vendor cert pinning.

## Label-leak test

    count by (__name__) ({__name__=~"gnmic_.*"}) > 0
    group_left() count by (__name__) ({__name__=~"gnmic_.*",pod="unknown"}) > 0

Expected: second query returns empty set. Any series with
`pod="unknown"` or `switch="unknown"` means a relabel did not fire
on that scrape target. Investigate before closing the exercise.

## Cardinality estimate

Per target (from `gnmic:9804` with the current subscriptions):
  series_count ≈ counters(7) × ports(64) × priorities(1 default) ≈ 448
  + per-priority PFC (8 priorities) × ports(64)             ≈ 512
  + transceiver temperature × ports(64)                     ≈ 64
  + queue counters (2) × queues(8) × ports(64)              ≈ 1024
  ≈ 2048 series per target

Projection to 128 compute-leaf fabric: ~262k active series from
this one source. Within a 500k/pod budget. If exceeded, first
labels to drop are `queue_name` for queues with zero traffic and
`component` for transceivers on unused ports.
```

### 2.4 `certs/README.md` — TLS trust explanation

```markdown
# TLS trust

Single internal CA at `ca.crt`. One target certificate per switch,
signed by the CA. One client certificate for `gnmic`. No vendor
certificate pinning.

For the reference setup the CA was generated with:

    openssl genrsa -out ca.key 4096
    openssl req -x509 -new -key ca.key -sha256 -days 365 \
        -subj "/CN=mod109-ex03-root" -out ca.crt

Each target cert:

    openssl req -new -key leaf.key -subj "/CN=lab-leaf-01" \
        -out leaf.csr
    openssl x509 -req -in leaf.csr -CA ca.crt -CAkey ca.key \
        -CAcreateserial -out leaf.crt -days 90 -sha256

Private keys are kept in a secrets manager and are NOT committed.
Committed config uses `skip-verify: false`.
```

## 3. Validation steps

1. **Capabilities check against the target.** `gnmic -a <target> capabilities --format json`. The output must list the OpenConfig models being subscribed to. If a model is missing, the subscription silently returns no data on that path; swap or drop before going live.
2. **`get` before `subscribe`.** For every path in the YAML, run `gnmic -a <target> get --path <path>` and confirm a non-empty response. Prevents silent subscribe-to-nothing.
3. **`up{job="gnmic"} == 1` for one scrape window.** The scrape target must be reachable with TLS verification enabled.
4. **Label-leak test.** The PromQL in `validation.md` returns an empty set.
5. **SLI queries return a value.** Each of the three catalogue PromQLs returns a non-null point across all configured targets.
6. **Flap detection round-trip.** Shut and re-enable a port (`config t / interface swp1 / no shutdown` on Cumulus, equivalent on other vendors). The `oper-status` stream must emit two on-change events within 60 s and `changes(fabric_oper_status[5m])` must register the flap.
7. **TLS failure mode.** Corrupt a target cert temporarily; `up{job="gnmic"}` must go 0 and recovery must require correct trust material (not `--skip-verify`).
8. **Cardinality snapshot.** `prometheus_tsdb_head_series` before and after enabling the gnmic job; delta matches the estimate in `validation.md` within 20%.

## 4. Rubric or review checklist

| Dimension | Weight | Pass bar |
|---|---|---|
| `gnmic.yaml` subscribe set | 20% | ≥ 10 paths; correct `sample` vs `on_change` modes; `heartbeat-interval` on on_change |
| TLS discipline | 15% | `skip-verify: false` in committed config; CA + client + target cert chain explained |
| Prometheus relabel | 20% | Series renamed to `fabric_*`; common-label schema enforced; `source`/`target`/`path` dropped |
| Three catalogue SLI PromQLs | 15% | SLI 1.1, 1.3, 2.1 each have a working query; units match catalogue |
| Observed vs configured cadence | 5% | Difference explained (scrape interval vs sample interval) |
| Label-leak test | 5% | Query run; result documented |
| Cardinality estimate | 10% | Per-target count; 128-leaf projection; deferred-drop plan if over budget |
| Reproducibility | 5% | README names the substrate, model release tag, gnmic version |
| Vendor-augment honesty | 5% | At least one augment path declared as such; vendor documented |

Fail bar: `--skip-verify` in the committed config, or a PromQL that cannot be copy-pasted into Prometheus against the running pipeline.

## 5. Common mistakes

- **`insecure: true` or `skip-verify: true` left in the committed config.** Fine during setup; unacceptable in the final artifact. The brief is explicit.
- **Subscribing to paths the target doesn't implement.** OpenConfig is a model, not an implementation guarantee. `gnmic capabilities` tells you what the target actually speaks; subscribing to an unimplemented path logs a warning but produces no series, and the SLI quietly returns no data.
- **No `heartbeat-interval` on `on_change` subscriptions.** A port in a stable state produces no updates and the flap SLI's downstream queries (e.g. `changes()` over 5 m) return silence that looks the same as "no flaps." The 60 s heartbeat forces a visible floor.
- **Mixing OpenConfig standard paths with vendor-augment paths without labeling them.** The augment paths are the first thing that breaks on a NOS upgrade. Every augment path must be called out with its source vendor module name.
- **Relabel on `source`/`target` without dropping them.** Leaving both `source` and `switch` labels on every sample doubles the label cardinality and breaks label-agnostic joins with the UFM/NetQ side.
- **Subscribing at 1 s but telling the reader the resolution is 1 s.** It isn't, unless Prometheus is scraping at 1 s — which is usually unwise. The resolution in Prometheus is `max(scrape_interval, sample_interval)`.
- **Underestimating PFC-class cardinality.** Priorities are a label; 8 priorities × 64 ports × 128 leaves is 65k series from this one path. Budget accordingly.
- **No reproduction README.** The brief requires reproduction; without it, a reviewer cannot verify the deliverable.

## 6. References

- Module material — `lessons/mod-109-fabric-observability-and-telemetry/04-vendor-neutral-streams-gnmi-openconfig-prometheus.md` (common-label schema), `.../02-the-ai-fabric-sli-catalogue.md` (SLI 1.1 / 1.3 / 2.1 thresholds).
- OpenConfig public models — <https://github.com/openconfig/public>.
- OpenConfig gNMI specification — <https://github.com/openconfig/reference/blob/master/rpc/gnmi/gnmi-specification.md>.
- gNMIc project — <https://gnmic.openconfig.net/>.
- `openconfig/gnmi-target` reference target — <https://github.com/openconfig/gnmi>.
- IEEE 802.3-2022 Clause 30 (Ethernet management counters) — <https://standards.ieee.org/standard/802_3-2022.html>.
- Prometheus relabel documentation — <https://prometheus.io/docs/prometheus/latest/configuration/configuration/#relabel_config>.
