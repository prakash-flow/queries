-- ClickHouse: per-customer count of enabled UATL / UMTN accounts by ownership (UGA)
-- Owned  = acc_ownership NULL or 'owned'
-- Rented = everything else ('rented', 'bought', 'rented/bought')
SELECT
  cust_id                                                                          AS `Customer ID`,
  countIf(acc_prvdr_code = 'UATL' AND coalesce(acc_ownership, 'owned') =  'owned')  AS `UATL Owned`,
  countIf(acc_prvdr_code = 'UATL' AND coalesce(acc_ownership, 'owned') != 'owned')  AS `UATL Rented`,
  countIf(acc_prvdr_code = 'UMTN' AND coalesce(acc_ownership, 'owned') =  'owned')  AS `UMTN Owned`,
  countIf(acc_prvdr_code = 'UMTN' AND coalesce(acc_ownership, 'owned') != 'owned')  AS `UMTN Rented`
FROM accounts
WHERE country_code = 'UGA'
  AND acc_prvdr_code IN ('UATL', 'UMTN')
  AND status = 'enabled'
  AND is_removed = 0
  AND cust_id IS NOT NULL
  AND has(JSONExtract(ifNull(acc_purpose, '[]'), 'Array(String)'), 'float_advance')
GROUP BY cust_id
ORDER BY cust_id;


-- MySQL version
SELECT
  cust_id                                                                                    AS `Customer ID`,
  SUM(acc_prvdr_code = 'UATL' AND COALESCE(acc_ownership, 'owned') =  'owned')               AS `UATL Owned`,
  SUM(acc_prvdr_code = 'UATL' AND COALESCE(acc_ownership, 'owned') != 'owned')               AS `UATL Rented`,
  SUM(acc_prvdr_code = 'UMTN' AND COALESCE(acc_ownership, 'owned') =  'owned')               AS `UMTN Owned`,
  SUM(acc_prvdr_code = 'UMTN' AND COALESCE(acc_ownership, 'owned') != 'owned')               AS `UMTN Rented`
FROM accounts
WHERE country_code = 'UGA'
  AND acc_prvdr_code IN ('UATL', 'UMTN')
  AND status = 'enabled'
  AND is_removed = 0
  AND cust_id IS NOT NULL
  AND JSON_CONTAINS(acc_purpose, '"float_advance"')
GROUP BY cust_id
ORDER BY cust_id;
