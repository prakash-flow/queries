WITH
  active_cust AS (
    SELECT DISTINCT l.cust_id
    FROM loans l
    INNER JOIN loan_txns t
      ON t.loan_doc_id = l.loan_doc_id
    WHERE l.country_code = 'UGA'
      AND l.loan_purpose = 'float_advance'
      AND t.txn_type     = 'disbursal'
      AND t.txn_date    >= today() - 30
      AND l.product_id NOT IN (43, 75, 300)
      AND l.status NOT IN ('voided', 'hold', 'pending_disbursal', 'pending_mnl_dsbrsl')
  )

SELECT
  b.cust_id                    AS cust_id,
  b.crnt_fa_limit              AS overall_limit,
  a.id                         AS account_id,
  a.acc_number                 AS acc_number,
  a.alt_acc_num                AS alt_acc_num,
  a.acc_prvdr_code             AS acc_prvdr_code,
  ifNull(
    arrayMax(
      arrayMap(
        x -> JSONExtractFloat(x, 'limit'),
        JSONExtractArrayRaw(ifNull(a.conditions, '[]'))
      )
    ),
    0
  )                            AS account_limit
FROM borrowers b
INNER JOIN accounts a
  ON a.cust_id = b.cust_id
WHERE b.country_code   = 'UGA'
  AND b.status         = 'enabled'
  AND b.cust_id IN (SELECT cust_id FROM active_cust)
  AND a.country_code   = 'UGA'
  AND a.acc_prvdr_code = 'UEZM'
  AND a.status         = 'enabled'
  AND a.is_removed     = 0
ORDER BY b.cust_id;