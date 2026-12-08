# exercise-01: RoCEv2 End-to-End Packet Walk — Solution

## 1. Solution overview

This is a design / explanatory exercise. The learner must trace a single
RDMA WRITE request from the sending GPU's memory, through the sending
host's RNIC, across the lossless-Ethernet fabric, into the receiving
RNIC, and finally into the receiving GPU's memory — identifying every
header, every piece of state, and every point at which loss or
reordering would be fatal.

A good answer explains **what sits in each header field and why**, rather
than memorising the byte layout. The grader is checking that the learner
can reason about why RoCEv2 is "RDMA over UDP over IP", why the UDP
destination port is fixed, why the source port is a flow-entropy hash,
and why the ICRC and iCRC-equivalent integrity fields exist in addition
to Ethernet FCS.

Primary normative reference: IBTA *InfiniBand Architecture Specification,
Volume 1, Annex A17: RoCEv2* (the "IP-routable" RoCE annex). RoCEv2 is a
UDP-encapsulated form of the IB Base Transport Header (BTH) and extended
transport headers.

## 2. Worked answer / Implementation

### 2.1 Pre-flight: what is already set up

Before a single byte goes on the wire the following must exist:

1. **Memory registration (MR).** Each side has called `ibv_reg_mr()` (or
   the equivalent verbs API) on the GPU buffer. The RNIC owns a
   remote-key (R_Key) and a local-key (L_Key) that the IOMMU and the
   NIC's translation tables will use to turn a virtual address + R_Key
   into a physical DMA target.
2. **Queue Pair (QP) in RTS.** A Reliable Connection (RC) QP has been
   created on each side, the two QPs have been connected via an
   out-of-band CM exchange (QP number, PSN, path MTU, GID of the remote
   port), and both QPs are in `RTS` (Ready-To-Send).
3. **Address Handle / GID resolution.** For RoCEv2, the "GID" is an
   IPv6-formatted address that encodes the remote port's IPv4 or IPv6
   address (IPv4-mapped IPv6 for IPv4 fabrics). Neighbor discovery /
   ARP has already resolved the next-hop MAC.
4. **Lossless priority configured.** On both ends and on every switch in
   the path, one Ethernet priority (commonly PCP 3, DSCP 26 / AF31) is
   designated as the RoCE class. PFC is enabled for that priority; ECN
   marking is enabled on the egress queue(s) that carry it.

### 2.2 Step-by-step packet walk (RDMA WRITE, 8 KiB payload)

Assume MTU = 4096 B on the RoCE path, so the WRITE is split into two
IB-layer packets.

**Step 1 — Application posts a Work Request (WR).**
The sending process calls `ibv_post_send()` with `opcode =
IBV_WR_RDMA_WRITE`, a scatter-gather list pointing at the GPU buffer
(via a GPUDirect-registered MR), a remote virtual address, and the
remote R_Key. The WR lands in the Send Queue in host-pinned memory.

**Step 2 — Doorbell + DMA read of payload.**
The RNIC is signalled via an MMIO doorbell. It walks the WQE, uses the
L_Key to translate the GPU VA to a physical PCIe address, then issues a
PCIe read (DMA) across the GPU–NIC path. On GPUDirect-RDMA systems this
read goes GPU-HBM → PCIe switch → RNIC without touching host DRAM.

**Step 3 — Segmentation into IB-layer packets.**
The 8 KiB payload is split into two MTU-sized IB packets:
`RDMA_WRITE_First` and `RDMA_WRITE_Last` (opcodes `0x06` and `0x08` for
RC). A 4 KiB payload would use `RDMA_WRITE_Only` (`0x0A`). The sequence
of opcodes is defined in IBTA Vol. 1, §9.

**Step 4 — Header stack construction.** Each on-the-wire frame is:

```
+--------------------------+  Ethernet header   (14 B, VLAN +4 B)
|  DMAC | SMAC | EType     |
+--------------------------+
|  IPv4 or IPv6 header     |  20 or 40 B
|  (proto = 17, UDP)       |
+--------------------------+
|  UDP header              |  8 B
|  src = entropy hash      |
|  dst = 4791 (ROCE_V2)    |
+--------------------------+
|  IB Base Transport Hdr   |  12 B   (BTH)
|  opcode, PSN, DestQP, SE,|
|  M, PadCount, TVer, PKey |
+--------------------------+
|  RDMA Extended Trans Hdr |  16 B   (RETH, First/Only only)
|  VA, R_Key, DMA length   |
+--------------------------+
|  Payload (up to MTU)     |
+--------------------------+
|  ICRC (Invariant CRC)    |  4 B
+--------------------------+
|  Ethernet FCS            |  4 B
+--------------------------+
```

Notes on fields the learner must call out:
- **UDP destination port 4791**: fixed by IANA for RoCEv2; this is how
  switches and NICs classify RoCE traffic without touching the IB
  transport headers.
- **UDP source port**: the sender chooses a value that is a function of
  QP + flow context so that ECMP hashing distributes multiple QPs
  across multiple fabric paths. The same QP keeps the same source port,
  so a single QP stays on one path — a limitation that packet-spraying
  schemes (UEC, Spectrum-X adaptive routing) exist to break.
- **DSCP / ECN bits in the IP header**: DSCP marks the RoCE priority
  (so switches place it in the lossless queue); the ECN field is the
  two-bit congestion signal that switches will flip from `10` (ECT(0))
  to `11` (CE) when the egress queue crosses the WRED threshold.
- **BTH.PSN**: 24-bit Packet Sequence Number, monotonically increasing
  per QP. RC requires in-order delivery and uses PSN to drive the
  receiver's go-back-N recovery.
- **ICRC**: covers the invariant fields of the IB headers and the
  payload; it is end-to-end and independent of the Ethernet FCS, which
  is per-hop.
- **ECE/CNP**: the receiver reacts to a CE-marked packet by generating
  a *Congestion Notification Packet* (CNP) back to the sender; CNPs are
  BTH-only, opcode `0x81` (RoCEv2 CNP), payload-less. DCQCN is the
  closed-loop reaction law (see also exercise-02).

**Step 5 — Egress through the lossless queue.**
The sending NIC's scheduler places the frame on the DSCP-mapped egress
queue (typically TC3). The ToR switch, on receipt, uses DSCP→TC
remarking (or trusts DSCP) to place the frame on the same lossless
queue. If the queue grows past the PFC XOFF threshold, the switch sends
a PFC `PAUSE` frame back toward the sender for that priority.

**Step 6 — Fabric transit.**
In a 3-stage Clos, the frame traverses `leaf → spine → leaf`. At each
hop:
- ECMP hash over (`src_ip`, `dst_ip`, `UDP src`, `UDP dst`) picks the
  next-hop link. The entropy comes almost entirely from `UDP src`,
  which is why the sender's choice of source port determines path
  diversity.
- If egress is congested, the switch either marks ECN (CE) or, as a
  last resort, asserts PFC on the ingress link.

**Step 7 — Receiver RNIC processing.**
The receiving NIC matches the frame by UDP port 4791, parses BTH, looks
up the destination QP, verifies that `BTH.PSN` is the expected next PSN
(else NAK + request retransmit), verifies ICRC, uses the RETH's
VA+R_Key to translate to a local physical address, and DMA-writes the
payload into GPU memory (again via GPUDirect-RDMA if configured).

**Step 8 — ACK and completion.**
On `RDMA_WRITE_Last`, the receiver sends an RC ACK back. On receipt of
the final ACK the sender's RNIC posts a Work Completion to the
sender's Completion Queue. The sending application sees the CQE and
knows the write is durable at the remote NIC.

**Step 9 — If ECN was marked.**
Any CE-marked packet in the flow causes the receiver to emit a CNP to
the sender. The sender's DCQCN state machine reduces the QP's target
rate (`Rt`) multiplicatively, then recovers additively. This is the
primary congestion-reaction loop — PFC is the backstop that prevents
drops when ECN cannot react fast enough.

### 2.3 Three "what-if" sub-questions (full credit answer)

1. **Why UDP and not plain IP?** UDP gives ECMP entropy (via source
   port) and NAT/stateless-firewall traversal; a plain-IP RoCE would be
   pinned to a single path and would be harder to debug with standard
   tools.
2. **Why is in-order required for RC?** The RC transport is defined
   around a single PSN stream per QP; out-of-order arrival triggers NAK
   and go-back-N. This is the root reason packet-spraying is incompatible
   with classical RoCEv2 and why UEC redefines the transport (see
   exercise-07).
3. **What is the failure mode if DSCP is not preserved end-to-end?**
   If any hop remarks DSCP to 0 (BE), the frame drops out of the
   lossless queue, PFC no longer protects it, and bursts cause tail
   drops — RoCE performance collapses long before the link saturates.

## 3. Validation steps

1. On a lab host with a ConnectX-class RNIC, run `ib_write_bw -d mlx5_0
   --report_gbits -s 8192` between two nodes and confirm throughput is
   within ~5 % of line-rate.
2. Capture with `tcpdump -i <iface> udp port 4791 -w roce.pcap` on the
   sender and open in Wireshark. Wireshark 3.x+ has an "InfiniBand"
   dissector that decodes BTH/RETH when fed a RoCEv2 UDP flow.
3. Verify header fields the walkthrough claimed exist:
   - UDP dst == 4791.
   - BTH.OpCode cycles `WRITE_First (0x06)` → `WRITE_Middle (0x07)` →
     `WRITE_Last (0x08)` for a payload > MTU.
   - RETH present on the First (or Only) packet.
4. Verify DSCP preservation with `ethtool -S <iface> | grep -i prio` or
   switch-side `show queue counters` — the RoCE priority counters
   should increment and BE counters should not.
5. Force ECN: lower the switch's WRED minimum threshold temporarily
   and confirm CNPs appear (NIC counter `rx_vport_cnp_pkts` /
   `tx_vport_cnp_pkts` on Mellanox).

## 4. Rubric / review checklist

- [ ] Names the three outer headers (Eth / IP / UDP) and the three IB
      headers (BTH, RETH, ICRC) in correct order.
- [ ] Gets UDP destination port 4791 correct and explains the source
      port's role in ECMP.
- [ ] Explains the purpose of BTH.PSN and RC in-order requirement.
- [ ] Distinguishes ICRC (end-to-end) from Ethernet FCS (per-hop).
- [ ] Describes DSCP/PCP marking for the lossless class and the
      consequence of mis-remarking.
- [ ] Describes ECN → CNP → DCQCN closed loop at a conceptual level.
- [ ] Describes PFC as the backstop, not the primary mechanism.
- [ ] Describes GPUDirect-RDMA DMA path and memory registration (does
      not implicitly bounce through host DRAM).
- [ ] Correctly identifies the opcode sequence for a
      larger-than-MTU WRITE.
- [ ] Explains why single-QP flows cannot exploit ECMP without extra
      mechanisms (QP-sharding or packet spraying).

Scoring: 9–10 = pass with distinction. 7–8 = pass. ≤6 = needs rework,
most commonly on ECN/PFC separation or ICRC vs FCS confusion.

## 5. Common mistakes

- Saying "RoCEv2 runs over TCP". It runs over **UDP**.
- Saying UDP destination port is anything other than 4791.
- Claiming PFC is "the congestion-control protocol". PFC is link-level
  back-pressure — a safety net. DCQCN / HPCC / Spectrum-X CC / UEC CC
  are the actual congestion-control algorithms.
- Forgetting that `RDMA_WRITE_First` carries the RETH and the middles
  do not — this matters when debugging mid-flow truncation.
- Assuming multi-path = packet spraying under classic RoCE. Multi-path
  only applies at QP granularity because the UDP source port is fixed
  per QP.
- Treating the Ethernet FCS as sufficient integrity. It is per-hop; the
  ICRC is why RoCE can trust the end-to-end payload.

## 6. References

- IBTA *InfiniBand Architecture Specification, Volume 1, Release 1.5* —
  §9 (Transport), §10 (CNP), **Annex A17 RoCEv2** (UDP encapsulation,
  GID format, port 4791): https://www.infinibandta.org/ibta-specification/
- IANA Service Name and Transport Protocol Port Number Registry, entry
  for `roce` / UDP 4791:
  https://www.iana.org/assignments/service-names-port-numbers/service-names-port-numbers.xhtml
- RFC 3168, *The Addition of Explicit Congestion Notification (ECN) to
  IP*: https://www.rfc-editor.org/rfc/rfc3168
- IEEE 802.1Qbb-2011, *Priority-based Flow Control* (PFC):
  https://standards.ieee.org/standard/802_1Qbb-2011.html
- IEEE 802.1Qaz-2011, *Enhanced Transmission Selection* (ETS):
  https://standards.ieee.org/standard/802_1Qaz-2011.html
- Zhu, Y. et al., *Congestion Control for Large-Scale RDMA Deployments*
  (DCQCN), SIGCOMM 2015 — origin of the CNP reaction loop.
- NVIDIA DOCA / MLNX_OFED documentation, *RoCE Configuration Guide*:
  https://docs.nvidia.com/networking/
