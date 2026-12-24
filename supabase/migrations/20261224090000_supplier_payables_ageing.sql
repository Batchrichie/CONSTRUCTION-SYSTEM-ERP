-- Phase 9.5 Step 1: historical supplier payables ageing.
-- Read-only report; posted supplier bills are reduced by allocations effective by the cut-off.
CREATE OR REPLACE FUNCTION public.supplier_payables_ageing(
  p_company_id uuid,
  p_as_of_date date DEFAULT CURRENT_DATE
)
RETURNS TABLE (
  company_id uuid,
  bill_id uuid,
  bill_number text,
  supplier_party_id uuid,
  supplier_name text,
  supplier_invoice_reference text,
  bill_date date,
  due_date date,
  currency_code char(3),
  bill_total numeric(20,4),
  allocated_payments numeric(20,4),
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
    RAISE EXCEPTION 'Authentication is required' USING errcode='28000';
  END IF;
  IF p_company_id IS NULL OR p_as_of_date IS NULL THEN
    RAISE EXCEPTION 'Company and reporting date are required' USING errcode='22023';
  END IF;
  IF NOT private.has_company_permission(p_company_id,'supplier_bills.read')
     OR NOT private.has_company_permission(p_company_id,'supplier_payments.read') THEN
    RAISE EXCEPTION 'You do not have permission to view complete supplier payables ageing for this company'
      USING errcode='42501';
  END IF;

  RETURN QUERY
  WITH posted_bills AS (
    SELECT b.company_id,b.id AS bill_id,b.bill_number,b.supplier_party_id,
      bp.legal_name AS supplier_name,b.supplier_invoice_reference,b.bill_date,
      b.due_date,b.currency_code,t.total_amount AS bill_total,j.journal_date AS posted_date
    FROM public.supplier_bills b
    JOIN public.supplier_bill_totals t
      ON t.company_id=b.company_id AND t.bill_id=b.id
    JOIN public.business_parties bp
      ON bp.company_id=b.company_id AND bp.id=b.supplier_party_id
    JOIN public.journal_entries j
      ON j.company_id=b.company_id AND j.id=b.posted_journal_entry_id
    WHERE b.company_id=p_company_id AND b.status='posted'
      AND j.status='posted' AND j.journal_date<=p_as_of_date
  ),
  allocations AS (
    SELECT a.company_id,a.bill_id,sum(a.amount)::numeric(20,4) AS amount
    FROM public.supplier_payment_allocations a
    JOIN public.supplier_payments p
      ON p.company_id=a.company_id AND p.id=a.payment_id AND p.status='posted'
    JOIN public.journal_entries pj
      ON pj.company_id=p.company_id AND pj.id=p.posted_journal_entry_id
    WHERE a.company_id=p_company_id
      AND a.allocated_at::date<=p_as_of_date
      AND pj.status='posted' AND pj.journal_date<=p_as_of_date
    GROUP BY a.company_id,a.bill_id
  ),
  aged AS (
    SELECT b.*,
      coalesce(a.amount,0)::numeric(20,4) AS allocated_payments,
      (b.bill_total-coalesce(a.amount,0))::numeric(20,4) AS outstanding_amount,
      coalesce(b.due_date,b.bill_date) AS ageing_date,
      greatest(p_as_of_date-coalesce(b.due_date,b.bill_date),0)::integer AS days_past_due
    FROM posted_bills b
    LEFT JOIN allocations a ON a.company_id=b.company_id AND a.bill_id=b.bill_id
  )
  SELECT a.company_id,a.bill_id,a.bill_number,a.supplier_party_id,a.supplier_name,
    a.supplier_invoice_reference,a.bill_date,a.due_date,a.currency_code,a.bill_total,
    a.allocated_payments,a.outstanding_amount,a.days_past_due,
    CASE WHEN a.ageing_date>=p_as_of_date THEN 'not_due'
      WHEN a.days_past_due<=30 THEN '1_30'
      WHEN a.days_past_due<=60 THEN '31_60'
      WHEN a.days_past_due<=90 THEN '61_90' ELSE 'over_90' END,
    CASE WHEN a.ageing_date>=p_as_of_date THEN a.outstanding_amount ELSE 0 END::numeric(20,4),
    CASE WHEN a.ageing_date<p_as_of_date AND a.days_past_due BETWEEN 1 AND 30 THEN a.outstanding_amount ELSE 0 END::numeric(20,4),
    CASE WHEN a.days_past_due BETWEEN 31 AND 60 THEN a.outstanding_amount ELSE 0 END::numeric(20,4),
    CASE WHEN a.days_past_due BETWEEN 61 AND 90 THEN a.outstanding_amount ELSE 0 END::numeric(20,4),
    CASE WHEN a.days_past_due>90 THEN a.outstanding_amount ELSE 0 END::numeric(20,4)
  FROM aged a
  WHERE a.outstanding_amount>0
  UNION ALL
  -- Unapplied posted payments are supplier credits. Keep them visible and
  -- net them against total payables without assigning them to an ageing bucket.
  SELECT p.company_id,NULL::uuid,p.payment_number,p.supplier_party_id,
    bp.legal_name,p.external_reference,p.payment_date,NULL::date,p.currency_code,
    0::numeric(20,4),0::numeric(20,4),
    -(p.amount-coalesce(a.allocated_amount,0))::numeric(20,4),
    0,'supplier_credit',
    0::numeric(20,4),0::numeric(20,4),0::numeric(20,4),
    0::numeric(20,4),0::numeric(20,4)
  FROM public.supplier_payments p
  JOIN public.business_parties bp
    ON bp.company_id=p.company_id AND bp.id=p.supplier_party_id
  JOIN public.journal_entries pj
    ON pj.company_id=p.company_id AND pj.id=p.posted_journal_entry_id
  LEFT JOIN LATERAL (
    SELECT coalesce(sum(x.amount),0)::numeric(20,4) AS allocated_amount
    FROM public.supplier_payment_allocations x
    JOIN public.supplier_bills sb
      ON sb.company_id=x.company_id AND sb.id=x.bill_id AND sb.status='posted'
    JOIN public.journal_entries bj
      ON bj.company_id=sb.company_id AND bj.id=sb.posted_journal_entry_id
      AND bj.status='posted' AND bj.journal_date<=p_as_of_date
    WHERE x.company_id=p.company_id AND x.payment_id=p.id
      AND x.allocated_at::date<=p_as_of_date
  ) a ON true
  WHERE p.company_id=p_company_id AND p.status='posted'
    AND pj.status='posted' AND pj.journal_date<=p_as_of_date
    AND p.amount-coalesce(a.allocated_amount,0)>0
  ORDER BY 4,9,7,3;
END;
$$;

REVOKE ALL ON FUNCTION public.supplier_payables_ageing(uuid,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.supplier_payables_ageing(uuid,date) TO authenticated;
COMMENT ON FUNCTION public.supplier_payables_ageing(uuid,date) IS
  'Returns supplier bill ageing as at a supplied date. Excludes bills and payments posted after the cut-off and allocations made after the cut-off. Read-only and permission checked.';
