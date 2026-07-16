# Developer Setup Guide

Step-by-step instructions for deploying the MFG Migration Analyzer in SAP Datasphere + Embedded SAC.

---

## Step 1 — Replace placeholders in the SQL view

Open `views/MFG_MIGRATION_CORE_VW.sql` and search for `@PLACEHOLDER`. There are 8 tokens, each followed by a quoted model name to replace:

| Token | Replace the quoted name with |
|---|---|
| `@PLACEHOLDER MAT_PLANT` | Your MARC-equivalent model technical name |
| `@PLACEHOLDER MAT_BASIC` | Your MARA-equivalent model technical name |
| `@PLACEHOLDER MAT_VALUATION` | Your MBEW-equivalent model technical name |
| `@PLACEHOLDER BOM_ITEMS` | Your STPO-equivalent model technical name |
| `@PLACEHOLDER ROUTING` | Your MAPL-equivalent model technical name |
| `@PLACEHOLDER PIR_GENERAL` | Your PIR General model technical name |
| `@PLACEHOLDER PIR_ORG` | Your PIR Org model technical name |
| `@PLACEHOLDER PIR_CONDITIONS` | Your PIR Conditions model technical name |

Example — before:
```sql
FROM /* @PLACEHOLDER MAT_PLANT */ "MAT_PLANT" P
```

After:
```sql
FROM /* @PLACEHOLDER MAT_PLANT */ "CC_MARC_PLANT_DATA" P
```

Leave the comment in place — it documents intent and makes future placeholder searches easier.

---

## Step 2 — Create the SQL View in Data Builder

1. Open **SAP Datasphere → Data Builder**
2. Click **New → SQL View**
3. Paste the full content of `views/MFG_MIGRATION_CORE_VW.sql`
4. Set the technical name: `MFG_MIGRATION_CORE_VW`
5. Set the business name: `MFG Migration Core View`
6. Click **Validate** — fix any column name or type errors
7. Click **Deploy**

> If validation fails with a type error on `TO_DECIMAL(...)`, check that the source model stores the price field as a string. If it is already numeric, remove the `TO_DECIMAL(TRIM(...))` wrapper and reference the column directly.

---

## Step 3 — Create the Analytical Dataset

The Analytical Dataset sits on top of the SQL View and exposes measures and dimensions to SAC.

1. In Data Builder, click **New → Analytical Dataset**
2. Set source: `MFG_MIGRATION_CORE_VW`
3. Technical name: `MFG_MIGRATION_AD`

### Dimensions (attributes — no aggregation)

| Column | Label |
|---|---|
| `MATNR` | Material Number |
| `WERKS` | Plant |
| `MTART` | Material Type |
| `BESKZ` | Procurement Type |
| `SOBSL` | Special Procurement Type |
| `BOM_FLAG` | BOM Present |
| `ROUTING_FLAG` | Routing Present |
| `IS_BOM_HEADER` | Is BOM Header |
| `COMP_TIER` | Component Usage Tier |
| `HAS_VIOLATION` | Has Violation (0/1) |
| `SUSPECTED_INACTIVE` | Suspected Inactive (0/1) |
| `VIOLATION_CODES` | Violation Codes |
| `OTHER_BOM_PLANTS` | Other BOM Plants |
| `RECOMMENDATION` | Recommended Action |

### Measures (aggregated — use SUM or COUNT)

| Column | Label | Aggregation |
|---|---|---|
| `HAS_VIOLATION` | Non-Compliant Records | SUM |
| `SUSPECTED_INACTIVE` | Suspected Inactive Records | SUM |
| `VIOLATION_COUNT` | Total Violation Count | SUM |
| `R1_BOTH_FLAG` | R1 Both Missing | SUM |
| `R1_BOM_FLAG` | R1 BOM Missing | SUM |
| `R1_ROUTING_FLAG` | R1 Routing Missing | SUM |
| `R2_BOM_FLAG` | R2 BOM Missing (Phantom) | SUM |
| `R4_BESKZ_FLAG` | R4 Wrong Procurement Type | SUM |
| `R5_PRICE_FLAG` | R5 No Price | SUM |
| `R7_SPK_FLAG` | R7 SPK Config Issue | SUM |
| `RB_SPK_MISS_FLAG` | RB SPK Missing | SUM |
| `R8_ORPHAN_MAKE_FLAG` | R8 Orphan Make Material | SUM |
| `RS_INACT_PRICE_FLAG` | RS Inactive (Purchased) | SUM |
| `RS_INACT_MAKE_FLAG` | RS Inactive (Make) | SUM |
| `COMP_COUNT` | Component Usage Count | SUM |
| `ZPLP1` | Planned Price | MAX |
| `PIR_PRICE` | PIR Price | MAX |

> **Calculated measures — add manually:**
> - `Pass Rate (%)` = `(COUNT(*) - SUM(HAS_VIOLATION) - SUM(SUSPECTED_INACTIVE)) / (COUNT(*) - SUM(SUSPECTED_INACTIVE)) * 100`
> - `Unique Materials` = COUNT DISTINCT on `MATNR`. In the Analytical Dataset editor, add a new measure, set the aggregation type to **Count Distinct**, and select the `MATNR` column. This gives the number of distinct materials regardless of how many plants they appear in.

4. Click **Deploy**

---

## Step 4 — Create the Embedded SAC Story

Navigate to **SAP Datasphere → Stories** (or launch from SAC if connected). Create a new story with 4 pages, each using `MFG_MIGRATION_AD` as the data source.

---

### Page 1 · Overview

**KPI tiles (top row) — one tile per metric:**

| Tile | Value | Good direction |
|---|---|---|
| Total Records | COUNT(*) | — |
| Non-Compliant | SUM(HAS_VIOLATION) | Down ↓ |
| Suspected Inactive | SUM(SUSPECTED_INACTIVE) | Down ↓ |
| Clean Records | COUNT(*) − SUM(HAS_VIOLATION) − SUM(SUSPECTED_INACTIVE) | Up ↑ |
| Pass Rate | `Pass Rate (%)` calculated measure | Up ↑ |

**Charts (main area):**

- **Bar chart — Violations by Rule**: dimension = `VIOLATION_CODES` (or one series per rule flag), measure = SUM of each rule flag. Order by count descending. Colour each bar by rule group (A = red, B = orange, C = yellow, D = slate).
- **Donut / gauge — Compliance split**: 3 segments: Clean / Non-Compliant / Suspected Inactive using their respective SUM measures.
- **Bar chart — Pass Rate by BESKZ**: dimension = `BESKZ`, measure = `Pass Rate (%)`.

---

### Page 2 · By Plant

- **Bar chart — Pass Rate by Plant**: dimension = `WERKS`, measure = `Pass Rate (%)`. Sort ascending.
- **Stacked bar — Compliant vs Non-Compliant by Plant**: dimension = `WERKS`, two series: `Clean` and `HAS_VIOLATION`.
- **Cross-tab matrix — Plant × Rule**: rows = `WERKS`, columns = each rule flag column (R1_BOTH_FLAG … RB_SPK_MISS_FLAG), values = SUM. Apply threshold colouring (0 = green, >0 = red gradient).

---

### Page 3 · By Material Type

Same layout as Page 2 but swap `WERKS` → `MTART`.

- Pass Rate by Material Type
- Stacked bar by Material Type
- Cross-tab: Material Type × Rule

---

### Page 4 · Drilldown

- **Table widget** showing all columns from the view.
- **Filter bar** with input controls for: `WERKS` (Plant), `MTART` (Material Type), `BESKZ` (Procurement Type), `VIOLATION_CODES` (contains filter), `MATNR` (search).
- Sort default: `HAS_VIOLATION` descending, then `VIOLATION_COUNT` descending.
- Optional: add a **threshold rule** to the `HAS_VIOLATION` column to colour non-compliant rows red and suspected-inactive rows amber.

> Cross-page filters: linking a Plant bar click on Page 2 to filter Page 4 is possible via SAC's linked analysis feature. Configure this after building all 4 pages.

---

## Notes for the developer

**Column name quoting**: HANA SQL requires double quotes around column names that contain spaces or mixed case. All such columns in the view are already quoted. Do not remove the quotes.

**NULL handling**: All dimension columns in the CORE CTE are wrapped in `IFNULL(..., '')` so downstream CASE expressions never see NULL. If you add new rules, follow this pattern.

**Excluded plant 5404**: This is hardcoded in `BOM_VALID_PLANT_COUNT`. If the set of excluded plants changes, update the `NOT IN ('5404')` clause in that CTE.

**PIR data optional**: If PIR tables are not yet populated in Datasphere, the LEFT JOINs in the `PIR_PRICES` CTE will return no rows and `PIR_PRICE` will be 0 for all records. This means R5_PRICE_FLAG will fire on any purchased material without a planned price, which is correct conservative behaviour.
