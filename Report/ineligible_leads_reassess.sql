WITH lead_cte AS (
    SELECT
        l.id AS lead_id,
        cs.entity_id,
        cs.entity,
        l.account_num,
        l.status AS lead_status,
        l.close_reason,
        cs.id AS cust_stmt_id,
        cs.acc_number,
        cs.alt_acc_num,
        cs.status AS cust_stmt_status,
        cs.country_code,
        cs.acc_prvdr_code,

        ROW_NUMBER() OVER (
            PARTITION BY cs.alt_acc_num
            ORDER BY l.id DESC
        ) AS rn

    FROM leads l
    JOIN customer_statements cs
        ON cs.entity_id = l.id
        AND cs.entity = 'lead'
    WHERE l.status = '25_ineligible'
      AND cs.acc_prvdr_code = 'UMTN'
      AND l.is_removed = 0
      AND cs.is_removed = 0
      AND cs.country_code = 'UGA'
      AND l.type = 'kyc'
      AND DATEDIFF(CURDATE(), l.lead_date) > 10
),

-- Retain only the latest lead for each alternate account numberUFLW-110467-2463558 _
latest_lead_cte AS (
    SELECT *
    FROM lead_cte
    WHERE rn = 1
),

commission_totals AS (
    SELECT
        cc.alt_acc_num,

        COALESCE(
            MAX(CASE WHEN cc.month = '202610' THEN cc.holder_name END),
            MAX(CASE WHEN cc.month = '202609' THEN cc.holder_name END),
            MAX(CASE WHEN cc.month = '202608' THEN cc.holder_name END)
        ) AS agent_name,

        MAX(CASE WHEN cc.month = '202608' THEN cc.commission END) AS commission_202608,
        MAX(CASE WHEN cc.month = '202609' THEN cc.commission END) AS commission_202609,
        MAX(CASE WHEN cc.month = '202610' THEN cc.commission END) AS commission_202610

    FROM cust_commissions cc
    WHERE cc.month IN ('202608', '202609', '202610')
      AND EXISTS (
          SELECT 1
          FROM latest_lead_cte l
          WHERE l.alt_acc_num = cc.alt_acc_num
      )
    GROUP BY cc.alt_acc_num
    HAVING commission_202608 IS NOT NULL
       AND commission_202609 IS NOT NULL
       AND commission_202610 IS NOT NULL
),

commission_average AS (
    SELECT
        ct.*,
        CAST(
            (
                ct.commission_202608 +
                ct.commission_202609 +
                ct.commission_202610
            ) / 3 AS UNSIGNED
        ) AS avg_commission
    FROM commission_totals ct
),

commission_data AS (
    SELECT
        ca.*,

        CASE
            WHEN ca.avg_commission < 60000 THEN 0
            WHEN ca.avg_commission BETWEEN 60000 AND 119999 THEN 250000
            WHEN ca.avg_commission BETWEEN 120000 AND 179999 THEN 500000
            WHEN ca.avg_commission BETWEEN 180000 AND 249999 THEN 750000
            WHEN ca.avg_commission BETWEEN 250000 AND 349999 THEN 1000000
            WHEN ca.avg_commission BETWEEN 350000 AND 499999 THEN 1500000
            WHEN ca.avg_commission BETWEEN 500000 AND 649999 THEN 2000000
            WHEN ca.avg_commission BETWEEN 650000 AND 799999 THEN 2500000
            WHEN ca.avg_commission BETWEEN 800000 AND 999999 THEN 3000000
            WHEN ca.avg_commission BETWEEN 1000000 AND 1249999 THEN 4000000
            WHEN ca.avg_commission >= 1250000 THEN 5000000
            ELSE 0
        END AS assessment_limit,

        CASE
            WHEN ca.avg_commission < 60000 THEN 'Ineligible'
            ELSE 'Eligible'
        END AS eligibility_status

    FROM commission_average ca
)

SELECT
    l.lead_id,
    l.entity_id,
    l.entity,
    l.account_num,
    l.lead_status,
    l.close_reason,
    l.cust_stmt_id,
    l.acc_number,
    l.alt_acc_num,
    l.cust_stmt_status,
    l.country_code,
    l.acc_prvdr_code,

    cd.agent_name,
    CONCAT('256', cd.alt_acc_num) AS agent_line_number,

    cd.commission_202608,
    cd.commission_202609,
    cd.commission_202610,

    cd.avg_commission,
    cd.assessment_limit,
    cd.eligibility_status

FROM latest_lead_cte l
INNER JOIN commission_data cd
    ON cd.alt_acc_num = l.alt_acc_num

WHERE cd.assessment_limit > 0

ORDER BY l.lead_id DESC;