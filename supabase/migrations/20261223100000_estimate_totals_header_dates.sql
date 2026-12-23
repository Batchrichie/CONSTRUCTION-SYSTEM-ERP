-- Restore the estimate header dates expected by the Estimates & BOQ list.
-- Keep the existing view columns in their original order; append new columns
-- so CREATE OR REPLACE VIEW remains compatible with existing consumers.
CREATE OR REPLACE VIEW public.estimate_totals
WITH (security_invoker = true)
AS
SELECT
  e.company_id,
  e.id AS estimate_id,
  e.estimate_number,
  e.revision_number,
  e.project_id,
  e.customer_party_id,
  e.project_contract_id,
  e.title,
  e.currency_code,
  e.status,
  coalesce(sum(i.line_total), 0)::numeric(20,4) AS subtotal,
  e.discount_amount,
  e.tax_amount,
  (coalesce(sum(i.line_total), 0) - e.discount_amount + e.tax_amount)::numeric(20,4) AS total_amount,
  e.issue_date,
  e.valid_until
FROM public.estimates e
LEFT JOIN public.estimate_items i
  ON i.company_id = e.company_id AND i.estimate_id = e.id
GROUP BY e.company_id, e.id;

COMMENT ON VIEW public.estimate_totals IS
  'Company-scoped estimate totals including issue_date and valid_until for the Estimates & BOQ workspace.';
