# exercise-01: MACsec Rollout on an Inter-DC Link — Solution

## 1. Solution overview

MACsec (IEEE 802.1AE) provides hop-by-hop Layer-2 confidentiality,
integrity, data-origin authentication, and replay protection on a single
Ethernet link. For an inter-DC link carrying AI-fabric traffic (RoCE
leaking between pods, storage replication, control plane) MACsec is the
standard mitigation against passive wiretap and active injection on the
dark-fibre, DWDM-transponder, or carrier-provided EoMPLS segment between
two sites.

This exercise is a *rollout* exercise, not a lab-provisioning exercise.
The learner has to produce a change plan that:

- picks the right cipher suite and key-management mode for the link,
- stages the configuration so the link does not black-hole during
  cutover,
- proves cryptographic engagement from counters, not from `show`
  commands alone, and
- defines the ongoing key-rotation and alarm regime.

The worked answer below targets a point-to-point 400 GbE DCI link
between two leaf-pair border routers; the pattern is identical for
100 GbE or multi-lane 800 GbE because the cryptographic session is
per-port, not per-flow.

Scope boundaries:

- MACsec is link-local: it does not replace an end-to-end IPsec or TLS
  overlay if tenant traffic traverses more than one unprotected hop.
  This exercise addresses the single inter-DC segment only.
- Vendor syntax varies. The config excerpts below use Linux `ip macsec`
  and Cisco IOS XR as two reference stacks; the knobs themselves
  (cipher suite, MKA, replay window, confidentiality offset, EAPoL
  destination address) are standardised.

## 2. Implementation — worked rollout

### 2.1 Cipher suite and mode selection

IEEE 802.1AE-2018 defines four MACsec cipher suites; IEEE 802.1X-2020
defines the MACsec Key Agreement (MKA) protocol that negotiates and
rotates the Secure Association Keys (SAKs).

| Suite | Key length | Packet-number width | Pick when |
| --- | --- | --- | --- |
| GCM-AES-128 | 128 b | 32 b PN | Legacy / low-rate access links only. |
| GCM-AES-256 | 256 b | 32 b PN | 1–10 GbE, short rekey cadence. |
| GCM-AES-XPN-128 | 128 b | 64 b XPN | High-rate links where 32-b PN would wrap. |
| GCM-AES-XPN-256 | 256 b | 64 b XPN | **Default for 100/400/800 GbE DCI.** |

For a 400 GbE link a 32-bit packet number exhausts (2³²−1 frames) in
well under a minute at line rate with minimum-size frames, which forces
an MKA rekey on every exhaust. The Extended Packet Number (XPN)
ciphers raise this to 64 bits and are the correct choice for any
≥ 100 GbE link. AES-256 is chosen over AES-128 for the long operational
lifetime of a DCI link; the throughput cost on modern NPUs is
negligible because MACsec is implemented in the MAC block, not in
software.

Pick: **GCM-AES-XPN-256** with MKA-driven dynamic SAKs.

### 2.2 Key-management mode: static CAK vs. certificate-based CAK

MKA negotiates SAKs but needs a pre-shared or certificate-derived
Connectivity Association Key (CAK) to bootstrap. Two modes are
specified in IEEE 802.1X-2020:

- **PSK mode**: a human-provisioned CAK + CKN pair on both ends. Simple;
  requires manual rotation; no identity binding; auditability depends on
  how the PSK was distributed.
- **EAP-TLS / certificate mode**: each endpoint presents an X.509
  certificate; EAP-TLS derives the CAK. Rotation and revocation flow
  through the PKI; initial bring-up is harder.

For a two-endpoint DCI link where both endpoints are managed by the
same operator, **PSK mode with a scheduled rotation window** is the
pragmatic default. For a multi-tenant DCI, or an interconnection to a
partner-operated router, EAP-TLS is appropriate. The learner's rollout
plan must state which mode was chosen and why, and reference the
rotation cadence (§2.6).

### 2.3 Staged cutover plan

The failure mode to avoid is a one-sided enable: one router encrypts,
the other does not, both drop. Work in six discrete windows.

```
W0  Pre-flight     : capability + firmware + licensing confirmed
W1  Config push    : CAK/CKN installed on both ends, interface shut
W2  Shadow enable  : MACsec ON, interface no-shut, traffic drained
W3  Observe       : counters sampled for one week, no customer traffic
W4  Traffic move   : move customer traffic back onto the link
W5  Steady state   : alarms wired, rotation cron armed
```

W0: both endpoints must advertise GCM-AES-XPN-256 support, have
MACsec-capable transceivers (PHY-layer MACsec, not host-level), and
agree on the MKA EAPoL destination MAC (usually `01:80:c2:00:00:03`,
the IEEE 802.1X PAE group address).

W1: config push with the interface administratively down. Example
targeting a Linux-based appliance (iproute2 ≥ 4.6):

```bash
# Create a MACsec interface riding on phys port enp2s0f0.
ip link add link enp2s0f0 macsec0 type macsec encrypt on \
    cipher gcm-aes-xpn-256 replay on window 64

# Install the CAK / CKN pair as the pre-shared MKA secret.
# NOTE: the Linux kernel's macsec driver does not implement MKA; use
# wpa_supplicant with eapol_version=3 and macsec_* options, or a
# platform's native MKA engine. The 'ip macsec' tool below provisions
# a *static* SA as a diagnostic path only.
ip macsec add macsec0 tx sa 0 pn 1 on key 01 <256-bit-hex>
ip macsec add macsec0 rx address <peer-MAC> port 1
ip macsec add macsec0 rx address <peer-MAC> port 1 sa 0 pn 1 on key 01 <256-bit-hex>
```

A production rollout should use MKA (wpa_supplicant in MKA mode or the
platform's built-in MKA engine) rather than the static SA path above;
static SAs cannot rotate and are a diagnostic-only tool.

Equivalent IOS XR excerpt:

```
key chain MACSEC_DCI
 key 01
  cryptographic-algorithm aes-256-cmac
  key-string clear <256-bit-hex-CAK>
  lifetime 00:00:00 january 01 2027 infinite
!
macsec-policy DCI_AI_FABRIC
 cipher-suite GCM-AES-XPN-256
 confidentiality-offset 0
 window-size 64
 security-policy must-secure
 key-server-priority 16
!
interface HundredGigE0/0/0/0
 macsec psk-keychain MACSEC_DCI policy DCI_AI_FABRIC
 shutdown
```

`security-policy must-secure` is the key setting: it forces the port
to drop plaintext frames once MACsec is up. The alternative
(`should-secure` / "fail-open") is a common misconfiguration that
silently disables confidentiality under rekey failure.

W2: bring the interface up on both ends simultaneously and verify.

### 2.4 Confidentiality offset and encapsulation transparency

Some DCI deployments require VLAN tags (802.1Q / 802.1ad), MPLS labels,
or a service header to remain in cleartext so the transit network can
forward on them. IEEE 802.1AE allows a *confidentiality offset* of 0,
30, or 50 bytes: the first N bytes after the MACsec SecTAG are
authenticated but not encrypted.

- Offset 0: full payload encrypted. Use when the DCI is a dark-fibre
  wavelength that forwards on PHY, not on headers. **Default.**
- Offset 30: preserves common MPLS-TP / VLAN headers for intermediate
  LSRs.
- Offset 50: preserves deeper headers (IP + parts of TCP) for carrier
  services that key on them.

Use offset 0 unless a carrier contract requires otherwise, and record
the reason. A larger offset trades confidentiality for forwarding
transparency; an AI-fabric payload does not need the transparency.

### 2.5 Replay-protection window

802.1AE replay protection discards any frame whose MACsec packet
number is below the current receive window. Window sizes:

- 0: strict. Any out-of-order frame is dropped.
- 32 / 64 / 1024: tolerance for reordering in the transit path.

A dark-fibre DCI link has no reordering source, so a window of 0 or 32
is appropriate. For a carrier-provided EoMPLS service, a window of 64
to 1024 may be needed to tolerate equal-cost multipathing in the
provider core. Start at 64, measure `RxPktsLate` counter, and tighten.

### 2.6 Key rotation and MKA lifetime

MKA derives SAKs from the CAK and rotates them without a traffic hit.
Rotation cadence must be two independent schedules:

- **SAK rotation**: automatic via MKA, controlled by the key-server's
  `sak-rekey-interval` (seconds) or by PN exhaustion (which cannot occur
  on XPN in any realistic deployment). Typical: 1 h or a multiple of
  the allowed PN budget.
- **CAK rotation**: manual or orchestration-driven; every 90 days is
  the common operational baseline for a PSK deployment. The key-chain
  mechanism in the IOS XR example above lets two CAKs overlap during
  the cutover so the link never drops.

For certificate-based CAK, rotation follows the certificate lifetime
and PKI issuance process; align with the operator's PKI SLA.

### 2.7 Telemetry: proving MACsec engaged

A `show interface` claiming MACsec is up is not evidence of encryption.
Validate from the hardware counters.

| Counter (standard name) | Linux source | IOS XR source | What it tells you |
| --- | --- | --- | --- |
| `OutPktsEncrypted` / `InPktsDecrypted` | `ip -s macsec show` | `show macsec statistics` | Frames actually transited the GCM engine. |
| `OutPktsProtected` / `InPktsOK` | same | same | Frames authenticated-only (should be 0 with `encrypt on`). |
| `InPktsNotValid` / `InPktsBadTag` | same | same | Any non-zero = integrity failure or adjacent plaintext. |
| `InPktsLate` / `InPktsDelayed` | same | same | Replay-window hits; tune §2.5. |
| `InPktsNoSA` / `InPktsUnusedSA` | same | same | Peer is on a different SAK; MKA state problem. |

A healthy steady-state line:
`OutPktsEncrypted` and `InPktsDecrypted` increment at line rate;
`OutPktsProtected`, `InPktsNotValid`, `InPktsBadTag`, `InPktsNoSA` are
flat at zero. Any non-zero value in the integrity or SA-miss counters
is an incident-grade signal.

Wire these counters into the regular SNMP / gNMI pipeline alongside
link-up; a port that has gone plaintext but is still UP is otherwise
invisible to operations.

### 2.8 Interaction with the AI fabric

For a RoCEv2 or inter-pod collective-traffic DCI, the two
interactions to call out in the plan are:

- **MTU budget.** The MACsec SecTAG + ICV adds 16 bytes (SecTAG) + 16
  bytes (ICV) = 32 bytes per frame. If the upstream fabric is running
  jumbo frames at 9000 or at the RoCE-optimal 4200 B, the DCI MTU
  must be set 32 B higher, or the payload MTU must be reduced
  accordingly. Not doing this fragments or drops RDMA traffic.
- **PFC and ETS.** MACsec preserves the 802.1Q PCP bits through the
  SecTAG (they sit in the Secure Data portion only if the offset
  encrypts them). If PFC frames are expected to traverse the DCI,
  confirm the carrier does not strip them and that the MACsec cipher
  is not configured to encrypt the 802.1Q header via a non-zero
  confidentiality offset.

## 3. Validation steps

A submission is valid if an evaluator can observe all of:

1. A *cipher suite* selection with explicit reason (link rate, PN
   exhaustion, longevity). GCM-AES-XPN-256 is the expected answer for a
   ≥ 100 GbE DCI; any other choice must be defended.
2. A *key-management mode* (PSK or EAP-TLS) and a stated rotation
   cadence for both the SAK (MKA-driven) and the CAK.
3. A *staged cutover plan* with at least four windows (pre-flight,
   shadow-enable, observe, traffic-move) and the `must-secure`
   policy explicitly on.
4. A *telemetry plan* listing at least `InPktsNotValid`,
   `InPktsBadTag`, and `OutPktsEncrypted` counters and how they are
   consumed.
5. An explicit *MTU calculation* for the AI fabric path crossing the
   DCI, accounting for the SecTAG + ICV overhead.
6. A pre-written *rollback plan*: what exact command set reverts the
   port to plaintext, and under what condition the NOC is authorised
   to use it.

## 4. Rubric / review checklist

| # | Criterion | Weight |
| - | --- | --- |
| R1 | Cipher suite chosen is GCM-AES-XPN-128 or -XPN-256 and the choice is justified against PN exhaustion at the link rate. | 15% |
| R2 | Key-management mode is named (PSK or EAP-TLS), CAK rotation cadence is given, and SAK rotation via MKA is on. | 15% |
| R3 | Rollout is staged (≥ 4 windows) and `must-secure` / drop-plaintext policy is explicit. | 15% |
| R4 | Confidentiality offset and replay window are set (and defaults defended: offset 0, window 64 or tighter). | 10% |
| R5 | Telemetry plan lists at least three MACsec counters and the alerting threshold for each. | 15% |
| R6 | MTU increment of 32 B (SecTAG + ICV) accounted for across the DCI path. | 10% |
| R7 | Rollback plan and failure-mode note included (one-sided enable, PN exhaust, PKI outage). | 10% |
| R8 | Interaction with AI-fabric QoS (PFC/ETS passthrough) explicitly addressed. | 10% |

Pass bar: ≥ 70% total *and* R1, R3, R5 all scored.

## 5. Common mistakes

- **Selecting GCM-AES-128 for a 100 GbE+ link.** The 32-bit PN wraps in
  seconds at line rate with minimum-size frames, forcing continuous
  SAK rekeys that mask PN-exhaustion bugs elsewhere.
- **`should-secure` left on.** A port that silently fails open under MKA
  failure defeats the purpose of the deployment. Always `must-secure`
  once the shadow-enable window is clean.
- **One-sided enable without staging.** Enabling MACsec on one router
  while the peer is still plaintext blackholes the link. The staged
  plan exists specifically to avoid this.
- **Trusting `show interface` as proof of encryption.** The port can be
  up and in `must-secure` but still have zero `OutPktsEncrypted` if the
  key-server never became active. Always validate from the counters.
- **Ignoring the MTU overhead.** The RoCE fabric upstream of the DCI
  silently loses MTU 32 B; collective operations time out instead of
  reporting the cause.
- **Static SAs in production.** The `ip macsec add ... sa` path on
  Linux is a diagnostic tool. Production needs MKA (wpa_supplicant or a
  platform engine) so SAKs can rotate.
- **Key material in the config file in plaintext.** Use the platform's
  key-chain + vault binding, not inline hex; the config repo is a
  historical attack surface.
- **Carrier-opaque confidentiality offset.** A confidentiality offset
  of 30 or 50 was set to satisfy the carrier, but the AI-fabric payload
  did not need it. Encrypting less than required reduces the security
  the rollout was approved for.

## 6. References

- IEEE Std 802.1AE-2018, *IEEE Standard for Local and metropolitan
  area networks — Media Access Control (MAC) Security*:
  <https://standards.ieee.org/ieee/802.1AE/6865/>
- IEEE Std 802.1X-2020, *IEEE Standard for Local and metropolitan
  area networks — Port-Based Network Access Control*, Clause 9
  (MACsec Key Agreement, MKA):
  <https://standards.ieee.org/ieee/802.1X/7345/>
- IEEE Std 802.1AEbw-2013, *Extended Packet Numbering* amendment
  (folded into 802.1AE-2018):
  <https://standards.ieee.org/ieee/802.1AEbw/5081/>
- NIST SP 800-38D, *Recommendation for Block Cipher Modes of Operation:
  Galois/Counter Mode (GCM) and GMAC* — IV / PN budget for AES-GCM:
  <https://csrc.nist.gov/pubs/sp/800/38/d/final>
- Linux kernel documentation, `Documentation/networking/macsec.rst`
  and `ip-macsec(8)` manual page:
  <https://www.kernel.org/doc/html/latest/networking/macsec.html>
- `wpa_supplicant` MKA documentation (hostap project), `macsec_*` and
  `eapol_version=3` configuration keys:
  <https://w1.fi/cgit/hostap/plain/wpa_supplicant/wpa_supplicant.conf>
- Cisco, *MACsec Encryption on IOS XR* configuration guide (vendor
  reference for syntax above):
  <https://www.cisco.com/c/en/us/td/docs/routers/asr9000/software/security/>
- NIST SP 800-207, *Zero Trust Architecture* (the ZT context for why
  a DCI link is treated as untrusted even between owned sites):
  <https://csrc.nist.gov/pubs/sp/800/207/final>

<!-- Source-policy note: OWASP ML Top 10 and MITRE ATLAS do not
substantively govern the MACsec rollout decision; the IEEE 802.1AE /
802.1X and NIST SP 800-38D specifications above are the authoritative
sources. NIST SP 800-207 is cited for the trust-model context, which
is also the direct subject of exercise-04. -->
