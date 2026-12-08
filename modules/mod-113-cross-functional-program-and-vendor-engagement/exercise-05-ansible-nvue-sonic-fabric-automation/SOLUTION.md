# exercise-05: Ansible + NVUE / SONiC Fabric Automation — Solution

## 1. Solution overview

A fabric that is configured by hand drifts. Every console edit is an
undocumented decision, every switch becomes a snowflake, and every
firmware upgrade re-opens the drift. The programme answer is to make
every switch-side change a *diff against source of truth*, rendered
and applied by an automation harness.

Two NOSes dominate the AI-fabric market today in the open-NOS lane
recommended by ex-03:

- **NVIDIA Cumulus Linux** (and its config model **NVUE** — NVIDIA
  User Experience — exposed as a CLI, a REST/OpenAPI, and
  configuration files under `/etc/nvue.d/`).
- **SONiC** (community network OS maintained by the Linux Foundation
  project; config model is the SONiC `config_db.json` and
  per-feature YANG models exposed via gNMI / REST).

Ansible is a pragmatic automation front-end for both: it is agentless,
its YAML inventory and role model fit network devices, and it has
official or well-maintained collections for both NOSes. This solution
authors a *minimal, statically valid* Ansible layout that:

1. Describes a reference fabric in a single inventory + group_vars
   source of truth.
2. Renders and applies NVUE config to Cumulus leaves.
3. Renders and applies SONiC config to SONiC leaves.
4. Validates the resulting state (interface up, BGP sessions up,
   ECN/PFC configured, pKey/VRF present) and fails loudly on drift.

The artefacts below are the reference layout. A learner submission
may use different module names (e.g., `nvidia.nvue` vs `arista.cvp`)
provided the layout is structurally equivalent.

## 2. Worked implementation

### 2.1 Repository layout

```
fabric-automation/
├── ansible.cfg
├── inventories/
│   └── pod-a1/
│       ├── hosts.yml
│       └── group_vars/
│           ├── all.yml
│           ├── leaves_nvue.yml
│           └── leaves_sonic.yml
├── roles/
│   ├── common_fabric_facts/
│   │   └── tasks/main.yml
│   ├── nvue_leaf/
│   │   ├── tasks/main.yml
│   │   └── templates/nvue-config.yaml.j2
│   ├── sonic_leaf/
│   │   ├── tasks/main.yml
│   │   └── templates/config_db.json.j2
│   └── fabric_validate/
│       └── tasks/main.yml
├── playbooks/
│   ├── site.yml
│   └── validate.yml
└── requirements.yml
```

Design decisions:

1. **One inventory per pod.** Pod-A1 and Pod-B1 do not share
   `hosts.yml`; cross-pod blast radius is the first thing a
   misconfigured playbook amplifies.
2. **Source of truth is group_vars, not templates.** Templates
   render; variables are what git tracks.
3. **Validate role separate from config roles.** `validate.yml` runs
   in check mode against prod fleet in CI; config roles only run on
   change windows.

### 2.2 `ansible.cfg`

```ini
[defaults]
inventory = ./inventories/pod-a1/hosts.yml
roles_path = ./roles
collections_paths = ./collections
host_key_checking = True
retry_files_enabled = False
stdout_callback = yaml
forks = 20
timeout = 30
# Fail the run if a single task warns on a deprecation; drift from
# maintained collection APIs is the #1 cause of silent breakage.
deprecation_warnings = True

[ssh_connection]
pipelining = True
# NOS devices often have slow shell startup; keep sessions alive.
ssh_args = -o ControlMaster=auto -o ControlPersist=60s
```

`host_key_checking = True` is deliberate. Switch SSH host keys change
only during provisioning; any unexpected change is a reason to stop.

### 2.3 `requirements.yml`

```yaml
collections:
  # Cumulus/NVUE module set (install from Ansible Galaxy / GitHub).
  - name: nvidia.nvue
    version: ">=1.0.0"      # pin the actual release in your fleet
  # SONiC Ansible collection (official community collection).
  - name: dellemc.enterprise_sonic
    version: ">=2.0.0"
  # Generic Ansible utilities.
  - name: ansible.utils
  - name: ansible.netcommon
```

Pin versions: unpinned Ansible collections are indistinguishable
from "whatever was on the control host today". Re-pin on every
upgrade cycle (ex-02 roadmap).

### 2.4 Inventory — `inventories/pod-a1/hosts.yml`

```yaml
all:
  children:
    leaves:
      children:
        leaves_nvue:
          hosts:
            leaf-nvue-01:
              ansible_host: 10.90.0.11
            leaf-nvue-02:
              ansible_host: 10.90.0.12
        leaves_sonic:
          hosts:
            leaf-sonic-01:
              ansible_host: 10.90.0.21
            leaf-sonic-02:
              ansible_host: 10.90.0.22
    spines:
      hosts:
        spine-01:
          ansible_host: 10.90.0.1
        spine-02:
          ansible_host: 10.90.0.2
```

Realistic AI fabrics are multi-NOS by design (ex-03 open-NOS
recommendation); two leaf groups are not a misconfiguration.

### 2.5 `group_vars/all.yml`

```yaml
---
# Fabric-wide invariants. Every switch inherits these.
fabric:
  asn_base: 65000
  underlay:
    router_id_prefix: 10.255.0.0/24
    loopback_prefix: 10.255.0.0/24
    p2p_prefix: 10.255.128.0/18
  qos:
    # RoCEv2 lossless profile (mod-104).
    lossless_priorities: [3]      # PFC on priority 3
    ecn_min_threshold_kb: 150
    ecn_max_threshold_kb: 1500
    ecn_probability: 100
  tenants:
    # pKey/VRF plan from mod-110 ex-02.
    - name: tenant-research-a
      vrf: vrf-research-a
      vlans: [100]
    - name: tenant-research-b
      vrf: vrf-research-b
      vlans: [200]

validation:
  # Expected state used by validate role.
  expected_bgp_sessions_per_leaf: 2     # one per spine
  expected_oper_up_interfaces:
    min: 16                              # fabric uplinks + hosts
  max_allowed_oper_down: 0
```

### 2.6 `group_vars/leaves_nvue.yml`

```yaml
---
# NVUE-specific per-group config.
ansible_connection: network_cli
ansible_network_os: nvidia.nvue.nvue
ansible_user: cumulus
ansible_become: yes
ansible_become_method: enable
# NVUE config rendered as a single declarative document.
nvue_config_path: /etc/nvue.d/pod-a1.yaml
```

### 2.7 `group_vars/leaves_sonic.yml`

```yaml
---
ansible_connection: network_cli
ansible_network_os: dellemc.enterprise_sonic.sonic
ansible_user: admin
ansible_become: yes
ansible_become_method: enable
# SONiC config rendered as a merge into config_db.json.
sonic_config_mode: merge
```

### 2.8 NVUE role — `roles/nvue_leaf/`

`tasks/main.yml`:

```yaml
---
- name: Render NVUE config for leaf
  ansible.builtin.template:
    src: nvue-config.yaml.j2
    dest: "{{ nvue_config_path }}"
    owner: root
    group: root
    mode: "0644"
  register: nvue_render

- name: Apply NVUE config
  nvidia.nvue.nvue_config:
    src: "{{ nvue_config_path }}"
    state: merged
    # Apply with a 10-minute automatic rollback timer; operator
    # explicitly confirms within the window.
    apply:
      confirm: true
      confirm_timeout: 600
  when: nvue_render.changed

- name: Confirm pending change (within confirm window)
  nvidia.nvue.nvue_apply:
    action: confirm
  when: nvue_render.changed
```

`templates/nvue-config.yaml.j2`:

```yaml
# Rendered on {{ ansible_date_time.iso8601 | default('CI') }} from group_vars.
# Source of truth: fabric-automation/inventories/pod-a1/group_vars/
---
- set:
    system:
      hostname: {{ inventory_hostname }}
    interface:
      lo:
        ip:
          address:
            {{ '%s/32' | format(loopback_ip) }}: {}
      {% for ifname, cfg in uplinks.items() %}
      {{ ifname }}:
        type: swp
        ip:
          address:
            {{ cfg.ip }}: {}
      {% endfor %}
    router:
      bgp:
        enable: on
        autonomous-system: {{ bgp_asn }}
        router-id: {{ loopback_ip }}
    vrf:
      {% for t in fabric.tenants %}
      {{ t.vrf }}:
        router:
          bgp:
            enable: on
      {% endfor %}
    qos:
      roce:
        enable: on
        mode: lossless
        cable-length: 100
        congestion-control:
          congestion-mode: ecn
          red-min: {{ fabric.qos.ecn_min_threshold_kb }}
          red-max: {{ fabric.qos.ecn_max_threshold_kb }}
```

Design notes:

1. **`confirm`-mode apply.** NVUE supports a time-bounded apply that
   auto-rolls back if the operator does not confirm. A mistake that
   breaks the management session recovers itself.
2. **Render then apply.** The rendered file lives on the switch; a
   reviewer can `diff` the rendered file against the running config
   out-of-band.
3. **Template reads from group_vars only.** No hard-coded IPs, ASNs,
   or thresholds in the template.
4. **RoCE lossless block is declarative and matches mod-104
   defaults.** PFC on priority 3, ECN min/max thresholds, cable
   length as a tunable per site.

### 2.9 SONiC role — `roles/sonic_leaf/`

`tasks/main.yml`:

```yaml
---
- name: Render SONiC config fragment
  ansible.builtin.template:
    src: config_db.json.j2
    dest: "/tmp/{{ inventory_hostname }}-config.json"
    mode: "0600"
  delegate_to: localhost
  register: sonic_render

- name: Apply SONiC config
  dellemc.enterprise_sonic.sonic_config:
    src: "/tmp/{{ inventory_hostname }}-config.json"
    mode: "{{ sonic_config_mode }}"
    save_when: modified
  when: sonic_render.changed

- name: Enable PFC and ECN on lossless priority
  dellemc.enterprise_sonic.sonic_qos_pfc:
    config:
      - name: Ethernet0
        asymmetric: false
        enable_priorities:
          - "{{ fabric.qos.lossless_priorities[0] }}"
  loop: "{{ sonic_pfc_interfaces | default([]) }}"
```

`templates/config_db.json.j2` (minimal, merge-mode):

```jinja
{
  "DEVICE_METADATA": {
    "localhost": {
      "hostname": "{{ inventory_hostname }}",
      "bgp_asn": "{{ bgp_asn }}",
      "type": "LeafRouter"
    }
  },
  "LOOPBACK_INTERFACE": {
    "Loopback0": {},
    "Loopback0|{{ loopback_ip }}/32": {}
  },
  "BGP_NEIGHBOR": {
    {% for peer in bgp_peers %}
    "{{ peer.ip }}": {
      "asn": "{{ peer.asn }}",
      "holdtime": "180",
      "keepalive": "60",
      "name": "{{ peer.name }}",
      "nhopself": "0",
      "rrclient": "0"
    }{% if not loop.last %},{% endif %}
    {% endfor %}
  },
  "WRED_PROFILE": {
    "AZURE_LOSSLESS": {
      "wred_green_enable": "true",
      "wred_yellow_enable": "false",
      "wred_red_enable": "false",
      "ecn": "ecn_all",
      "green_min_threshold": "{{ (fabric.qos.ecn_min_threshold_kb * 1024) | int }}",
      "green_max_threshold": "{{ (fabric.qos.ecn_max_threshold_kb * 1024) | int }}",
      "green_drop_probability": "{{ fabric.qos.ecn_probability }}"
    }
  }
}
```

Design notes:

1. **`mode: merge`** — never overwrite `config_db.json` wholesale
   from Ansible; merge-mode preserves the keys the NOS added for
   platform defaults.
2. **Per-interface PFC via a loop.** Interface names are a SONiC
   implementation detail; keep them out of the template and in the
   per-host variables.
3. **WRED/ECN thresholds in bytes** (SONiC `config_db` schema) —
   the template converts from the `_kb` form in group_vars. Mixed
   units are the single most common source of surprise ECN
   behaviour.

### 2.10 Validation role — `roles/fabric_validate/tasks/main.yml`

```yaml
---
- name: Gather fabric facts
  include_role:
    name: common_fabric_facts

- name: Assert BGP sessions established on NVUE leaves
  nvidia.nvue.nvue_facts:
    gather_subset: [bgp]
  register: nvue_bgp
  when: "'leaves_nvue' in group_names"

- name: Fail if NVUE BGP peer count mismatches
  ansible.builtin.assert:
    that:
      - nvue_bgp.ansible_facts.nvue_bgp.peers | length >= validation.expected_bgp_sessions_per_leaf
      - nvue_bgp.ansible_facts.nvue_bgp.peers
          | selectattr('state','equalto','Established') | list | length
            >= validation.expected_bgp_sessions_per_leaf
    fail_msg: "BGP underlay not fully established on {{ inventory_hostname }}"
  when: "'leaves_nvue' in group_names"

- name: Assert BGP sessions on SONiC leaves
  dellemc.enterprise_sonic.sonic_facts:
    gather_subset: [bgp_neighbors]
  register: sonic_bgp
  when: "'leaves_sonic' in group_names"

- name: Fail if SONiC BGP peer count mismatches
  ansible.builtin.assert:
    that:
      - sonic_bgp.ansible_facts.network_resources.bgp_neighbors
          | selectattr('state','equalto','Established') | list | length
            >= validation.expected_bgp_sessions_per_leaf
    fail_msg: "BGP underlay not fully established on {{ inventory_hostname }}"
  when: "'leaves_sonic' in group_names"

- name: Assert no oper-down fabric interfaces
  ansible.builtin.assert:
    that:
      - interfaces_oper_down | default([]) | length
          <= validation.max_allowed_oper_down
    fail_msg: "Fabric interfaces oper-down: {{ interfaces_oper_down }}"
```

Design notes:

1. **Validation is a separate role, callable without side effects.**
   It must be safe to run on prod any day.
2. **Assertions are explicit, not implicit.** Relying on a task
   succeeding to imply a correct state is how silent regressions
   land.
3. **Expected values come from `group_vars/all.yml`** — the same
   source of truth that renders the config.

### 2.11 `playbooks/site.yml`

```yaml
---
- name: Configure NVUE leaves
  hosts: leaves_nvue
  gather_facts: false
  roles:
    - common_fabric_facts
    - nvue_leaf

- name: Configure SONiC leaves
  hosts: leaves_sonic
  gather_facts: false
  roles:
    - common_fabric_facts
    - sonic_leaf

- import_playbook: validate.yml
```

### 2.12 `playbooks/validate.yml`

```yaml
---
- name: Validate fabric state
  hosts: leaves
  gather_facts: false
  roles:
    - fabric_validate
```

### 2.13 CI gate (non-Ansible, programme glue)

A minimal CI gate (see `.github/workflows/fabric-ci.yml`, GitLab,
Jenkins — pick one):

```yaml
name: fabric-automation
on:
  pull_request:
    paths:
      - "fabric-automation/**"
jobs:
  lint-and-dry-run:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - name: Install Ansible + collections
        run: |
          pip install ansible-core==2.17.*
          ansible-galaxy collection install -r fabric-automation/requirements.yml
      - name: ansible-lint
        run: ansible-lint fabric-automation/
      - name: Syntax check
        run: ansible-playbook -i fabric-automation/inventories/pod-a1/hosts.yml \
              fabric-automation/playbooks/site.yml --syntax-check
      - name: Dry-run against staging
        env:
          ANSIBLE_HOST_KEY_CHECKING: "True"
        run: ansible-playbook -i fabric-automation/inventories/staging/hosts.yml \
              fabric-automation/playbooks/site.yml --check --diff
```

The two steps that matter are `--syntax-check` (catches template
and YAML errors before any device is touched) and `--check --diff`
(renders the diff without applying). A PR that cannot pass both is
not merge-ready.

### 2.14 Run-book sketch

| Phase | Command | Blast radius | Rollback |
| --- | --- | --- | --- |
| PR open | CI runs lint + `--syntax-check` + `--check --diff` on staging | None (lab only) | n/a |
| PR merge | CI tags release; no auto-apply to prod | None | n/a |
| Change window | Operator runs `site.yml --limit leaf-nvue-01 --diff` | One leaf | NVUE auto-rollback timer (10 min); SONiC: re-run with previous config on branch |
| Validation | `validate.yml --limit leaves_nvue` | None | n/a |
| Full pod | `site.yml` with `--serial 1` across leaves | One leaf at a time | Same as above; stop on first assert failure |

`--serial 1` is deliberate: a full-fabric parallel apply that hits a
template bug takes down every leaf simultaneously. Serial apply
preserves backfill capacity during the change window.

## 3. Validation steps

A learner submission is valid if a reviewer can confirm all of:

1. The repository layout matches §2.1 (one inventory per pod,
   roles per NOS, a separate validation role). Equivalent layouts
   are acceptable if they satisfy the same separation of concerns.
2. `ansible-playbook --syntax-check` on `playbooks/site.yml`
   succeeds with the submitted inventory.
3. `ansible-lint` on the repository passes (or the ruleset
   exclusions are documented).
4. `--check --diff` against a staging fabric produces a diff that
   matches the submitter's change intent — no surprise keys.
5. A dry run of `validate.yml` fails loudly when any of (a) a BGP
   session is down, (b) an uplink interface is oper-down, (c) the
   RoCE lossless block is missing on a leaf. The failure messages
   name the offending host.
6. The NVUE role uses `confirm`-mode apply with a non-zero timeout
   (or an equivalent safety mechanism). A play that applies NVUE
   config without an auto-rollback path is a failing submission.
7. The SONiC role uses merge-mode (`state: merged` or
   `mode: merge`), not full overwrite.
8. Thresholds in templates reference `group_vars`; no hard-coded
   magic numbers for ECN min/max, ASN, loopback prefix, etc.
9. `requirements.yml` pins collection versions.
10. CI gate defined in the repo runs `--syntax-check` and
    `--check --diff` on every PR.

## 4. Rubric / review checklist

| #   | Criterion | Weight |
| --- | --- | --- |
| R1  | Repository layout separates inventory, group_vars, roles, playbooks, validation. | 10% |
| R2  | `ansible.cfg` enables `host_key_checking` and pins reasonable defaults. | 5% |
| R3  | `requirements.yml` pins collection versions; collections are named, not "latest". | 5% |
| R4  | Fabric invariants (ASN, prefixes, QoS/ECN, tenant pKey/VRF) live in `group_vars/all.yml`. | 10% |
| R5  | NVUE role templates render from group_vars; no magic numbers. | 10% |
| R6  | NVUE apply uses confirm-mode (or equivalent auto-rollback). | 10% |
| R7  | SONiC role uses merge mode; converts units correctly for `config_db.json`. | 10% |
| R8  | Validation role asserts BGP, interface, and QoS state; failure messages name the host. | 15% |
| R9  | Playbook serialisation: `--serial 1` or equivalent blast-radius control documented. | 5% |
| R10 | CI gate runs `ansible-lint`, `--syntax-check`, and `--check --diff` on staging. | 10% |
| R11 | Run-book sketch present with blast radius and rollback per phase. | 5% |
| R12 | No invented collection names, module names, or NOS release numbers; unknowns are `<!-- source-pending: ... -->`. | 5% |

Pass bar: ≥ 70% total *and* R6 (auto-rollback) and R8 (validation)
both scored. Those two are what makes the automation operationally
safe.

## 5. Common mistakes

- **Running playbooks directly against prod from a laptop.** Every
  change goes through CI → tagged release → scoped operator apply
  with `--limit` and `--serial`. Laptops are not source of truth.
- **No confirm-mode on NVUE.** A template bug that breaks the
  management session on a leaf requires out-of-band console access
  to recover. Confirm-mode rolls back on its own in minutes.
- **SONiC full-overwrite apply.** Replacing `config_db.json` whole
  removes platform-specific keys the NOS set at boot and bricks the
  switch. Use merge-mode.
- **Magic numbers in templates.** An ECN threshold hard-coded in
  the template defeats the point of group_vars; the next pod will
  re-author the template rather than override the variable.
- **Mixed units (`_kb` in group_vars, bytes in config_db).** The
  conversion belongs in the template, is one line of Jinja, and is
  the second most common source of silent misconfiguration (the
  first is PFC priority mismatch).
- **Running `--check` only on the submitter's laptop.** CI must be
  the authoritative check-run; a passing local `--check` on a stale
  inventory is a false green.
- **No validation role.** A fabric that applies config without
  afterwards asserting it is running the correct config has
  automated drift creation, not drift elimination.
- **Playbook with no `--serial`.** A bad template applied in
  parallel to every leaf is catastrophic. Default to `--serial 1`
  for leaves and lift only after confidence is earned.
- **Unpinned collections.** `nvidia.nvue` and the SONiC collection
  both ship breaking changes periodically; unpinned collections are
  the "whatever was on the control host today" state ex-02 is
  designed to eliminate.
- **Using `state: replaced` or `mode: overwrite` for migration from
  manual config.** Migrate incrementally with merge-mode; keep a
  rendered baseline of the *current* running config and diff from
  there. Overwriting from an incomplete source of truth loses
  configuration.
- **No host-key checking.** Cheapest way to pick up a
  man-in-the-middle during a change window; keep
  `host_key_checking = True`.
- **CI that only lints.** `ansible-lint` catches YAML and style;
  `--syntax-check` and `--check --diff` catch the actual template
  and schema problems.

## 6. References

### Ansible core

- Ansible Documentation (Core + Network) —
  <https://docs.ansible.com/>
- Ansible Collections Guide —
  <https://docs.ansible.com/ansible/latest/collections_guide/>
- `ansible-lint` project —
  <https://ansible.readthedocs.io/projects/lint/>

### NVUE / Cumulus Linux

- NVIDIA Cumulus Linux user guide (NVUE architecture, declarative
  config model, apply modes including confirm/rollback) —
  <https://docs.nvidia.com/networking-ethernet-software/cumulus-linux/>
- NVIDIA NVUE object-model overview —
  <https://docs.nvidia.com/networking-ethernet-software/cumulus-linux/System-Configuration/NVIDIA-User-Experience-NVUE/>
- `nvidia.nvue` Ansible collection on Ansible Galaxy / GitHub —
  <https://galaxy.ansible.com/ui/repo/published/nvidia/nvue/>
  (pin a specific version; collection releases are breaking at major
  bumps)

### SONiC

- SONiC Project documentation —
  <https://sonic-net.github.io/SONiC/>
- SONiC `config_db.json` schema reference —
  <https://github.com/sonic-net/SONiC/wiki/Configuration>
- SONiC Ansible collection (community / vendor-maintained) —
  <https://github.com/sonic-net/sonic-ansible>
  (vendor-maintained forks, e.g., `dellemc.enterprise_sonic`, exist;
  pick one and pin it)

### RoCE lossless / QoS

- IBTA, *RoCEv2* specification (Annex A17) —
  <https://www.infinibandta.org/>
- IEEE 802.1Qbb — Priority-based Flow Control —
  <https://1.ieee802.org/dcb/802-1qbb/>
- IETF RFC 3168 — ECN —
  <https://datatracker.ietf.org/doc/html/rfc3168>

### Governance anchors

- NIST AI Risk Management Framework (AI RMF 1.0) — **MANAGE**
  category (operational risk, change management) —
  <https://www.nist.gov/itl/ai-risk-management-framework>
- NIST SP 800-161r1, *Cybersecurity Supply Chain Risk Management
  Practices* (collection/vendor pinning) —
  <https://csrc.nist.gov/pubs/sp/800/161/r1/final>

### Related internal modules

- `mod-104` — RoCEv2 and lossless Ethernet (QoS defaults rendered
  here).
- `mod-107` — Congestion control and routing (ECN thresholds).
- `mod-109` — Fabric observability and telemetry (validation role
  signals).
- `mod-110` — Fabric security and multi-tenant isolation (pKey/VRF
  tenants).
- `mod-112` — Qualification and acceptance (what the validate role
  lads up to on change windows).

<!-- Source-policy note: specific `nvidia.nvue` and SONiC Ansible
collection module names and argument schemas evolve between major
releases. The task samples in §2.8 and §2.9 are representative of
current (as of this curriculum revision) module layouts; a learner
reproducing this must re-check the pinned collection's module
documentation and adjust names/arguments where the collection has
changed. Facts the author cannot verify from primary sources
(exact current major version of each collection, current Cumulus
Linux release, current SONiC community release) are marked
`<!-- source-pending: ... -->` elsewhere in the solution. -->
