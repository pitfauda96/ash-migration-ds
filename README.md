# MFG Migration Analyzer — SAP Datasphere / SAC

S/4HANA manufacturing migration readiness dashboard, translated from the standalone HTML tool into a Datasphere + Embedded SAC architecture.

> **New to this tool?** Start with the [Functional Specification](FUNCTIONAL_SPEC.md) —
> it explains what each rule checks in plain terms and flags every setting that was
> tailored to the original customer and must be re-configured for a new project.

---

## Architecture

```
┌─────────────────────────────────────────────────────────────────────┐
│                         SAP DATASPHERE                              │
│                                                                     │
│  ┌──────────────────────── Data Builder ──────────────────────────┐ │
│  │                                                                │ │
│  │  Source Models  (Remote Tables or Local Tables — see SETUP.md) │ │
│  │                                                                │ │
│  │  MAT_PLANT   MAT_BASIC   MAT_VALUATION   BOM_ITEMS   ROUTING  │ │
│  │  PIR_GENERAL   PIR_ORG   PIR_CONDITIONS                       │ │
│  │         │           │           │              │          │    │ │
│  │         └───────────┴───────────┴──────────────┴──────────┘   │ │
│  │                               │                               │ │
│  │                               ▼                               │ │
│  │          ┌────────────────────────────────────────┐           │ │
│  │          │        MFG_MIGRATION_CORE_VW            │           │ │
│  │          │              (SQL View)                 │           │ │
│  │          │  • Joins all 8 source models            │           │ │
│  │          │  • Computes BOM / Routing / PIR flags   │           │ │
│  │          │  • Applies 11 validation rules          │           │ │
│  │          │  • Outputs VIOLATION_CODES string       │           │ │
│  │          │  • HAS_VIOLATION / SUSPECTED_INACTIVE   │           │ │
│  │          └────────────────────┬───────────────────┘           │ │
│  │                               │                               │ │
│  │          ┌────────────────────▼───────────────────┐           │ │
│  │          │         MFG_MIGRATION_AD                │           │ │
│  │          │         (Analytical Dataset)            │           │ │
│  │          │  Measures : total, violations, clean,   │           │ │
│  │          │             pass rate, rule counts      │           │ │
│  │          │  Dimensions: Plant, MatType, BESKZ,     │           │ │
│  │          │              Rule, Compliance bucket     │           │ │
│  │          └────────────────────┬───────────────────┘           │ │
│  └───────────────────────────────┼────────────────────────────────┘ │
└──────────────────────────────────┼─────────────────────────────────┘
                                   │  Live connection
┌──────────────────────────────────▼─────────────────────────────────┐
│                     Embedded SAC Story                              │
│                                                                     │
│  Page 1 · Overview      KPIs, rule violation breakdown, gauge       │
│  Page 2 · By Plant      Pass rate bars, Plant × Rule matrix         │
│  Page 3 · By Mat. Type  Pass rate bars, MatType × Rule matrix       │
│  Page 4 · Drilldown     Filterable detail table (all violations)    │
└─────────────────────────────────────────────────────────────────────┘
```

---

## Repository structure

```
mfg-migration-ds/
├── README.md                          ← you are here
├── FUNCTIONAL_SPEC.md                 ← what the rules mean + what to re-configure
├── datasphere/
│   ├── views/
│   │   └── MFG_MIGRATION_CORE_VW.sql  ← main SQL view (join + rules engine)
│   └── SETUP.md                       ← step-by-step developer guide
```

---

## Source model → field mapping

| Model placeholder | SAP equivalent | Key fields used |
|---|---|---|
| `MAT_PLANT` | MARC | `CC_Product_Number`, `CC_Plant`, `CC_Procurement_Type`, `CC_Special_Procurement_Type`, `CC_Production_Scheduling_Profi`, `CC_Indicator_Bulk_Material` |
| `MAT_BASIC` | MARA | `CC_Product_Number`, `CC_Product_Type` |
| `MAT_VALUATION` | MBEW | `CC_Product_Number`, `CC_Valuation_Area`, `CC_Planned_Price_1` |
| `BOM_ITEMS` | STPO | `Material_Number`, `Plant`, `BOM_Component` |
| `ROUTING` | MAPL | `Material Number`, `Material Plant` |
| `PIR_GENERAL` | PIR General tab | `PartNum`, `SysRowID` |
| `PIR_ORG` | PIR Org tab | `SysRowID`, `CC_Plant` |
| `PIR_CONDITIONS` | PIR Conditions tab | `Legacy Number of Purchasing Info Record`, `Amount` |

---

## Rule reference

| Rule code | Group | Description |
|---|---|---|
| `R1_BOTH` | A — Structure | Make material: BOM and Routing both absent |
| `R1_BOM` | A — Structure | Make material: BOM absent, Routing present |
| `R1_Routing` | A — Structure | Make material: Routing absent, BOM present |
| `R2_BOM` | A — Structure | Phantom assembly (SOBSL=50): BOM mandatory |
| `R8_ORPHAN_MAKE` | A — Structure | Make material used as component but has no BOM in any plant |
| `R4_BESKZ` | B — Config | Purchased material (ZROH/ZPUR): Procurement Type must be F |
| `R7_SPK` | B — Config | Semi-finished (ZHLB): Special Procurement Key misconfigured |
| `RB_SPK_MISS` | B — Config | Semi-finished (ZHLB): BESKZ=F but no B-type SPK defined |
| `R5_Price` | C — Price | Purchased material: no planned price and no PIR price |
| `RS_INACT_PRICE` | D — Inactive | Suspected inactive purchased material (no usage, no price) |
| `RS_INACT_MAKE` | D — Inactive | Suspected inactive make/semi-finished (no usage, no BOM, no routing) |

> **Group D rules are signals, not hard failures.** Rows that fire RS_INACT rules are placed in a separate "Suspected Inactive" bucket and excluded from the pass rate calculation.
