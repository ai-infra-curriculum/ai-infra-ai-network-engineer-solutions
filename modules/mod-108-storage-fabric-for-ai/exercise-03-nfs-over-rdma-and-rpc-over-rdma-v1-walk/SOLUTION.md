# exercise-03: NFS-over-RDMA and RPC-over-RDMA v1 Walk — Solution

## 1. Solution overview

RPC-over-RDMA v1 (RFC 8166) is the transport binding that lets ONC RPC
move its payload with RDMA Reads and Writes instead of inlining it on
the wire. NFSv3 and NFSv4 both ride it (RFC 8267 covers NFSv4 specifics
over this transport). "NFS-over-RDMA" is shorthand for "NFS whose RPC
transport is `rpcrdma`."

The exercise is a protocol walk: the learner must be able to point at
the three RDMA segment types used by RPC-over-RDMA v1, map a real NFS
mount to the right configuration on both client and server, and explain
what the on-the-wire picture should look like versus TCP NFS. This
solution gives the walk, a reproducible lab setup, and the review
checklist.

## 2. Implementation

### 2.1 RPC-over-RDMA v1 in one page

RPC-over-RDMA v1 adds a small RDMA header (`rpcrdma_msg`) in front of
each ONC RPC message. Every RDMA message is one of (RFC 8166 §3.3):

| Proc (RDMA header type) | Use |
| --- | --- |
| `RDMA_MSG` | The RPC call/reply header is sent inline in a send buffer; bulk arguments or results are moved via chunks. |
| `RDMA_NOMSG` | The entire RPC message is placed in a *reply chunk* via RDMA Write; the send buffer carries only the RDMA header. Used when the RPC cannot fit inline. |
| `RDMA_MSGP` | Padded variant; deprecated in v1 and not used in practice. |
| `RDMA_DONE` | End-of-sequence marker for a Read chunk (rarely seen). |
| `RDMA_ERROR` | Transport-level error from one peer to the other. |

Chunks are the heart of the protocol (RFC 8166 §4):

- **Read chunk** (`rdma_read_list`): the *sender of the RPC call*
  publishes an STag + offset + length for a buffer the *receiver* will
  pull with RDMA Reads. Used for large write payloads (NFS WRITE
  arguments) and for the DATA portion of a WRITE in NFSv4 COMPOUND.
- **Write chunk** (`rdma_write_list`): the *caller* publishes a
  pre-registered buffer into which the *server* will push results with
  RDMA Writes. Used for large read payloads (NFS READ results) and for
  the READLINK/READDIR result.
- **Reply chunk** (`rdma_reply_chunk`): one buffer into which the
  server will Write the *entire* reply, header plus payload. Used when
  the whole reply is too big to inline — typical for large READ with
  compound header, large GETATTR of a big directory, etc.

Inline threshold: the client and server negotiate an `inline` limit at
connection setup via the first-message exchange. Default in the Linux
kernel's `xprtrdma` is `rsize = wsize = 1 MiB` with inline thresholds
of 1024 bytes on each side; above that the data moves via chunks.

Transport ports (RFC 8166 §8.1): the RPC-over-RDMA v1 default port is
**20049/tcp and 20049/sctp as registered with IANA**, but the real
"port" on an RDMA Connection Manager (RDMA-CM) connection is an
application-level number that both ends must agree on; Linux NFS uses
the same `20049`. The `rpcbind`/`portmap` role is replaced by the
mount flag `port=20049`.

### 2.2 Lab setup

Server (RHEL/Ubuntu kernel NFSd with RDMA):

```bash
# One-time: driver + modules.
modprobe svcrdma           # server-side xprt
modprobe rdma_cm

# Enable RDMA transport in NFSd (two methods; use the one that ships
# with the distro's nfs-utils).
#
# (a) nfs.conf (nfs-utils >= 2.5):
cat >>/etc/nfs.conf <<'EOF'
[nfsd]
rdma=y
rdma-port=20049
EOF

# (b) legacy /etc/sysconfig/nfs (RHEL 8-):
# RPCNFSDARGS="--rdma=20049"

# Export the dataset.
cat >>/etc/exports <<'EOF'
/srv/nfs    10.0.0.0/24(rw,sync,no_subtree_check,no_root_squash)
EOF
exportfs -ra

systemctl restart nfs-server
```

Server-side verification:

```bash
# Kernel modules loaded.
lsmod | grep -E 'svcrdma|rdma_cm|xprtrdma'

# NFSd is listening on the RDMA transport.
cat /proc/fs/nfsd/portlist
# expect a line like:  rdma 20049
```

Client:

```bash
modprobe xprtrdma
modprobe rdma_cm

mkdir -p /mnt/nfs-rdma
mount -t nfs -o rdma,port=20049,vers=4.2 10.0.0.10:/srv/nfs /mnt/nfs-rdma
```

Client-side verification:

```bash
# Mount reports proto=rdma.
mount | grep nfs-rdma
cat /proc/mounts | grep nfs-rdma

# nfsstat per-mount shows the RDMA transport and chunk counters.
mountstats /mnt/nfs-rdma
# look for:
#   xprt:	rdma 20049 ...
#   RPC iostats version: ...
#   per-op: READ, WRITE, GETATTR ... with chunk counts > 0 under load
```

### 2.3 Trace: what moves on the wire

NFS-over-RDMA bulk data does *not* appear in `tcpdump` on `eth0` /
`ib0` — it is RDMA Read / Write between queue pairs and is handled in
the HCA. Three tools are useful:

- `rpcdebug -m rpc -s xprt,trans` and `rpcdebug -m nfs -s vfs,file`
  to make the Linux stack print RPC-level decisions into `dmesg`.
- `mountstats` for per-op transport counters, including the number of
  Read / Write / Reply chunks actually used. This is the easiest proof
  that chunks are engaging.
- `ibdump` (NVIDIA/Mellanox) or `rdma monitor` (iproute2) to see the
  actual RDMA verbs traffic — connection setup, SEND for headers, READ
  / WRITE for chunks. `ibdump -d mlx5_0 -o /tmp/nfs.pcap` captures to a
  format that Wireshark can open; use the `rpc-rdma` dissector.
- `ethtool -S mlx5_0 | grep -E 'rdma|read|write'` for coarse RDMA-op
  counters.

Minimum viable trace deliverable: a `mountstats` snapshot after a 1 GiB
`dd` read and a 1 GiB `dd` write, showing non-zero Read-chunk counts
during the read workload and non-zero Write-chunk / RDMA_NOMSG counts
during the write workload.

### 2.4 Mount-option cheatsheet (Linux, `xprtrdma`)

| Option | Effect |
| --- | --- |
| `rdma` | Selects `xprtrdma` transport. Equivalent to `proto=rdma`. |
| `port=20049` | RDMA-CM application port. Must match server `rdma-port`. |
| `rsize`, `wsize` | Per-op payload cap. Linux default is 1 MiB, max 1 MiB on `xprtrdma`. Set lower only if the fabric MTU demands it. |
| `vers=4.2` | NFS protocol version. RFC 8267 covers NFSv4-over-RPC-over-RDMA specifics. v3 also works. |
| `nconnect=N` | Multiple RDMA transports per mount; increases concurrency on a single server IP. Safe to use with `xprtrdma`. |
| `hard`,`intr` | Standard NFS retry semantics; unchanged by RDMA. |

Avoid `sec=krb5*` in the first bring-up — GSS-over-RDMA has worked for
years but it complicates failure diagnosis. Add it after the plain
mount is proven.

### 2.5 Fabric prerequisites

- IB fabric: a working subnet manager (OpenSM or UFM) and the client's
  HCA and server's HCA on the same partition. `ibping -s <lid>` from
  one to the other must succeed before RDMA mount is attempted.
- RoCEv2 fabric: lossless configuration (PFC on the storage priority or
  DCQCN with appropriate ECN marking). The mount will *work* on a
  lossy fabric — RDMA READ/WRITE will retransmit — but every drop
  turns into user-visible latency spikes.
- MTU: client, server, and every switch port along the path must agree
  on the IPoIB / RoCE MTU; `ip link show ib0`, `ip link show <roce_if>`.

## 3. Validation steps

1. Server `cat /proc/fs/nfsd/portlist` shows `rdma 20049`.
2. Client `mount | grep nfs-rdma` shows `proto=rdma`, `port=20049`.
3. `mountstats` output attached, with per-op Read/Write chunk counters
   non-zero after a load generator has run.
4. NIC RDMA counters (`mlnx_perf` or `ethtool -S`) show RDMA
   Write/Read ops, matching workload direction.
5. A short write-up that names the three chunk types (Read, Write,
   Reply) and the three RDMA message types (`RDMA_MSG`, `RDMA_NOMSG`,
   `RDMA_ERROR`) and gives one NFS operation that uses each chunk type.
6. (Optional but credit-worthy) an `ibdump` capture opened in Wireshark
   showing the `rpc-rdma` dissector in action.

## 4. Rubric / review checklist

| # | Criterion | Weight |
| - | --- | --- |
| R1 | Server and client correctly configured; mount succeeds with `proto=rdma`. | 15% |
| R2 | Learner can name the three chunk types and give one NFS operation that triggers each. | 20% |
| R3 | `mountstats` after I/O shows chunks being used, not just inline RPC. | 20% |
| R4 | Fabric prerequisites (SM running, partition, MTU) are explicitly listed with the command used to check each. | 15% |
| R5 | Correct understanding of what `tcpdump` can and cannot see for this transport. | 10% |
| R6 | Identifies at least one failure mode and how to diagnose it (e.g., mount hangs = QP never reaches RTS; verify with `rdma link`, `rdma resource`). | 10% |
| R7 | Walks RFC 8166 / RFC 8267 by section, not just quotes it. | 10% |

Pass bar: ≥ 70% total *and* R2, R3 both scored.

## 5. Common mistakes

- Mounting with `-o rdma` but without `port=20049`, so the mount goes
  to `2049/tcp` and silently falls back to TCP (the mount succeeds, no
  error is printed).
- Loading `rdma_cm` but not `svcrdma`/`xprtrdma`; the mount attempt
  returns `EPROTONOSUPPORT`.
- Attempting to `tcpdump -i ib0 port 20049` and concluding "nothing is
  happening" — the SEND for the RDMA header may appear, the actual
  data in chunks will not.
- Enabling NFS-over-RDMA on a shared, lossy RoCE fabric without PFC or
  DCQCN; the mount works in a quiet lab and drops throughput by an
  order of magnitude under load.
- Benchmarking with a single `dd` and inferring protocol behaviour from
  it; `dd` is single-threaded and will be inline-bound, not
  chunk-bound. Use `fio` with iodepth > 1 and `bs=1m` for a realistic
  chunk-driven workload.
- Confusing RPC-over-RDMA **v1** (RFC 8166) with any later successor
  work; for Linux and major filer vendors the shipping protocol is v1.
  If a v2 RFC supersedes 8166 in the future, re-check the inline
  threshold and chunk-format differences before carrying mount
  configurations forward.

## 6. References

- RFC 8166, *Remote Direct Memory Access Transport for Remote
  Procedure Call Version 1*:
  <https://www.rfc-editor.org/rfc/rfc8166>
- RFC 8167, *Bidirectional Remote Procedure Call on RPC-over-RDMA
  Transports*:
  <https://www.rfc-editor.org/rfc/rfc8167>
- RFC 8267, *Network File System (NFS) Upper-Layer Binding to RPC-over-RDMA
  Version 1*:
  <https://www.rfc-editor.org/rfc/rfc8267>
- RFC 5531, *RPC: Remote Procedure Call Protocol Specification Version 2*
  (base ONC RPC):
  <https://www.rfc-editor.org/rfc/rfc5531>
- Linux kernel documentation, `Documentation/filesystems/nfs/` and the
  `xprtrdma` / `svcrdma` modules.
- nfs-utils documentation for `nfs.conf [nfsd]` keys and
  `exportfs`: <https://linux-nfs.org/>

<!-- Source-policy note: the role-level approved sources (OWASP ML
Top 10, MITRE ATLAS, NIST AI RMF) do not substantively cover transport
protocols. IETF RFCs and the Linux kernel + nfs-utils documentation are
the authoritative references for this exercise. -->
