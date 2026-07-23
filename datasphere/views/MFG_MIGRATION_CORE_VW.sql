-- ============================================================
-- MFG_MIGRATION_CORE_VW
-- S/4HANA Migration Analyzer — Core Analytical View
--
-- Joins all 8 source models, computes derived flags, and applies
-- the 11 migration validation rules. Output: one row per
-- MATNR × WERKS (material-plant combination).
--
-- HOW TO USE
--   1. Search for @PLACEHOLDER and replace each model name with
--      the actual technical name in your Datasphere space.
--   2. Paste the full SQL into a new SQL View in Data Builder.
--   3. Expose as an Analytical Dataset — see datasphere/SETUP.md.
--
-- PERFORMANCE NOTES
--   1. MAT_PLANT_NORM   — normalises UPPER/TRIM once on the spine;
--                         all join ON clauses use clean aliases.
--   2. BOM_SCAN         — single pass over BOM_ITEMS; all four
--                         BOM-derived CTEs read from it (no repeat scans).
--   3. BOM_VALID_PLANTS — pre-aggregates OTHER_BOM_PLANTS per MATNR,
--                         eliminating the correlated subquery per row.
--   4. RULES CTE        — evaluates each of the 11 rule flags exactly
--                         once; VIOLATION_COUNT / HAS_VIOLATION /
--                         VIOLATION_CODES / RECOMMENDATION all read
--                         from pre-computed flag columns.
-- ============================================================

-- ── PLACEHOLDER REFERENCE ────────────────────────────────────
-- Search "@PLACEHOLDER <TOKEN>" and replace the quoted name
-- immediately after it with your real Datasphere model name.
--
--   @PLACEHOLDER MAT_PLANT        MARC-equivalent  (join spine — plant segment)
--   @PLACEHOLDER MAT_BASIC        MARA-equivalent  (basic data — provides MTART)
--   @PLACEHOLDER MAT_VALUATION    MBEW-equivalent  (valuation — provides planned price)
--   @PLACEHOLDER BOM_ITEMS        STPO-equivalent  (BOM item lines)
--   @PLACEHOLDER ROUTING          MAPL-equivalent  (task list / routing assignments)
--   @PLACEHOLDER PIR_GENERAL      PIR General tab  (PartNum + SysRowID)
--   @PLACEHOLDER PIR_ORG          PIR Org tab      (SysRowID + CC_Plant)
--   @PLACEHOLDER PIR_CONDITIONS   PIR Conditions   (Legacy Number + Amount)
-- ─────────────────────────────────────────────────────────────

WITH

-- ─────────────────────────────────────────────────────────────
-- MAT_PLANT_NORM
-- Normalise the plant spine once. Downstream joins reference
-- P.MATNR / P.WERKS directly — no UPPER(TRIM()) in ON clauses.
-- ─────────────────────────────────────────────────────────────
MAT_PLANT_NORM AS (
    SELECT
        UPPER(TRIM("CC_Product_Number"))                           AS MATNR,
        UPPER(TRIM("CC_Plant"))                                    AS WERKS,
        IFNULL(UPPER(TRIM("CC_Procurement_Type")), '')             AS BESKZ,
        IFNULL(UPPER(TRIM("CC_Special_Procurement_Type")), '')     AS SOBSL,
        IFNULL(UPPER(TRIM("CC_Production_Scheduling_Profi")), '')  AS SFCPF,
        IFNULL(UPPER(TRIM("CC_Indicator_Bulk_Material")), '')      AS SCHGT
    FROM /* @PLACEHOLDER MAT_PLANT */ "MAT_PLANT"
    WHERE UPPER(TRIM("CC_Product_Number")) <> ''
      AND UPPER(TRIM("CC_Plant"))           <> ''
),

-- ─────────────────────────────────────────────────────────────
-- BOM_SCAN
-- Single pass over BOM_ITEMS. All four BOM-derived CTEs below
-- are built from this result — the source table is read once.
-- ─────────────────────────────────────────────────────────────
BOM_SCAN AS (
    SELECT
        UPPER(TRIM("Material_Number")) AS MATNR,
        UPPER(TRIM("Plant"))           AS WERKS,
        UPPER(TRIM("BOM_Component"))   AS COMP_MATNR
    FROM /* @PLACEHOLDER BOM_ITEMS */ "BOM_ITEMS"
    WHERE UPPER(TRIM("Material_Number")) <> ''
      AND UPPER(TRIM("Plant"))           <> ''
),

-- ─────────────────────────────────────────────────────────────
-- BOM_PRESENCE  (derived — no extra table scan)
-- Distinct MATNR+WERKS pairs with at least one BOM item line.
-- ─────────────────────────────────────────────────────────────
BOM_PRESENCE AS (
    SELECT DISTINCT MATNR, WERKS
    FROM BOM_SCAN
),

-- ─────────────────────────────────────────────────────────────
-- BOM_HEADER_FLAG  (derived — no extra table scan)
-- Materials that are a BOM header in at least one plant.
-- Used to compute IS_BOM_HEADER (R8_ORPHAN_MAKE rule).
-- ─────────────────────────────────────────────────────────────
BOM_HEADER_FLAG AS (
    SELECT DISTINCT MATNR
    FROM BOM_PRESENCE
),

-- ─────────────────────────────────────────────────────────────
-- BOM_VALID_PLANTS  (derived — no extra table scan)
-- Per MATNR: count of valid (non-excluded) plants with a BOM,
-- plus a concatenated list of those plants.
-- Plant 5404 is excluded (SAP-internal SPK source plant).
-- ALL_BOM_PLANTS may include the current WERKS — accounted for
-- in the HAS_OTHER_BOM_PLANTS logic in CORE.
-- ─────────────────────────────────────────────────────────────
BOM_VALID_PLANTS AS (
    SELECT
        MATNR,
        COUNT(*)                AS VALID_PLANT_COUNT,
        STRING_AGG(WERKS, ', ') AS ALL_BOM_PLANTS
    FROM (
        SELECT DISTINCT MATNR, WERKS
        FROM BOM_SCAN
        WHERE WERKS NOT IN ('5404')
    )
    GROUP BY MATNR
),

-- ─────────────────────────────────────────────────────────────
-- COMP_USAGE  (derived — no extra table scan)
-- Plant-scoped component usage count: how many BOM lines in a
-- given plant reference each material as a component.
-- COMP_COUNT = 0 in this plant → no downstream usage here.
-- Used by RS_INACT_PRICE, RS_INACT_MAKE, and R8_ORPHAN_MAKE.
-- ─────────────────────────────────────────────────────────────
COMP_USAGE AS (
    SELECT
        COMP_MATNR AS MATNR,
        WERKS,
        COUNT(*)   AS COMP_COUNT
    FROM BOM_SCAN
    WHERE COMP_MATNR <> ''
    GROUP BY COMP_MATNR, WERKS
),

-- ─────────────────────────────────────────────────────────────
-- ROUTING_PRESENCE
-- Distinct MATNR+WERKS pairs with a routing / task list.
-- Note: column names use a space separator (SAP MAPL export format).
-- ─────────────────────────────────────────────────────────────
ROUTING_PRESENCE AS (
    SELECT DISTINCT
        UPPER(TRIM("Material Number")) AS MATNR,
        UPPER(TRIM("Material Plant"))  AS WERKS
    FROM /* @PLACEHOLDER ROUTING */ "ROUTING"
    WHERE UPPER(TRIM("Material Number")) <> ''
      AND UPPER(TRIM("Material Plant"))  <> ''
),

-- ─────────────────────────────────────────────────────────────
-- VALUATION_EXACT / VALUATION_FALLBACK
-- Best planned price per MATNR+BWKEY; fallback across all areas.
-- ─────────────────────────────────────────────────────────────
VALUATION_EXACT AS (
    SELECT
        UPPER(TRIM("CC_Product_Number")) AS MATNR,
        UPPER(TRIM("CC_Valuation_Area")) AS BWKEY,
        MAX(
            CASE
                WHEN "CC_Planned_Price_1" IS NOT NULL
                 AND TRIM("CC_Planned_Price_1") <> ''
                THEN TO_DECIMAL(TRIM("CC_Planned_Price_1"), 18, 4)
                ELSE 0
            END
        ) AS ZPLP1
    FROM /* @PLACEHOLDER MAT_VALUATION */ "MAT_VALUATION"
    WHERE UPPER(TRIM("CC_Product_Number")) <> ''
    GROUP BY
        UPPER(TRIM("CC_Product_Number")),
        UPPER(TRIM("CC_Valuation_Area"))
),

VALUATION_FALLBACK AS (
    SELECT MATNR, MAX(ZPLP1) AS ZPLP1
    FROM VALUATION_EXACT
    GROUP BY MATNR
),

-- ─────────────────────────────────────────────────────────────
-- PIR_PRICES
-- 3-way join: PIR_GENERAL → PIR_ORG → PIR_CONDITIONS.
-- Link key: SysRowID (GUID), uppercased to normalise export casing.
-- Result: maximum purchase price per MATNR + WERKS.
-- ─────────────────────────────────────────────────────────────
PIR_PRICES AS (
    SELECT
        UPPER(TRIM(G."PartNum"))  AS MATNR,
        UPPER(TRIM(O."CC_Plant")) AS WERKS,
        MAX(
            CASE
                WHEN C."Amount" IS NOT NULL AND TRIM(C."Amount") <> ''
                THEN TO_DECIMAL(TRIM(C."Amount"), 18, 4)
                ELSE 0
            END
        ) AS PIR_PRICE
    FROM       /* @PLACEHOLDER PIR_GENERAL    */ "PIR_GENERAL"    G
    INNER JOIN /* @PLACEHOLDER PIR_ORG        */ "PIR_ORG"        O
            ON UPPER(TRIM(G."SysRowID"))
             = UPPER(TRIM(O."SysRowID"))
    INNER JOIN /* @PLACEHOLDER PIR_CONDITIONS */ "PIR_CONDITIONS" C
            ON UPPER(TRIM(G."SysRowID"))
             = UPPER(TRIM(C."Legacy Number of Purchasing Info Record"))
    WHERE UPPER(TRIM(G."PartNum"))  <> ''
      AND UPPER(TRIM(O."CC_Plant")) <> ''
    GROUP BY
        UPPER(TRIM(G."PartNum")),
        UPPER(TRIM(O."CC_Plant"))
),

-- ─────────────────────────────────────────────────────────────
-- CORE
-- Main join on the normalised plant spine.
-- All ON clauses use pre-normalised keys — no functions on join keys.
-- ─────────────────────────────────────────────────────────────
CORE AS (
    SELECT
        P.MATNR,
        P.WERKS,
        P.BESKZ,
        P.SOBSL,
        P.SFCPF,
        P.SCHGT,

        IFNULL(UPPER(TRIM(B."CC_Product_Type")), '') AS MTART,

        IFNULL(VE.ZPLP1, IFNULL(VF.ZPLP1, 0))      AS ZPLP1,
        IFNULL(PP.PIR_PRICE, 0)                      AS PIR_PRICE,

        CASE WHEN BP.MATNR IS NOT NULL THEN 'Y' ELSE 'N' END AS BOM_FLAG,
        CASE WHEN RP.MATNR IS NOT NULL THEN 'Y' ELSE 'N' END AS ROUTING_FLAG,
        CASE WHEN BH.MATNR IS NOT NULL THEN 'Y' ELSE 'N' END AS IS_BOM_HEADER,

        IFNULL(CU.COMP_COUNT, 0) AS COMP_COUNT,

        -- SOBSL-derived flags computed once here
        CASE WHEN P.SOBSL = '50'
             THEN 1 ELSE 0 END AS IS_SOBSL_50,
        CASE WHEN P.SOBSL IN ('B0','B1','B2','B3','B4','B5','B6','B7','B8','B9')
             THEN 1 ELSE 0 END AS HAS_B_SOBSL,

        -- HAS_OTHER_BOM_PLANTS: valid plant count minus 1 if current plant
        -- is itself valid and has a BOM (avoids counting it as "other")
        CASE
            WHEN IFNULL(BVP.VALID_PLANT_COUNT, 0)
                   - CASE WHEN BP.MATNR IS NOT NULL
                               AND P.WERKS NOT IN ('5404')
                          THEN 1 ELSE 0 END
                 > 0
            THEN 'Y' ELSE 'N'
        END AS HAS_OTHER_BOM_PLANTS,

        -- Pre-aggregated plant list (may include current plant)
        BVP.ALL_BOM_PLANTS AS OTHER_BOM_PLANTS

    FROM MAT_PLANT_NORM P

    LEFT JOIN /* @PLACEHOLDER MAT_BASIC */ "MAT_BASIC" B
           ON UPPER(TRIM(B."CC_Product_Number")) = P.MATNR

    LEFT JOIN BOM_PRESENCE BP
           ON BP.MATNR = P.MATNR AND BP.WERKS = P.WERKS

    LEFT JOIN BOM_HEADER_FLAG BH
           ON BH.MATNR = P.MATNR

    LEFT JOIN BOM_VALID_PLANTS BVP
           ON BVP.MATNR = P.MATNR

    LEFT JOIN COMP_USAGE CU
           ON CU.MATNR = P.MATNR AND CU.WERKS = P.WERKS

    LEFT JOIN ROUTING_PRESENCE RP
           ON RP.MATNR = P.MATNR AND RP.WERKS = P.WERKS

    LEFT JOIN VALUATION_EXACT VE
           ON VE.MATNR = P.MATNR AND VE.BWKEY = P.WERKS

    LEFT JOIN VALUATION_FALLBACK VF
           ON VF.MATNR = P.MATNR

    LEFT JOIN PIR_PRICES PP
           ON PP.MATNR = P.MATNR AND PP.WERKS = P.WERKS
),

-- ─────────────────────────────────────────────────────────────
-- RULES
-- Evaluates each of the 11 rule flags exactly once.
-- The final SELECT reads flag columns directly — no rule condition
-- is re-evaluated for VIOLATION_COUNT, HAS_VIOLATION, etc.
-- ─────────────────────────────────────────────────────────────
RULES AS (
    SELECT
        *,

        -- GROUP A — Missing production structure
        CASE WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 0
                  AND BOM_FLAG = 'N' AND ROUTING_FLAG = 'N'         THEN 1 ELSE 0 END AS R1_BOTH_FLAG,
        CASE WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 0
                  AND BOM_FLAG = 'N' AND ROUTING_FLAG = 'Y'         THEN 1 ELSE 0 END AS R1_BOM_FLAG,
        CASE WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 0
                  AND BOM_FLAG = 'Y' AND ROUTING_FLAG = 'N'         THEN 1 ELSE 0 END AS R1_ROUTING_FLAG,
        CASE WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 1
                  AND BOM_FLAG = 'N'                                 THEN 1 ELSE 0 END AS R2_BOM_FLAG,
        CASE WHEN BESKZ IN ('E','X')
                  AND IS_BOM_HEADER = 'N' AND COMP_COUNT > 0        THEN 1 ELSE 0 END AS R8_ORPHAN_MAKE_FLAG,

        -- GROUP B — Procurement / configuration
        CASE WHEN MTART IN ('ZROH','ZPUR') AND BESKZ <> 'F'        THEN 1 ELSE 0 END AS R4_BESKZ_FLAG,
        CASE WHEN MTART = 'ZHLB' AND IS_SOBSL_50 = 0 AND (
                  (HAS_B_SOBSL = 1 AND BESKZ IN ('E','X'))
               OR (HAS_B_SOBSL = 0 AND BESKZ IN ('E','X')
                   AND BOM_FLAG = 'N' AND HAS_OTHER_BOM_PLANTS = 'Y')
             )                                                       THEN 1 ELSE 0 END AS R7_SPK_FLAG,
        CASE WHEN MTART = 'ZHLB'
                  AND BESKZ = 'F' AND HAS_B_SOBSL = 0              THEN 1 ELSE 0 END AS RB_SPK_MISS_FLAG,

        -- GROUP C — Price gap
        CASE WHEN MTART IN ('ZROH','ZPUR') AND SCHGT <> 'X'
                  AND PIR_PRICE <= 0 AND ZPLP1 <= 0                 THEN 1 ELSE 0 END AS R5_PRICE_FLAG,

        -- GROUP D — Suspected inactive
        CASE WHEN MTART IN ('ZROH','ZPUR') AND SCHGT <> 'X'
                  AND COMP_COUNT = 0 AND PIR_PRICE <= 0 AND ZPLP1 <= 0 THEN 1 ELSE 0 END AS RS_INACT_PRICE_FLAG,
        CASE WHEN MTART IN ('ZFRT','ZHLB')
                  AND COMP_COUNT = 0 AND BOM_FLAG = 'N' AND ROUTING_FLAG = 'N' THEN 1 ELSE 0 END AS RS_INACT_MAKE_FLAG

    FROM CORE
)

-- ─────────────────────────────────────────────────────────────
-- FINAL SELECT
-- Reads pre-computed flags from RULES.
-- Summary columns use simple arithmetic — no rule re-evaluation.
-- ─────────────────────────────────────────────────────────────
SELECT
    MATNR,
    WERKS,
    MTART,
    BESKZ,
    SOBSL,
    SFCPF,
    SCHGT,
    ZPLP1,
    PIR_PRICE,

    BOM_FLAG,
    ROUTING_FLAG,
    IS_BOM_HEADER,
    COMP_COUNT,
    CASE
        WHEN COMP_COUNT = 0   THEN 'Not a component'
        WHEN COMP_COUNT <= 5  THEN 'Low (1-5)'
        WHEN COMP_COUNT <= 20 THEN 'Medium (6-20)'
        ELSE 'High (21+)'
    END AS COMP_TIER,
    IS_SOBSL_50,
    HAS_B_SOBSL,
    HAS_OTHER_BOM_PLANTS,
    OTHER_BOM_PLANTS,

    -- Rule flags
    R1_BOTH_FLAG,
    R1_BOM_FLAG,
    R1_ROUTING_FLAG,
    R2_BOM_FLAG,
    R4_BESKZ_FLAG,
    R5_PRICE_FLAG,
    R7_SPK_FLAG,
    RB_SPK_MISS_FLAG,
    R8_ORPHAN_MAKE_FLAG,
    RS_INACT_PRICE_FLAG,
    RS_INACT_MAKE_FLAG,

    -- SUSPECTED_INACTIVE: RS rules take priority over hard violations
    CASE WHEN RS_INACT_PRICE_FLAG = 1 OR RS_INACT_MAKE_FLAG = 1
         THEN 1 ELSE 0 END AS SUSPECTED_INACTIVE,

    -- HAS_VIOLATION: hard rule fires AND row is not suspected inactive
    CASE
        WHEN RS_INACT_PRICE_FLAG = 1 OR RS_INACT_MAKE_FLAG = 1 THEN 0
        WHEN (R1_BOTH_FLAG + R1_BOM_FLAG + R1_ROUTING_FLAG + R2_BOM_FLAG
            + R4_BESKZ_FLAG + R5_PRICE_FLAG + R7_SPK_FLAG
            + RB_SPK_MISS_FLAG + R8_ORPHAN_MAKE_FLAG) > 0 THEN 1
        ELSE 0
    END AS HAS_VIOLATION,

    -- VIOLATION_COUNT: simple sum of pre-computed flags
    R1_BOTH_FLAG + R1_BOM_FLAG + R1_ROUTING_FLAG + R2_BOM_FLAG
    + R4_BESKZ_FLAG + R5_PRICE_FLAG + R7_SPK_FLAG
    + RB_SPK_MISS_FLAG + R8_ORPHAN_MAKE_FLAG AS VIOLATION_COUNT,

    -- VIOLATION_CODES: reads from flag columns — no condition re-evaluation
    RTRIM(
        CASE WHEN R1_BOTH_FLAG        = 1 THEN 'R1_BOTH,'        ELSE '' END ||
        CASE WHEN R1_BOM_FLAG         = 1 THEN 'R1_BOM,'         ELSE '' END ||
        CASE WHEN R1_ROUTING_FLAG     = 1 THEN 'R1_Routing,'     ELSE '' END ||
        CASE WHEN R2_BOM_FLAG         = 1 THEN 'R2_BOM,'         ELSE '' END ||
        CASE WHEN R4_BESKZ_FLAG       = 1 THEN 'R4_BESKZ,'       ELSE '' END ||
        CASE WHEN R5_PRICE_FLAG       = 1 THEN 'R5_Price,'       ELSE '' END ||
        CASE WHEN R7_SPK_FLAG         = 1 THEN 'R7_SPK,'         ELSE '' END ||
        CASE WHEN RB_SPK_MISS_FLAG    = 1 THEN 'RB_SPK_MISS,'    ELSE '' END ||
        CASE WHEN R8_ORPHAN_MAKE_FLAG = 1 THEN 'R8_ORPHAN_MAKE,' ELSE '' END
    , ',') AS VIOLATION_CODES,

    -- RECOMMENDATION: priority-ordered action text, reads from flags
    CASE
        WHEN RS_INACT_PRICE_FLAG = 1 THEN 'Verify if material is still active. If not, flag for deletion (purchased material with no BOM usage and no price).'
        WHEN RS_INACT_MAKE_FLAG  = 1 THEN 'Verify if material is still active. If not, flag for deletion (make/semi-finished with no BOM usage, no BOM, and no Routing).'
        WHEN R1_BOTH_FLAG        = 1 THEN 'Create both a BOM and a Routing for plant ' || WERKS || ' before migration.'
        WHEN R4_BESKZ_FLAG       = 1 THEN 'Set Procurement Type (BESKZ) to F — External Procurement — in the MRP 2 view for plant ' || WERKS || '.'
        WHEN R8_ORPHAN_MAKE_FLAG = 1 THEN 'Create a BOM for this material in at least one plant, or remove it from the assemblies that reference it as a component.'
        WHEN R1_BOM_FLAG         = 1 THEN 'Create a BOM for plant ' || WERKS || '.'
        WHEN R1_ROUTING_FLAG     = 1 THEN 'Create a Routing / Task List for plant ' || WERKS || '.'
        WHEN R2_BOM_FLAG         = 1 THEN 'Create a BOM for this phantom assembly in plant ' || WERKS || '.'
        WHEN R7_SPK_FLAG         = 1 THEN 'Set Procurement Type to F and define a B-type Special Procurement Key (MRP 2 view). BOM exists in: ' || IFNULL(NULLIF(OTHER_BOM_PLANTS, ''), 'see BOM data') || '.'
        WHEN RB_SPK_MISS_FLAG    = 1 THEN 'Define a B-type Special Procurement Key (B0-B9) pointing to the issuing plant, or confirm this material is produced locally and add a BOM in plant ' || WERKS || '.'
        WHEN R5_PRICE_FLAG       = 1 THEN 'Set a Planned Price in the Costing 1 view, or create a Purchase Info Record with a valid price for plant ' || WERKS || '.'
        ELSE ''
    END AS RECOMMENDATION

FROM RULES
