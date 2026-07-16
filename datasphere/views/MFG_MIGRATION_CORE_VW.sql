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
-- BOM_PRESENCE
-- Distinct MATNR+WERKS pairs with at least one BOM item line.
-- LEFT JOINed against the plant spine: a match → BOM_FLAG = 'Y'.
-- ─────────────────────────────────────────────────────────────
BOM_PRESENCE AS (
    SELECT DISTINCT
        UPPER(TRIM("Material_Number")) AS MATNR,
        UPPER(TRIM("Plant"))           AS WERKS
    FROM /* @PLACEHOLDER BOM_ITEMS */ "BOM_ITEMS"
    WHERE UPPER(TRIM("Material_Number")) <> ''
      AND UPPER(TRIM("Plant"))           <> ''
),

-- ─────────────────────────────────────────────────────────────
-- BOM_HEADER_FLAG
-- Materials that are a BOM header in at least one plant.
-- Used to compute IS_BOM_HEADER (R8_ORPHAN_MAKE rule).
-- ─────────────────────────────────────────────────────────────
BOM_HEADER_FLAG AS (
    SELECT DISTINCT
        UPPER(TRIM("Material_Number")) AS MATNR
    FROM /* @PLACEHOLDER BOM_ITEMS */ "BOM_ITEMS"
    WHERE UPPER(TRIM("Material_Number")) <> ''
      AND UPPER(TRIM("Plant"))           <> ''
),

-- ─────────────────────────────────────────────────────────────
-- BOM_VALID_PLANT_COUNT
-- For each MATNR: count of distinct non-excluded plants with a BOM.
-- Plant 5404 is excluded because it is an SAP-internal SPK source
-- plant that should not be considered as a valid issuing plant.
-- Used to derive HAS_OTHER_BOM_PLANTS (R7_SPK rule).
-- ─────────────────────────────────────────────────────────────
BOM_VALID_PLANT_COUNT AS (
    SELECT
        UPPER(TRIM("Material_Number")) AS MATNR,
        COUNT(DISTINCT UPPER(TRIM("Plant"))) AS VALID_PLANT_COUNT
    FROM /* @PLACEHOLDER BOM_ITEMS */ "BOM_ITEMS"
    WHERE UPPER(TRIM("Material_Number")) <> ''
      AND UPPER(TRIM("Plant"))           <> ''
      AND UPPER(TRIM("Plant"))           NOT IN ('5404')
    GROUP BY UPPER(TRIM("Material_Number"))
),

-- ─────────────────────────────────────────────────────────────
-- COMP_USAGE
-- How many BOM item lines reference each material as a component
-- within the same plant. Plant-scoped so that a material used only
-- in plant A does not suppress inactive/orphan flags in plant B.
-- COMP_COUNT = 0 in this plant → no downstream usage here.
-- Used by RS_INACT_PRICE, RS_INACT_MAKE, and R8_ORPHAN_MAKE.
-- ─────────────────────────────────────────────────────────────
COMP_USAGE AS (
    SELECT
        UPPER(TRIM("BOM_Component")) AS MATNR,
        UPPER(TRIM("Plant"))         AS WERKS,
        COUNT(*)                     AS COMP_COUNT
    FROM /* @PLACEHOLDER BOM_ITEMS */ "BOM_ITEMS"
    WHERE UPPER(TRIM("BOM_Component")) <> ''
      AND UPPER(TRIM("Plant"))         <> ''
    GROUP BY UPPER(TRIM("BOM_Component")), UPPER(TRIM("Plant"))
),

-- ─────────────────────────────────────────────────────────────
-- ROUTING_PRESENCE
-- Distinct MATNR+WERKS pairs with a routing / task list assignment.
-- LEFT JOINed against the plant spine: a match → ROUTING_FLAG = 'Y'.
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
-- VALUATION_EXACT
-- Best planned price per MATNR + valuation area (BWKEY).
-- The main join prefers the record where BWKEY = WERKS (direct
-- plant match). A fallback across all valuation areas is also
-- computed below for cases where BWKEY ≠ WERKS.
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

-- ─────────────────────────────────────────────────────────────
-- VALUATION_FALLBACK
-- Max planned price across all valuation areas for a material.
-- Only used when no VALUATION_EXACT record matches BWKEY = WERKS.
-- ─────────────────────────────────────────────────────────────
VALUATION_FALLBACK AS (
    SELECT
        MATNR,
        MAX(ZPLP1) AS ZPLP1
    FROM VALUATION_EXACT
    GROUP BY MATNR
),

-- ─────────────────────────────────────────────────────────────
-- PIR_PRICES
-- 3-way join: PIR_GENERAL → PIR_ORG → PIR_CONDITIONS.
-- Link key: SysRowID (GUID). Both sides are uppercased to
-- normalise casing differences between SAP export tabs.
-- In PIR_CONDITIONS the link key is stored in the column
-- "Legacy Number of Purchasing Info Record".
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
-- Main join. MAT_PLANT is the spine (one row per MATNR+WERKS).
-- All other models are LEFT JOINed so no plant records are lost.
-- Intermediate flags (IS_SOBSL_50, HAS_B_SOBSL, etc.) are
-- computed here so the final SELECT stays readable.
-- ─────────────────────────────────────────────────────────────
CORE AS (
    SELECT
        -- Identifiers
        UPPER(TRIM(P."CC_Product_Number"))                         AS MATNR,
        UPPER(TRIM(P."CC_Plant"))                                  AS WERKS,

        -- Material master dimension (from MARA equivalent)
        IFNULL(UPPER(TRIM(B."CC_Product_Type")), '')               AS MTART,

        -- Plant segment dimensions
        IFNULL(UPPER(TRIM(P."CC_Procurement_Type")), '')           AS BESKZ,
        IFNULL(UPPER(TRIM(P."CC_Special_Procurement_Type")), '')   AS SOBSL,
        IFNULL(UPPER(TRIM(P."CC_Production_Scheduling_Profi")), '') AS SFCPF,
        IFNULL(UPPER(TRIM(P."CC_Indicator_Bulk_Material")), '')    AS SCHGT,

        -- Planned price: exact plant match preferred, fallback to any valuation area
        IFNULL(VE.ZPLP1, IFNULL(VF.ZPLP1, 0))                    AS ZPLP1,

        -- PIR purchase price (0 when no PIR record exists for this MATNR+WERKS)
        IFNULL(PP.PIR_PRICE, 0)                                    AS PIR_PRICE,

        -- BOM and Routing presence at this exact MATNR+WERKS
        CASE WHEN BP.MATNR IS NOT NULL THEN 'Y' ELSE 'N' END      AS BOM_FLAG,
        CASE WHEN RP.MATNR IS NOT NULL THEN 'Y' ELSE 'N' END      AS ROUTING_FLAG,

        -- IS_BOM_HEADER: MATNR is a BOM header in at least one plant (used by R8)
        CASE WHEN BH.MATNR IS NOT NULL THEN 'Y' ELSE 'N' END      AS IS_BOM_HEADER,

        -- COMP_COUNT: how many BOM lines reference this MATNR as a component
        IFNULL(CU.COMP_COUNT, 0)                                   AS COMP_COUNT,

        -- IS_SOBSL_50: flags phantom assembly (SOBSL value = 50)
        CASE WHEN TRIM(P."CC_Special_Procurement_Type") = '50'
             THEN 1 ELSE 0 END                                     AS IS_SOBSL_50,

        -- HAS_B_SOBSL: SOBSL is a B-type Special Procurement Key (B0–B9)
        -- B0 → source plant 5400, B1 → 5401, …, B9 → 5409
        CASE WHEN UPPER(TRIM(P."CC_Special_Procurement_Type"))
                  IN ('B0','B1','B2','B3','B4','B5','B6','B7','B8','B9')
             THEN 1 ELSE 0 END                                     AS HAS_B_SOBSL,

        -- HAS_OTHER_BOM_PLANTS: MATNR has a BOM in at least one plant
        -- other than the current WERKS (and excluding plant 5404).
        -- Logic: valid plant count minus 1 if the current plant is itself valid and has a BOM.
        CASE
            WHEN IFNULL(BVPC.VALID_PLANT_COUNT, 0)
                   - CASE
                       WHEN BP.MATNR IS NOT NULL
                        AND UPPER(TRIM(P."CC_Plant")) NOT IN ('5404')
                       THEN 1
                       ELSE 0
                     END
                 > 0
            THEN 'Y'
            ELSE 'N'
        END                                                        AS HAS_OTHER_BOM_PLANTS,

        -- OTHER_BOM_PLANTS: comma-separated list of plants (≠ current WERKS, ≠ excluded 5404)
        -- where this MATNR has a BOM header. Only populated when HAS_OTHER_BOM_PLANTS = 'Y'.
        -- Shown in the Drilldown view to help the analyst identify the correct SPK source plant.
        (
            SELECT STRING_AGG(PL, ', ')
            FROM (
                SELECT DISTINCT UPPER(TRIM("Plant")) AS PL
                FROM /* @PLACEHOLDER BOM_ITEMS */ "BOM_ITEMS"
                WHERE UPPER(TRIM("Material_Number")) = UPPER(TRIM(P."CC_Product_Number"))
                  AND UPPER(TRIM("Plant"))           <> UPPER(TRIM(P."CC_Plant"))
                  AND UPPER(TRIM("Plant"))           NOT IN ('5404')
            )
        )                                                          AS OTHER_BOM_PLANTS

    FROM /* @PLACEHOLDER MAT_PLANT */ "MAT_PLANT" P

    -- Basic data → MTART
    LEFT JOIN /* @PLACEHOLDER MAT_BASIC */ "MAT_BASIC" B
           ON UPPER(TRIM(B."CC_Product_Number")) = UPPER(TRIM(P."CC_Product_Number"))

    -- BOM presence at this exact MATNR+WERKS
    LEFT JOIN BOM_PRESENCE BP
           ON  BP.MATNR = UPPER(TRIM(P."CC_Product_Number"))
           AND BP.WERKS = UPPER(TRIM(P."CC_Plant"))

    -- BOM header flag (MATNR has any BOM in any plant)
    LEFT JOIN BOM_HEADER_FLAG BH
           ON BH.MATNR = UPPER(TRIM(P."CC_Product_Number"))

    -- Valid (non-excluded) BOM plant count per MATNR
    LEFT JOIN BOM_VALID_PLANT_COUNT BVPC
           ON BVPC.MATNR = UPPER(TRIM(P."CC_Product_Number"))

    -- Component usage count (plant-scoped: only BOMs within the same plant)
    LEFT JOIN COMP_USAGE CU
           ON  CU.MATNR = UPPER(TRIM(P."CC_Product_Number"))
           AND CU.WERKS = UPPER(TRIM(P."CC_Plant"))

    -- Routing presence at this exact MATNR+WERKS
    LEFT JOIN ROUTING_PRESENCE RP
           ON  RP.MATNR = UPPER(TRIM(P."CC_Product_Number"))
           AND RP.WERKS = UPPER(TRIM(P."CC_Plant"))

    -- Valuation exact match (BWKEY = WERKS)
    LEFT JOIN VALUATION_EXACT VE
           ON  VE.MATNR = UPPER(TRIM(P."CC_Product_Number"))
           AND VE.BWKEY = UPPER(TRIM(P."CC_Plant"))

    -- Valuation fallback (best price across all valuation areas)
    LEFT JOIN VALUATION_FALLBACK VF
           ON VF.MATNR = UPPER(TRIM(P."CC_Product_Number"))

    -- PIR purchase price
    LEFT JOIN PIR_PRICES PP
           ON  PP.MATNR = UPPER(TRIM(P."CC_Product_Number"))
           AND PP.WERKS = UPPER(TRIM(P."CC_Plant"))

    WHERE UPPER(TRIM(P."CC_Product_Number")) <> ''
      AND UPPER(TRIM(P."CC_Plant"))           <> ''
)

-- ─────────────────────────────────────────────────────────────
-- FINAL SELECT
-- Applies all 11 validation rules as flag columns, then derives
-- the summary columns (SUSPECTED_INACTIVE, HAS_VIOLATION,
-- VIOLATION_COUNT, VIOLATION_CODES) used by the SAC story.
-- ─────────────────────────────────────────────────────────────
SELECT
    -- ── Identifiers & dimensions ──────────────────────────────
    MATNR,
    WERKS,
    MTART,
    BESKZ,
    SOBSL,
    SFCPF,
    SCHGT,
    ZPLP1,
    PIR_PRICE,

    -- ── Intermediate flags (useful for debugging in SAC) ──────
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

    -- ── Rule flags ────────────────────────────────────────────
    -- 1 = rule fires on this row, 0 = compliant or not applicable.
    --
    -- GROUP A — Missing production structure
    -- ─────────────────────────────────────────────────────────

    -- R1_BOTH: make/external non-phantom material — both BOM and Routing absent
    CASE WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 0
              AND BOM_FLAG = 'N' AND ROUTING_FLAG = 'N'
         THEN 1 ELSE 0 END AS R1_BOTH_FLAG,

    -- R1_BOM: make material — BOM absent, Routing present
    CASE WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 0
              AND BOM_FLAG = 'N' AND ROUTING_FLAG = 'Y'
         THEN 1 ELSE 0 END AS R1_BOM_FLAG,

    -- R1_Routing: make material — Routing absent, BOM present
    CASE WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 0
              AND BOM_FLAG = 'Y' AND ROUTING_FLAG = 'N'
         THEN 1 ELSE 0 END AS R1_ROUTING_FLAG,

    -- R2_BOM: phantom assembly (SOBSL=50) — BOM is mandatory
    CASE WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 1
              AND BOM_FLAG = 'N'
         THEN 1 ELSE 0 END AS R2_BOM_FLAG,

    -- R8_ORPHAN_MAKE: make material used as a component upstream
    -- but has no BOM in any plant — cost rollup will fail
    CASE WHEN BESKZ IN ('E','X')
              AND IS_BOM_HEADER = 'N'
              AND COMP_COUNT > 0
         THEN 1 ELSE 0 END AS R8_ORPHAN_MAKE_FLAG,

    -- GROUP B — Procurement / configuration mismatch
    -- ─────────────────────────────────────────────────────────

    -- R4_BESKZ: purchased/raw material (ZROH/ZPUR) — Procurement Type must be F
    CASE WHEN MTART IN ('ZROH','ZPUR') AND BESKZ <> 'F'
         THEN 1 ELSE 0 END AS R4_BESKZ_FLAG,

    -- R7_SPK: semi-finished (ZHLB) — SPK configuration issue
    --   Case A: already has a B-type SOBSL but BESKZ is still E or X
    --   Case B: no B-type SOBSL, BESKZ E/X, no local BOM, but BOM exists in another plant
    CASE WHEN MTART = 'ZHLB' AND IS_SOBSL_50 = 0 AND (
              (HAS_B_SOBSL = 1 AND BESKZ IN ('E','X'))
           OR (HAS_B_SOBSL = 0 AND BESKZ IN ('E','X')
               AND BOM_FLAG = 'N' AND HAS_OTHER_BOM_PLANTS = 'Y')
         )
         THEN 1 ELSE 0 END AS R7_SPK_FLAG,

    -- RB_SPK_MISS: semi-finished (ZHLB) with BESKZ=F but no B-type SPK defined
    -- A ZHLB is always produced somewhere; missing SPK = business gap
    CASE WHEN MTART = 'ZHLB' AND BESKZ = 'F' AND HAS_B_SOBSL = 0
         THEN 1 ELSE 0 END AS RB_SPK_MISS_FLAG,

    -- GROUP C — Price gap
    -- ─────────────────────────────────────────────────────────

    -- R5_PRICE: purchased/raw non-bulk material — no price found
    -- (neither a positive planned price nor a PIR purchase price)
    CASE WHEN MTART IN ('ZROH','ZPUR') AND SCHGT <> 'X'
              AND PIR_PRICE <= 0 AND ZPLP1 <= 0
         THEN 1 ELSE 0 END AS R5_PRICE_FLAG,

    -- GROUP D — Suspected inactive (signals, not hard failures)
    -- Rows that fire RS rules go into the yellow bucket and are
    -- excluded from the pass rate denominator.
    -- ─────────────────────────────────────────────────────────

    -- RS_INACT_PRICE: purchased/raw — no downstream usage and no price signal
    CASE WHEN MTART IN ('ZROH','ZPUR') AND SCHGT <> 'X'
              AND COMP_COUNT = 0
              AND PIR_PRICE <= 0 AND ZPLP1 <= 0
         THEN 1 ELSE 0 END AS RS_INACT_PRICE_FLAG,

    -- RS_INACT_MAKE: make/semi-finished — no downstream usage, no BOM, no Routing
    CASE WHEN MTART IN ('ZFRT','ZHLB')
              AND COMP_COUNT = 0
              AND BOM_FLAG = 'N' AND ROUTING_FLAG = 'N'
         THEN 1 ELSE 0 END AS RS_INACT_MAKE_FLAG,

    -- ── Summary columns ───────────────────────────────────────

    -- SUSPECTED_INACTIVE: row belongs to the yellow bucket.
    -- RS rules take priority and override any co-firing hard violations.
    CASE WHEN
          (MTART IN ('ZROH','ZPUR') AND SCHGT <> 'X'
            AND COMP_COUNT = 0 AND PIR_PRICE <= 0 AND ZPLP1 <= 0)
       OR (MTART IN ('ZFRT','ZHLB')
            AND COMP_COUNT = 0 AND BOM_FLAG = 'N' AND ROUTING_FLAG = 'N')
    THEN 1 ELSE 0 END AS SUSPECTED_INACTIVE,

    -- HAS_VIOLATION: row belongs to the red (non-compliant) bucket.
    -- At least one hard rule fires AND the row is not suspected inactive.
    CASE WHEN (
          CASE WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 0 AND BOM_FLAG = 'N' AND ROUTING_FLAG = 'N' THEN 1 ELSE 0 END
        + CASE WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 0 AND BOM_FLAG = 'N' AND ROUTING_FLAG = 'Y' THEN 1 ELSE 0 END
        + CASE WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 0 AND BOM_FLAG = 'Y' AND ROUTING_FLAG = 'N' THEN 1 ELSE 0 END
        + CASE WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 1 AND BOM_FLAG = 'N'                        THEN 1 ELSE 0 END
        + CASE WHEN BESKZ IN ('E','X') AND IS_BOM_HEADER = 'N' AND COMP_COUNT > 0                    THEN 1 ELSE 0 END
        + CASE WHEN MTART IN ('ZROH','ZPUR') AND BESKZ <> 'F'                                        THEN 1 ELSE 0 END
        + CASE WHEN MTART IN ('ZROH','ZPUR') AND SCHGT <> 'X' AND PIR_PRICE <= 0 AND ZPLP1 <= 0     THEN 1 ELSE 0 END
        + CASE WHEN MTART = 'ZHLB' AND IS_SOBSL_50 = 0 AND (
                    (HAS_B_SOBSL = 1 AND BESKZ IN ('E','X'))
                 OR (HAS_B_SOBSL = 0 AND BESKZ IN ('E','X') AND BOM_FLAG = 'N' AND HAS_OTHER_BOM_PLANTS = 'Y')
               )                                                                                      THEN 1 ELSE 0 END
        + CASE WHEN MTART = 'ZHLB' AND BESKZ = 'F' AND HAS_B_SOBSL = 0                              THEN 1 ELSE 0 END
    ) > 0
    AND NOT (
          (MTART IN ('ZROH','ZPUR') AND SCHGT <> 'X'
            AND COMP_COUNT = 0 AND PIR_PRICE <= 0 AND ZPLP1 <= 0)
       OR (MTART IN ('ZFRT','ZHLB')
            AND COMP_COUNT = 0 AND BOM_FLAG = 'N' AND ROUTING_FLAG = 'N')
    )
    THEN 1 ELSE 0 END AS HAS_VIOLATION,

    -- VIOLATION_COUNT: number of distinct hard rules that fired on this row
    (
          CASE WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 0 AND BOM_FLAG = 'N' AND ROUTING_FLAG = 'N' THEN 1 ELSE 0 END
        + CASE WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 0 AND BOM_FLAG = 'N' AND ROUTING_FLAG = 'Y' THEN 1 ELSE 0 END
        + CASE WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 0 AND BOM_FLAG = 'Y' AND ROUTING_FLAG = 'N' THEN 1 ELSE 0 END
        + CASE WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 1 AND BOM_FLAG = 'N'                        THEN 1 ELSE 0 END
        + CASE WHEN BESKZ IN ('E','X') AND IS_BOM_HEADER = 'N' AND COMP_COUNT > 0                    THEN 1 ELSE 0 END
        + CASE WHEN MTART IN ('ZROH','ZPUR') AND BESKZ <> 'F'                                        THEN 1 ELSE 0 END
        + CASE WHEN MTART IN ('ZROH','ZPUR') AND SCHGT <> 'X' AND PIR_PRICE <= 0 AND ZPLP1 <= 0     THEN 1 ELSE 0 END
        + CASE WHEN MTART = 'ZHLB' AND IS_SOBSL_50 = 0 AND (
                    (HAS_B_SOBSL = 1 AND BESKZ IN ('E','X'))
                 OR (HAS_B_SOBSL = 0 AND BESKZ IN ('E','X') AND BOM_FLAG = 'N' AND HAS_OTHER_BOM_PLANTS = 'Y')
               )                                                                                      THEN 1 ELSE 0 END
        + CASE WHEN MTART = 'ZHLB' AND BESKZ = 'F' AND HAS_B_SOBSL = 0                              THEN 1 ELSE 0 END
    ) AS VIOLATION_COUNT,

    -- VIOLATION_CODES: comma-separated list of fired hard rule codes.
    -- RS_INACT rules are intentionally excluded — use SUSPECTED_INACTIVE column instead.
    -- Empty string for compliant rows.
    RTRIM(
          CASE WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 0 AND BOM_FLAG = 'N' AND ROUTING_FLAG = 'N' THEN 'R1_BOTH,'      ELSE '' END
        ||CASE WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 0 AND BOM_FLAG = 'N' AND ROUTING_FLAG = 'Y' THEN 'R1_BOM,'       ELSE '' END
        ||CASE WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 0 AND BOM_FLAG = 'Y' AND ROUTING_FLAG = 'N' THEN 'R1_Routing,'   ELSE '' END
        ||CASE WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 1 AND BOM_FLAG = 'N'                        THEN 'R2_BOM,'       ELSE '' END
        ||CASE WHEN MTART IN ('ZROH','ZPUR') AND BESKZ <> 'F'                                        THEN 'R4_BESKZ,'     ELSE '' END
        ||CASE WHEN MTART IN ('ZROH','ZPUR') AND SCHGT <> 'X' AND PIR_PRICE <= 0 AND ZPLP1 <= 0     THEN 'R5_Price,'     ELSE '' END
        ||CASE WHEN MTART = 'ZHLB' AND IS_SOBSL_50 = 0 AND (
                    (HAS_B_SOBSL = 1 AND BESKZ IN ('E','X'))
                 OR (HAS_B_SOBSL = 0 AND BESKZ IN ('E','X') AND BOM_FLAG = 'N' AND HAS_OTHER_BOM_PLANTS = 'Y')
               )                                                                                      THEN 'R7_SPK,'       ELSE '' END
        ||CASE WHEN MTART = 'ZHLB' AND BESKZ = 'F' AND HAS_B_SOBSL = 0                              THEN 'RB_SPK_MISS,'  ELSE '' END
        ||CASE WHEN BESKZ IN ('E','X') AND IS_BOM_HEADER = 'N' AND COMP_COUNT > 0                    THEN 'R8_ORPHAN_MAKE,' ELSE '' END
    , ',') AS VIOLATION_CODES,

    -- ── RECOMMENDATION ────────────────────────────────────────
    -- Plain-language action for the analyst. Based on the highest-
    -- priority rule that fired (RS_INACT > R1_BOTH > R4 > R8 > …).
    -- Empty string for compliant rows.
    CASE
        -- Suspected inactive overrides hard violations
        WHEN MTART IN ('ZROH','ZPUR') AND SCHGT <> 'X'
             AND COMP_COUNT = 0 AND PIR_PRICE <= 0 AND ZPLP1 <= 0
            THEN 'Verify if material is still active. If not, flag for deletion (purchased material with no BOM usage and no price).'
        WHEN MTART IN ('ZFRT','ZHLB')
             AND COMP_COUNT = 0 AND BOM_FLAG = 'N' AND ROUTING_FLAG = 'N'
            THEN 'Verify if material is still active. If not, flag for deletion (make/semi-finished with no BOM usage, no BOM, and no Routing).'
        -- Hard violations in severity order
        WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 0 AND BOM_FLAG = 'N' AND ROUTING_FLAG = 'N'
            THEN 'Create both a BOM and a Routing for plant ' || WERKS || ' before migration.'
        WHEN MTART IN ('ZROH','ZPUR') AND BESKZ <> 'F'
            THEN 'Set Procurement Type (BESKZ) to F — External Procurement — in the MRP 2 view for plant ' || WERKS || '.'
        WHEN BESKZ IN ('E','X') AND IS_BOM_HEADER = 'N' AND COMP_COUNT > 0
            THEN 'Create a BOM for this material in at least one plant, or remove it from the assemblies that reference it as a component.'
        WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 0 AND BOM_FLAG = 'N' AND ROUTING_FLAG = 'Y'
            THEN 'Create a BOM for plant ' || WERKS || '.'
        WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 0 AND BOM_FLAG = 'Y' AND ROUTING_FLAG = 'N'
            THEN 'Create a Routing / Task List for plant ' || WERKS || '.'
        WHEN BESKZ IN ('E','X') AND IS_SOBSL_50 = 1 AND BOM_FLAG = 'N'
            THEN 'Create a BOM for this phantom assembly in plant ' || WERKS || '.'
        WHEN MTART = 'ZHLB' AND IS_SOBSL_50 = 0
             AND ((HAS_B_SOBSL = 1 AND BESKZ IN ('E','X'))
               OR (HAS_B_SOBSL = 0 AND BESKZ IN ('E','X') AND BOM_FLAG = 'N' AND HAS_OTHER_BOM_PLANTS = 'Y'))
            THEN 'Set Procurement Type to F and define a B-type Special Procurement Key (MRP 2 view). BOM exists in: '
                 || IFNULL(NULLIF(OTHER_BOM_PLANTS,''), 'see BOM data') || '.'
        WHEN MTART = 'ZHLB' AND BESKZ = 'F' AND HAS_B_SOBSL = 0
            THEN 'Define a B-type Special Procurement Key (B0–B9) pointing to the issuing plant, or confirm this material is produced locally and add a BOM in plant ' || WERKS || '.'
        WHEN MTART IN ('ZROH','ZPUR') AND SCHGT <> 'X' AND PIR_PRICE <= 0 AND ZPLP1 <= 0
            THEN 'Set a Planned Price in the Costing 1 view, or create a Purchase Info Record with a valid price for plant ' || WERKS || '.'
        ELSE ''
    END AS RECOMMENDATION

FROM CORE
