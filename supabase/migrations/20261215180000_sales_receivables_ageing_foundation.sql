-- Phase 8.7 Step 1: as-at-date customer receivables ageing.
-- This is a read-only subledger report. It does not create or alter accounting entries.

CREATE OR REPLACE FUNCTION public.sales_receivables_ageing(
  p_company_id uuid,
  p_as_of_date date DEFAULT CURRENT_DATE
)
RETURNS TABLE (
  company_id uuid,
  invoice_id uuid,
  invoice_number text,
  customer_party_id uuid,
  customer_name text,
  project_id uuid,
  invoice_date date,
  due_date date,
  currency_code char(3),
  invoice_total numeric(20,4),
  allocated_receipts numeric(20,4),
  applied_credits numeric(20,4),
  outstanding_amount numeric(20,4),
  days_past_due integer,
  ageing_bucket text,
  not_due_amount numeric(20,4),
  days_1_30_amount numeric(20,4),
  days_31_60_amount numeric(20,4),
  days_61_90_amount numeric(20,4),
  over_90_amount numeric(20,4)
)
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication is required' USING errcode = '28000';
  END IF;

  IF p_company_id IS NULL OR p_as_of_date IS NULL THEN
    RAISE EXCEPTION 'Company and reporting date are required' USING errcode = '22023';
  END IF;

  IF NOT private.has_company_permission(p_company_id, 'sales_invoices.read')
     OR NOT private.has_company_permission(p_company_id, 'sales_receipts.read')
     OR NOT private.has_company_permission(p_company_id, 'sales_credit_notes.read') THEN
    RAISE EXCEPTION 'You do not have permission to view complete customer receivables ageing for this company'
      USING errcode = '42501';
  END IF;

  RETURN QUERY
  WITH invoice_amounts AS (
    SELECT
      i.company_id,
      i.id AS invoice_id,
      i.invoice_number,
      i.customer_party_id,
      bp.legal_name AS customer_name,
      i.project_id,
      i.invoice_date,
      i.due_date,
      i.currency_code,
      (coalesce(sum(li.line_total), 0) - i.discount_amount + i.tax_amount)::numeric(20,4)
        AS invoice_total,
      coalesce(ij.journal_date, i.invoice_date) AS issue_date,
      cj.journal_date AS cancellation_date
    FROM public.sales_invoices i
    JOIN public.business_parties bp
      ON bp.company_id = i.company_id AND bp.id = i.customer_party_id
    LEFT JOIN public.sales_invoice_items li
      ON li.company_id = i.company_id AND li.invoice_id = i.id
    LEFT JOIN public.journal_entries ij
      ON ij.company_id = i.company_id AND ij.id = i.issued_journal_entry_id
    LEFT JOIN public.journal_entries cj
      ON cj.company_id = i.company_id AND cj.id = i.cancellation_journal_entry_id
    WHERE i.company_id = p_company_id
      AND i.status IN ('issued', 'cancelled')
      AND i.issued_journal_entry_id IS NOT NULL
    GROUP BY i.company_id, i.id, bp.legal_name, ij.journal_date, cj.journal_date
  ),
  receipt_applications AS (
    SELECT
      a.company_id,
      a.invoice_id,
      sum(a.amount)::numeric(20,4) AS amount
    FROM public.sales_receipt_allocations a
    WHERE a.company_id = p_company_id
      AND a.allocated_at::date <= p_as_of_date
    GROUP BY a.company_id, a.invoice_id
  ),
  credit_applications AS (
    SELECT
      a.company_id,
      a.invoice_id,
      sum(a.amount)::numeric(20,4) AS amount
    FROM public.sales_credit_note_allocations a
    JOIN public.sales_credit_notes cn
      ON cn.company_id = a.company_id AND cn.id = a.credit_note_id
    JOIN public.journal_entries cnj
      ON cnj.company_id = cn.company_id AND cnj.id = cn.issued_journal_entry_id
    WHERE a.company_id = p_company_id
      AND a.allocated_at::date <= p_as_of_date
      AND cnj.journal_date <= p_as_of_date
    GROUP BY a.company_id, a.invoice_id
  ),
  aged AS (
    SELECT
      i.*,
      coalesce(ra.amount, 0)::numeric(20,4) AS allocated_receipts,
      coalesce(ca.amount, 0)::numeric(20,4) AS applied_credits,
      (i.invoice_total - coalesce(ra.amount, 0) - coalesce(ca.amount, 0))::numeric(20,4)
        AS outstanding_amount,
      coalesce(i.due_date, i.invoice_date) AS ageing_date,
      greatest(p_as_of_date - coalesce(i.due_date, i.invoice_date), 0)::integer
        AS days_past_due
    FROM invoice_amounts i
    LEFT JOIN receipt_applications ra
      ON ra.company_id = i.company_id AND ra.invoice_id = i.invoice_id
    LEFT JOIN credit_applications ca
      ON ca.company_id = i.company_id AND ca.invoice_id = i.invoice_id
    WHERE i.issue_date <= p_as_of_date
      AND (i.cancellation_date IS NULL OR i.cancellation_date > p_as_of_date)
  )
  SELECT
    a.company_id,
    a.invoice_id,
    a.invoice_number,
    a.customer_party_id,
    a.customer_name,
    a.project_id,
    a.invoice_date,
    a.due_date,
    a.currency_code,
    a.invoice_total,
    a.allocated_receipts,
    a.applied_credits,
    a.outstanding_amount,
    a.days_past_due,
    CASE
      WHEN a.ageing_date >= p_as_of_date THEN 'not_due'
      WHEN a.days_past_due <= 30 THEN '1_30'
      WHEN a.days_past_due <= 60 THEN '31_60'
      WHEN a.days_past_due <= 90 THEN '61_90'
      ELSE 'over_90'
    END AS ageing_bucket,
    CASE WHEN a.ageing_date >= p_as_of_date THEN a.outstanding_amount ELSE 0 END::numeric(20,4),
    CASE WHEN a.ageing_date < p_as_of_date AND a.days_past_due BETWEEN 1 AND 30 THEN a.outstanding_amount ELSE 0 END::numeric(20,4),
    CASE WHEN a.days_past_due BETWEEN 31 AND 60 THEN a.outstanding_amount ELSE 0 END::numeric(20,4),
    CASE WHEN a.days_past_due BETWEEN 61 AND 90 THEN a.outstanding_amount ELSE 0 END::numeric(20,4),
    CASE WHEN a.days_past_due > 90 THEN a.outstanding_amount ELSE 0 END::numeric(20,4)
  FROM aged a
  WHERE a.outstanding_amount > 0
  ORDER BY a.customer_name, a.currency_code, a.ageing_date, a.invoice_number;
END;
$$;

REVOKE ALL ON FUNCTION public.sales_receivables_ageing(uuid, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sales_receivables_ageing(uuid, date) TO authenticated;

COMMENT ON FUNCTION public.sales_receivables_ageing(uuid, date) IS
  'Returns invoice-level receivables ageing as at a supplied date. Receipt and credit applications after the cut-off are excluded; invoices cancelled on or before the cut-off are excluded. Read-only and permission checked.';
