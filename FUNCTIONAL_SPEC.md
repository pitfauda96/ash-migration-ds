# Functional Specification — MFG Migration Analyzer

**Audience:** solution architect picking this tool up for a new project
**Purpose:** explain, in plain functional terms, what the tool checks and why

> ⚙️ Anything marked **⚙️ CUSTOMER-SPECIFIC** was tailored to the original client's
> configuration. Assume it is wrong for your project until you confirm it.
> A consolidated list is in [Section 6](#6-️-what-to-re-configure-for-a-new-customer).

---

## 1. What the tool does

Before a manufacturing migration to S/4HANA, master data has to be internally
consistent. A material that is flagged as *made in-house* needs a Bill of Material
and a Routing. A material that is flagged as *bought* needs a price. If those pieces
don't line up, production orders won't cost, MRP won't plan, and the cutover fails —
usually loudly, at the worst possible time.

This tool reads the master data as-is and answers one question per material-plant
combination: **is this record ready to migrate, and if not, what exactly is wrong?**

It applies 11 checks and produces one row per **material × plant**. Each row gets a
verdict, a list of which checks failed, and a recommended corrective action.

**Important:** the tool never changes data. It is a read-only readiness report.

---

## 2. The data it reads

Eight source objects, all standard SAP master data:

| Source | SAP table | What it contributes |
|---|---|---|
| Material — plant view | MARC | Procurement type, special procurement key, bulk indicator |
| Material — basic view | MARA | Material type |
| Material — valuation | MBEW | Planned price |
| BOM items | STPO | Which materials have a BOM, and what goes into them |
| Routing assignments | MAPL | Which materials have a routing |
| Purchase Info Record — general | EINA-equivalent | Links the PIR to a material |
| Purchase Info Record — org | EINE-equivalent | Links the PIR to a plant |
| Purchase Info Record — conditions | A017-equivalent | The purchase price |

The three PIR objects are joined into a single "does this material have a purchase
price in this plant" answer.

---

## 3. The four concepts the rules are built on

Almost every rule is a combination of these four ideas.

**① How is the material supposed to be supplied?**
The *procurement type* (`BESKZ`) says: made in-house (`E`), bought externally (`F`),
or both (`X`). This is the single most important field in the tool.

**② Is it supplied in an unusual way?**
The *special procurement key* (`SOBSL`) overrides or refines the procurement type —
for example "this is a phantom assembly" or "this is transferred from another plant".

**③ Does the production structure exist?**
Does the material have a **BOM** in this plant? Does it have a **Routing** in this
plant? Together these are what a production order is built from.

**④ Is the material actually used?**
How many times does this material appear as a *component* in other materials' BOMs,
**within this same plant**? Zero usage is a strong hint the material is dormant.

---

## 4. The rules

### Group A — Missing production structure
*"You said you make this. Show me how."*

| Rule | Fires when | Why it matters |
|---|---|---|
| **R1 — Both missing** | Material is made in-house, and it has **neither** a BOM nor a Routing in this plant | Cannot be produced or costed at all |
| **R1 — BOM missing** | Made in-house, has a Routing but **no BOM** | The steps are defined but not the materials |
| **R1 — Routing missing** | Made in-house, has a BOM but **no Routing** | The materials are defined but not the steps |
| **R2 — Phantom without BOM** | Material is flagged as a **phantom assembly** but has no BOM | A phantom exists only to explode into its components. With no BOM there is nothing to explode — the demand silently disappears |
| **R8 — Orphan make material** | Material is made in-house, is **used as a component** somewhere in this plant, but has **no BOM in any plant** | Something consumes it, but nothing describes how it is produced. A dead end in the BOM structure |

> **Phantom assemblies are exempt from R1.** A phantom is a grouping device, not a
> real production step, so it legitimately has no routing. R2 covers it instead.

### Group B — Procurement configuration contradictions
*"Your settings disagree with each other."*

| Rule | Fires when | Why it matters |
|---|---|---|
| **R4 — Wrong procurement type** | A **purchased** material type is not set to external procurement (`F`) | The material type says "we buy this", the MRP setting says otherwise. MRP will try to produce it |
| **R7 — SPK contradiction** | A **semi-finished** material is set to *make in-house*, **and** either:<br>• it has a stock-transfer SPK pointing at another plant, **or**<br>• it has no BOM here but a BOM exists in another plant | Both cases describe the same real-world situation: this plant doesn't actually produce it, it receives it from a sister plant. The settings should say so |
| **RB — SPK missing** | A **semi-finished** material is set to *external procurement* but has **no stock-transfer SPK** | It's flagged as coming from outside, but nothing says where from. Either a vendor is missing or the SPK is |

> ⚙️ **CUSTOMER-SPECIFIC — the SPK convention.** In this client's system, special
> procurement keys **B0 through B9** mean "stock transfer from plant 5400 through
> 5409 respectively". SPKs are freely configurable customising (transaction `OMD9`) —
> another client will use different codes, and the letter `B` carries no standard
> meaning. **You must remap this.**

### Group C — Missing price
*"You said you buy this. What does it cost?"*

| Rule | Fires when | Why it matters |
|---|---|---|
| **R5 — No price** | A **purchased**, non-bulk material has **neither** a planned price **nor** a purchase info record price | Standard cost estimates fail. Every assembly containing this material inherits the failure |

> **Bulk materials are exempt.** Bulk material (glue, lubricant, fasteners) is
> consumed at cost centre level and deliberately carries no material-level price.

### Group D — Suspected inactive
*"This looks like it isn't used any more."*

These are **not errors** — they are candidates for exclusion from the migration.

| Rule | Fires when | Reading |
|---|---|---|
| **RS — Inactive purchased** | Purchased, non-bulk, **no usage as a component**, and **no price** | Nothing consumes it and nobody priced it. Likely obsolete |
| **RS — Inactive make** | Semi-finished or finished, **no usage as a component**, **no BOM**, **no Routing** | An empty shell — nothing produces it and nothing consumes it |

---

## 5. How the results are combined

### Rule priority
A row can technically fail several checks at once. One override applies:

> **If a row is Suspected Inactive, it is *only* Suspected Inactive.**

The reasoning is practical. A dormant material will naturally fail the structural
checks — it has no BOM, no routing, no price, precisely because nobody maintains it
any more. Reporting those as defects would flood the correction list with work that
should never be done. Deciding "is this material still alive?" comes first; if the
answer is no, the material is deleted or excluded and the other findings are moot.

Every other row can carry multiple violations, and all of them are listed.

### The three buckets
Every material-plant record lands in exactly one:

| Bucket | Meaning | Action |
|---|---|---|
| **Clean** | Passed all checks | Migrate as-is |
| **Non-compliant** | Failed one or more hard checks | Fix before cutover |
| **Suspected inactive** | Matched a Group D signal | Business decision: keep or delete |

### Pass rate
```
Pass Rate = Clean ÷ (Clean + Non-compliant)
```

**Suspected-inactive records are excluded from both sides of the ratio.** They are
pending a business decision, not a data defect, so counting them as failures would
understate genuine progress and mask whether correction work is actually landing.

### Recommendation
Each non-compliant row gets one plain-language corrective action, naming the plant.
Where multiple rules fired, the recommendation addresses the **most fundamental**
issue first — fixing that one often clears the others. The priority order is:

1. Confirm whether the material is still active *(Group D)*
2. Missing BOM **and** Routing *(R1 Both — nothing exists yet)*
3. Wrong procurement type *(R4 — a single field, high impact)*
4. Orphan make material *(R8 — structural dead end)*
5. Individual missing BOM or Routing
6. SPK configuration
7. Missing price

---

## 6. ⚙️ What to re-configure for a new customer

This is the checklist. Everything below was set for the original client and is
**not** portable.

| # | What | Current value | How to re-derive it |
|---|---|---|---|
| 1 | **Material types** | `ZROH`, `ZPUR` treated as *purchased*<br>`ZHLB` as *semi-finished*<br>`ZFRT` as *finished* | Custom (`Z`) types. Standard SAP equivalents are `ROH`, `HALB`, `FERT`, `HAWA`. Get the client's list from table **T134** and reclassify each into purchased / semi-finished / finished |
| 2 | **Stock-transfer SPK codes** | `B0`–`B9` | Read the client's SPK configuration (**OMD9** / table **T460A**). Identify which keys have procurement type `F` + special procurement `U` (stock transfer). The letter and numbering will differ |
| 3 | **SPK → source plant mapping** | `B0`→5400 … `B9`→5409 | From the same config table — each transfer SPK names its issuing plant |
| 4 | **Excluded plant** | Plant `5404` is ignored when deciding whether a BOM "exists elsewhere" | Client-specific. Usually a virtual, planning-only, or decommissioned plant. Ask the client which plants are not real production sites |
| 5 | **Phantom SPK value** | `50` | `50` is the widespread convention but is *configurable*, not fixed by SAP. Verify in the client's SPK config |
| 6 | **Component usage tiers** | Low 1–5 · Medium 6–20 · High 21+ | Arbitrary thresholds used only to prioritise correction effort. Tune to the client's BOM depth and volume |
| 7 | **Source field names** | `CC_`-prefixed columns | Came from the original extraction tool. Remap to whatever your source models expose — see the mapping table in [README.md](README.md) |
| 8 | **Price source priority** | Planned Price 1, falling back across valuation areas; PIR price as alternative | Confirm the client actually uses Planned Price 1 rather than standard or moving average price, and whether multiple valuation areas per plant are in play |

### Also worth reviewing

- **Bulk material exemption (R5, RS_INACT_PRICE)** — correct for standard SAP bulk
  handling, but confirm the client genuinely uses the bulk indicator rather than a
  custom convention.
- **Procurement type values `E` / `F` / `X`** — these *are* SAP standard and fixed.
  Safe to keep.
- **Production Scheduling Profile (`SFCPF`)** — read by the view and exposed as an
  output column, but **not used by any rule**. It was included for reporting only.
  Drop it if your project has no use for it.

---

## 7. Extending the tool

To add a rule:

1. Add a `CASE WHEN … THEN 1 ELSE 0 END` flag in the `RULES` CTE of
   [MFG_MIGRATION_CORE_VW.sql](datasphere/views/MFG_MIGRATION_CORE_VW.sql)
2. Add the flag to the final `SELECT`
3. If it's a hard violation, add it to the `HAS_VIOLATION` and `VIOLATION_COUNT`
   sums and to the `VIOLATION_CODES` string
4. Add a recommendation branch at the appropriate priority position
5. Expose it as a `SUM` measure in the Analytical Dataset — see
   [SETUP.md](datasphere/SETUP.md)

The rules are deliberately independent of each other. Adding one cannot change the
behaviour of an existing one, with the single exception of the Group D priority
override described in Section 5.
