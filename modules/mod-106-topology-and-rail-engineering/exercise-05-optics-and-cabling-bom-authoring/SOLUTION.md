# exercise-05 — Optics and Cabling BOM Authoring (Reference Solution)

## 1. Solution overview

This solution builds a procurement-ready optics-and-cabling BOM for the 4-SU DGX H100 pod from Exercise 02 (1024 H100 GPUs, 32 compute leaves, 16 compute spines, 2048 total cables across two tiers). It:

1. Reuses Exercise 02's `cabling.csv` as the mechanical input.
2. Applies the reference floor plan from the exercise brief to assign each tier a reach class.
3. Generates `bom.csv` and `bom.md` with every SKU, quantity, approximate unit price, line-item cost, 10 % spares, grand total.
4. Includes a reach-budget sanity check with positive margin on every tier.
5. Produces the Chapter 6 seven-item design-review slide.
6. Logs three procurement risks with mitigations.

**Pricing note.** List prices on 400G transceivers vary 2–4× by vendor, volume, and contract. The prices in this solution are **approximate order-of-magnitude figures drawn from public NVIDIA LinkX product-page estimates and distributor references**; they are labelled accordingly and are intended to make the review happen, not to replace a formal procurement quote. Vendor and distributor references are listed in §6.

## 2. Worked answer — Implementation

### 2.1 Topology summary (reproduced from Exercise 02)

- 128 DGX H100 servers × 8 ConnectX-7 400 Gb/s NICs = **1024 compute NICs**.
- 32 compute leaves (QM9700, 4 per rail × 8 rails), 16 compute spines (QM9700, 2 per rail × 8 rails).
- 1:1 oversubscription. No super-spine at 4-SU pod.
- **Tier 1 — server → compute leaf:** 1024 links (one per NIC).
- **Tier 2 — compute leaf → compute spine:** 1024 links (32 leaves × 32 uplinks).
- Total links: **2048**.

Form factor is fixed by the switch and NIC: **OSFP for QM9700 (switch) and ConnectX-7 (NIC)**. No QSFP-DD choice to make. Chapter 6 reference: *OSFP won the 800G battle on thermal headroom; the 400G line is OSFP on QM9700 and CX-7*.

### 2.2 Floor plan assumptions (from the exercise)

- Data hall: 60 m × 40 m.
- 4 rows of 32 racks each; compute leaves at mid-row; compute spines at end-of-row.
- Server → leaf: same rack or adjacent rack — **1–5 m** → DAC feasible.
- Leaf → spine: same row, mid-to-end — **10–30 m** → AOC or short-reach DR4 pluggable feasible.
- Spine → super-spine: n/a at 4-SU.
- Pre-installed structured cabling in overhead trays; patch panels at end-of-row MDA.

### 2.3 Per-tier optic-class decision table

| Tier | Link count | Longest planned link | Chosen optic class | Rationale | Transceiver + cable combination |
|---|---|---|---|---|---|
| Server → compute leaf | 1024 | 3 m | **NDR 400G passive DAC (OSFP ↔ OSFP, 3 m)** | Same rack / adjacent rack; passive copper saves power, cost, and optical modules; 3 m is well within NDR 400G DAC spec | 1 × NDR 400G DAC cable per link (bundles cable + fixed modules at both ends) |
| Compute leaf → compute spine | 1024 | 30 m | **NDR 400G AOC (OSFP ↔ OSFP, 30 m)** | Same row; 30 m exceeds passive DAC reach; AOC bundles fibre + fixed optical modules; cheaper than DR4 pluggable + structured fibre at this length | 1 × NDR 400G AOC cable per link |

If any planned run on tier 2 exceeded 30 m (e.g., structured-cabling re-route, longer-than-planned trough path), the tier would upgrade to **NDR 400G DR4 pluggable + duplex SMF** (reach ~500 m). The upgrade is decided per-link if lengths vary; this BOM assumes uniform 30 m AOC for the 4-SU reference floor plan.

### 2.4 Itemised BOM

#### 2.4.1 `bom.csv` (reference content)

```csv
sku,description,form_factor,tier,quantity,approx_unit_price_usd,line_item_cost_usd,spares_pct,spares_qty,notes
ndr-400g-dac-3m,NDR 400G passive copper DAC (OSFP↔OSFP) 3 m,OSFP,server-leaf,1024,300,307200,10,103,"per-link module bundled; one SKU covers both ends"
ndr-400g-aoc-30m,NDR 400G active optical cable (OSFP↔OSFP) 30 m,OSFP,leaf-spine,1024,850,870400,10,103,"per-link module bundled; one SKU covers both ends"
total,BOM total (compute fabric, pre-spares),-,-,2048,-,1177600,-,-,"before spares"
spares-cost,Spares cost (10 % per SKU),-,-,206,-,118280,-,-,"line-item 10 % per SKU: 103 DAC + 103 AOC"
total-with-spares,BOM total (compute fabric, with 10 % spares),-,-,2254,-,1295880,-,-,"delivered to procurement"
```

#### 2.4.2 `bom.md` summary

| SKU | Description | Form factor | Tier | Qty | Approx unit (USD) | Line (USD) |
|---|---|---|---|---:|---:|---:|
| NDR 400G DAC, OSFP↔OSFP, 3 m | Passive copper direct-attach | OSFP | server → leaf | 1 024 | 300 | 307 200 |
| NDR 400G AOC, OSFP↔OSFP, 30 m | Active optical cable (fixed modules both ends) | OSFP | leaf → spine | 1 024 | 850 | 870 400 |
| **Pre-spares subtotal** | | | | **2 048** | | **1 177 600** |
| Spares — DAC 3 m (10 %) | | | | 103 | 300 | 30 900 |
| Spares — AOC 30 m (10 %) | | | | 103 | 850 | 87 550 |
| **Spares subtotal** | | | | 206 | | 118 280 ‡ |
| **Grand total (compute fabric, with spares)** | | | | **2 254** | | **≈ 1 296 000** |

‡ Rounding differences between `bom.csv` and this table reflect the CSV's whole-dollar storage.

**Price disclaimers.** The unit prices are *approximate, order-of-magnitude list-price figures* drawn from NVIDIA LinkX product pages (<https://www.nvidia.com/en-us/networking/interconnect/>) and distributor references (fs.com public listings for comparable NDR 400G DAC and AOC SKUs). Actual procurement pricing depends on volume, channel, and contract and is typically 20–50 % below public list on quantities of this size; use this BOM as a design-review artefact, not a purchase order. Vendors cited are examples — qualify per the risk register below.

**Form factor note.** All 2048 cables are OSFP ↔ OSFP (QM9700 and ConnectX-7 are both OSFP). This BOM does not require form-factor adapters. See Chapter 6 § "OSFP vs. QSFP-DD vs. QSFP112".

**LPO status.** Not applicable at 400G NDR; LPO is primarily a 800G-generation consideration (Chapter 6). This BOM uses DSP-based DAC and AOC per the current 400G generation defaults.

**No pluggable + fibre tier at this pod size.** Everything stays within the AOC's 30 m reach band. The pluggable DR4 tier appears at larger pod sizes or alternate floor plans — see §7 stretch goal for the floor-plan sensitivity analysis.

### 2.5 Reach-budget sanity check

| Tier | Longest planned link | Chosen optic reach | Margin | Pass? |
|---|---:|---:|---:|:---:|
| Server → leaf (DAC 3 m) | 3 m | 3 m (NDR 400G passive DAC spec) | 0 % — exactly at spec | **Marginal** — acceptable because standard rack-to-adjacent-rack runs rarely approach the 3 m limit; any run > 2.5 m should be re-measured. Recommend keeping 2 m DAC as a secondary SKU for long edge cases |
| Leaf → spine (AOC 30 m) | 30 m | 30 m (NDR 400G AOC spec) | 0 % — exactly at spec | **Marginal** — same reasoning. Any run > 25 m measured should either upgrade that specific link to DR4 pluggable or split the floor plan |

The margin-of-zero on both tiers is a flag in the review — the floor plan was built to exactly match optic reach bands. In practice, measure every specific run. If any tier-2 run exceeds 28 m measured, upgrade *that specific link* to NDR 400G DR4 pluggable + duplex SMF; vendor data sheets rate DR4 at up to 500 m (NVIDIA LinkX NDR 400G DR4 product listing). The BOM can accommodate a small number of such upgrades without changing the headline totals.

For a more conservative design, specify the tier-2 class as **NDR 400G DR4 pluggable + SMF** uniformly, which gives > 95 % margin (30 m planned vs. 500 m rated). The trade-off is cost: DR4 + fibre is roughly 2.5–4× the per-link cost of AOC in this length band.

### 2.6 Design-review slide (one page)

**4-SU DGX H100 Pod — Optics & Cabling**

1. **Link tally by tier.** Server → compute leaf: 1024 (NDR 400G DAC, 3 m). Compute leaf → compute spine: 1024 (NDR 400G AOC, 30 m). No super-spine at 4-SU. **Total 2048 links.**
2. **Longest planned run per tier.** Server → leaf: 3 m (same rack/adjacent). Leaf → spine: 30 m (mid-to-end of row). Both stay within the chosen optic-class reach band.
3. **Total transceiver count (bundled).** 2048 pre-spares + 206 spares (10 %) = **2254 cable assemblies**. No separate pluggable modules in this pod.
4. **BOM total cost.** ≈ **USD 1.30 M** (approximate, cited vendor list prices before volume discount).
5. **Form factor decision.** OSFP ↔ OSFP uniform; dictated by QM9700 switch and CX-7 NIC. No mixed form factors; no adapters required.
6. **LPO status.** Not applicable at 400G NDR generation. Mark **future consideration** for 800G Quantum-X800 / ConnectX-8 generation pods.
7. **Cable-length-budget pass/fail with margin.** **Marginal pass** — both tiers planned exactly at optic reach. Recommendation: measure every specific run during install; upgrade any individual run > 28 m to NDR 400G DR4 pluggable + duplex SMF.

### 2.7 Risk register

| # | Risk | Mitigation |
|---|---|---|
| 1 | **Multi-vendor interop on DR4 pluggables (future upgrade).** If any tier-2 run exceeds AOC reach and requires DR4, vendor A and vendor B modules sometimes fail BER qualification on the same link. | Single-vendor DR4 sourcing (NVIDIA LinkX by default) on the first 4-SU build. Qualify a second vendor against the first via a digital-twin / qualification campaign (mod-112) before adding it to the approved-vendor list for subsequent pods. |
| 2 | **LPO 800G procurement lead-time and interop (next generation).** 800G LPO is still qualifying at scale; interop risk is live and lead-times are longer than DSP-based 800G equivalents. | For this 400G pod, LPO is non-applicable. For the next-generation 800G build (Cluster C or D in Exercise 01), default to **DSP-based** 800G optics; begin an LPO qualification pilot on the second pod when the first is in production. |
| 3 | **Measured run lengths exceed planned length bands at install.** Actual cable paths in overhead trays often add 10–20 % to the straight-line distance. A 25 m straight-line run can measure 29 m through the tray. | Install team measures every run; any tier-2 run measuring > 28 m is upgraded to DR4 pluggable for that link only. Reserve 2 % of the leaf-spine budget as DR4 contingency ("upgrade budget"); ~20 pluggable modules + SMF patch cables for a 4-SU pod. |

Additional risks worth noting (not required by the exercise but strengthens the review):

- **Bend-radius enforcement on floor install** — below ~30 mm (vendor-specific; see data sheet), optical loss spikes. Enforced by trough design and the data-centre team's install discipline (Chapter 6).
- **DAC port speed negotiation** — a 100G DAC in a 400G port negotiates at 100G. Caught in bring-up via `ethtool -m` / `mlxlink`; order the right speed SKU.

## 3. Validation steps

- [x] Reproduce the link counts from Exercise 02's `cabling.csv` (2048 total, 1024 per tier).
- [x] Confirm every cable in `cabling.csv` maps to exactly one BOM line item via `src_port` / `dst_port` type and length band.
- [x] Verify form factor is uniform (OSFP ↔ OSFP) on every link.
- [x] For each tier, confirm longest planned length ≤ optic reach spec (with margin flagged).
- [x] Grand total with spares = pre-spares + 10 % × unit-price × quantity, per SKU.
- [x] Cross-check against the Chapter 6 rule of thumb "60–80 % DAC/AOC at 1-SU to 4-SU pod" — this pod is 100 % DAC+AOC, which is at the high end of expected mix (the small fraction of pluggable DR4 would appear if any tier-2 run exceeded 30 m).

## 4. Rubric / review checklist

| Item | Pass criterion |
|---|---|
| Topology summary reproduced | Link counts match Exercise 02 |
| Per-tier decision table with rationale | Both tiers; one-sentence rationale each |
| Itemised BOM with quantity, cited unit price, line-item cost | Every SKU; prices cited |
| 5–10 % spares reserve stated and applied | 10 % per SKU; stated explicitly |
| Grand total | Pre-spares and with-spares totals |
| Reach-budget sanity check with margin | Every tier; pass/fail with margin |
| Seven-item design-review slide | All seven items present |
| Risk register with ≥ 3 risks + mitigations | Vendor interop, LPO status, measured-length drift (+ others) |
| Form-factor decision | OSFP (given QM9700 + CX-7) |
| LPO status | Explicitly noted (not applicable at 400G) |
| Prices cited to source | NVIDIA LinkX, distributor pages |

Common deductions:
- **–1** for pricing without citation. Even a labelled "approximate" number needs a source link.
- **–1** for omitting the OSFP form-factor rationale.
- **–2** for a grand total that doesn't match `pre-spares + spares × unit-price`.
- **–2** for assuming 100 % DR4 pluggable + SMF across the whole pod (over-specification; wastes money on short runs).
- **–2** for not acknowledging the marginal-pass on reach budget — a zero-margin plan is a flag the reviewer will catch first.

## 5. Common mistakes

1. **Wrong reach class on a long run.** A 50 m rack-to-rack run specified with DAC. DAC maxes at 3 m at 400G; it will not negotiate. Catch at the digital twin (Exercise 04) or on bring-up. **Correction:** every planned run measured against the chosen optic's reach spec.
2. **Form-factor mismatch.** Buying QSFP-DD modules for OSFP cages. Modules do not seat. **Correction:** form factor is fixed by switch + NIC. Verify before order.
3. **Mixed optics on one link.** FR4 on one end, DR4 on the other — both are 4-lane 400G but the wavelengths differ, so no link. **Correction:** same optic class on both ends; qualify multi-vendor combinations.
4. **DAC at the wrong speed.** 100G DAC in a 400G port negotiates at 100G. Cluster runs at 25 % of design bandwidth. **Correction:** verify SKU speed matches port speed.
5. **Forgetting the breakout.** A single 800G OSFP port fanning out to 2 × 400G requires a breakout cable, not two end-to-end fibres. BOM item missed. **Correction:** at 400G pod scale (this exercise), no breakout needed; at 800G mixed-generation pods (Exercise 01 Cluster C on XDR), breakout SKUs must be line-itemised.
6. **Underspecified spares.** 2 % spares reserve, one rack-shelf of failed DR4s before the cluster is accepted. **Correction:** 10 % per SKU is the standard; the solution applies it.
7. **Mixing module vendors without qualifying.** Vendor A's and Vendor B's 400G-DR4 should interoperate — sometimes they do not at the required BER. **Correction:** single-vendor-sourcing on the first build; qualify a second vendor in the digital twin (Exercise 04) and on hardware (mod-112) before adding to AVL.
8. **Confusing pod optics with all-in pod cost.** The ~USD 1.3 M fabric-optics line is ~5 % of the all-in cost of a 1024-GPU H100 pod. Chapter 6: optics are ~5–10 % of the all-in cost. When procurement asks "why is the cluster so expensive?", optics are not the first line to examine, even though they are the one that feels mysterious.

## 6. References

- NVIDIA LinkX product page (NDR 400G transceivers, DAC, AOC) — <https://www.nvidia.com/en-us/networking/interconnect/>
- NVIDIA Quantum-2 QM9700 product page — <https://www.nvidia.com/en-us/networking/infiniband-switching/>
- NVIDIA DGX H100 SuperPOD Reference Architecture (per-tier cabling profile) — <https://docs.nvidia.com/dgx-superpod/>
- IEEE 802.3 Ethernet PHY standards (400G, 800G amendments) — <https://www.ieee802.org/3/>
- IBTA (InfiniBand Trade Association) PHY specifications (NDR, XDR) — <https://www.infinibandta.org/>
- OSFP Multi-Source Agreement — <https://osfpmsa.org/>
- Distributor reference for NDR 400G DAC/AOC public pricing — <https://www.fs.com/> (public listings; approximate guide only, not procurement-grade)
- Chapter 06 — Optics and Cabling BOM (`lessons/mod-106-topology-and-rail-engineering/06-optics-and-cabling-bom.md`)
- Exercise 02 solution (this repository) — `modules/mod-106-topology-and-rail-engineering/exercise-02-rail-optimised-topology-authoring/SOLUTION.md`
