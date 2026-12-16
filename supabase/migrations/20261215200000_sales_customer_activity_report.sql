-- Phase 8.8 Step 1: date-filtered customer sales and receivables reporting.
-- Read-only report; reuses posted source journals and the existing ageing function.

CREATE OR REPLACE FUNCTION public.sales_customer_activity_report(
  p_company_id uuid,
  p_start_date date,
  p_end_date date
)
RETURNS TABLE (
  company_id uuid,
  customer_party_id uuid,
  customer_name text,
  currency_code char(3),
  billed_sales numeric(20,4),
  receipts_collected numeric(20,4),
  credit_notes_issued numeric(20,4),
  outstanding_receivables numeric(20,4)
)
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $function$
#variable_conflict use_column
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication is required' USING errcode = '28000';
  END IF;

  IF p_company_id IS NULL OR p_start_date IS NULL OR p_end_date IS NULL
     OR p_start_date > p_end_date THEN
    RAISE EXCEPTION 'Company and a valid reporting date range are required'
      USING errcode = '22023';
  END IF;

  IF NOT private.has_company_permission(p_company_id, 'sales_invoices.read')
     OR NOT private.has_company_permission(p_company_id, 'sales_receipts.read')
     OR NOT private.has_company_permission(p_company_id, 'sales_credit_notes.read') THEN
    RAISE EXCEPTION 'You do not have permission to view complete customer sales reporting for this company'
      USING errcode = '42501';
  END IF;

  RETURN QUERY
  WITH invoice_effects AS (
    SELECT i.company_id, i.customer_party_id, i.currency_code,
      t.total_amount::numeric(20,4) AS amount
    FROM public.sales_invoices i
    JOIN public.sales_invoice_totals t
      ON t.company_id = i.company_id AND t.invoice_id = i.id
    JOIN public.journal_entries j
      ON j.company_id = i.company_id AND j.id = i.issued_journal_entry_id
    WHERE i.company_id = p_company_id
      AND j.status IN ('posted','reversed')
      AND j.journal_date BETWEEN p_start_date AND p_end_date

    UNION ALL

    -- A cancellation is a dated negative sales event in the period in which
    -- its reversing journal is posted, even if the original invoice is older.
    SELECT i.company_id, i.customer_party_id, i.currency_code,
      (-t.total_amount)::numeric(20,4) AS amount
    FROM public.sales_invoices i
    JOIN public.sales_invoice_totals t
      ON t.company_id = i.company_id AND t.invoice_id = i.id
    JOIN public.journal_entries j
      ON j.company_id = i.company_id AND j.id = i.cancellation_journal_entry_id
    WHERE i.company_id = p_company_id
      AND j.status IN ('posted','reversed')
      AND j.journal_date BETWEEN p_start_date AND p_end_date
  ),
  invoice_activity AS (
    SELECT company_id, customer_party_id, currency_code,
      sum(amount)::numeric(20,4) AS amount
    FROM invoice_effects
    GROUP BY company_id, customer_party_id, currency_code
  ),
  receipt_activity AS (
    SELECT r.company_id, r.customer_party_id, r.currency_code,
      sum(r.amount)::numeric(20,4) AS amount
    FROM public.sales_receipts r
    JOIN public.journal_entries j
      ON j.company_id = r.company_id AND j.id = r.posted_journal_entry_id
    WHERE r.company_id = p_company_id
      AND r.status = 'posted'
      AND j.status IN ('posted','reversed')
      AND j.journal_date BETWEEN p_start_date AND p_end_date
    GROUP BY r.company_id, r.customer_party_id, r.currency_code
  ),
  credit_activity AS (
    SELECT cn.company_id, cn.customer_party_id, cn.currency_code,
      sum(t.total_amount)::numeric(20,4) AS amount
    FROM public.sales_credit_notes cn
    JOIN public.sales_credit_note_totals t
      ON t.company_id = cn.company_id AND t.credit_note_id = cn.id
    JOIN public.journal_entries j
      ON j.company_id = cn.company_id AND j.id = cn.issued_journal_entry_id
    WHERE cn.company_id = p_company_id
      AND j.status IN ('posted','reversed')
      AND j.journal_date BETWEEN p_start_date AND p_end_date
    GROUP BY cn.company_id, cn.customer_party_id, cn.currency_code
  ),
  outstanding AS (
    -- Reconstruct the customer control balance as at period end. This includes
    -- unapplied posted receipts and unapplied issued credits, so it reconciles
    -- to the AR control account rather than only summing invoice allocations.
    SELECT k.company_id, k.customer_party_id, k.currency_code,
      (coalesce(i.amount,0) - coalesce(r.amount,0) - coalesce(c.amount,0))::numeric(20,4) AS amount
    FROM (
      SELECT i.company_id, i.customer_party_id, i.currency_code
      FROM public.sales_invoices i
      JOIN public.journal_entries ij
        ON ij.company_id=i.company_id AND ij.id=i.issued_journal_entry_id
      LEFT JOIN public.journal_entries cj
        ON cj.company_id=i.company_id AND cj.id=i.cancellation_journal_entry_id
      WHERE i.company_id=p_company_id AND ij.journal_date <= p_end_date
        AND ij.status IN ('posted','reversed')
        AND (cj.id IS NULL OR cj.journal_date > p_end_date)
      UNION
      SELECT r.company_id, r.customer_party_id, r.currency_code
      FROM public.sales_receipts r
      JOIN public.journal_entries j
        ON j.company_id=r.company_id AND j.id=r.posted_journal_entry_id
      WHERE r.company_id=p_company_id AND r.status='posted'
        AND j.journal_date <= p_end_date AND j.status IN ('posted','reversed')
      UNION
      SELECT cn.company_id, cn.customer_party_id, cn.currency_code
      FROM public.sales_credit_notes cn
      JOIN public.journal_entries j
        ON j.company_id=cn.company_id AND j.id=cn.issued_journal_entry_id
      WHERE cn.company_id=p_company_id AND cn.status='issued'
        AND j.journal_date <= p_end_date AND j.status IN ('posted','reversed')
    ) k
    LEFT JOIN (
      SELECT i.company_id, i.customer_party_id, i.currency_code,
        sum(t.total_amount)::numeric(20,4) AS amount
      FROM public.sales_invoices i
      JOIN public.sales_invoice_totals t
        ON t.company_id=i.company_id AND t.invoice_id=i.id
      JOIN public.journal_entries ij
        ON ij.company_id=i.company_id AND ij.id=i.issued_journal_entry_id
      LEFT JOIN public.journal_entries cj
        ON cj.company_id=i.company_id AND cj.id=i.cancellation_journal_entry_id
      WHERE i.company_id=p_company_id AND ij.journal_date <= p_end_date
        AND ij.status IN ('posted','reversed')
        AND (cj.id IS NULL OR cj.journal_date > p_end_date)
      GROUP BY i.company_id,i.customer_party_id,i.currency_code
    ) i ON i.company_id=k.company_id AND i.customer_party_id=k.customer_party_id
      AND i.currency_code=k.currency_code
    LEFT JOIN (
      SELECT r.company_id,r.customer_party_id,r.currency_code,
        sum(r.amount)::numeric(20,4) AS amount
      FROM public.sales_receipts r
      JOIN public.journal_entries j
        ON j.company_id=r.company_id AND j.id=r.posted_journal_entry_id
      WHERE r.company_id=p_company_id AND r.status='posted'
        AND j.journal_date <= p_end_date AND j.status IN ('posted','reversed')
      GROUP BY r.company_id,r.customer_party_id,r.currency_code
    ) r ON r.company_id=k.company_id AND r.customer_party_id=k.customer_party_id
      AND r.currency_code=k.currency_code
    LEFT JOIN (
      SELECT cn.company_id,cn.customer_party_id,cn.currency_code,
        sum(t.total_amount)::numeric(20,4) AS amount
      FROM public.sales_credit_notes cn
      JOIN public.sales_credit_note_totals t
        ON t.company_id=cn.company_id AND t.credit_note_id=cn.id
      JOIN public.journal_entries j
        ON j.company_id=cn.company_id AND j.id=cn.issued_journal_entry_id
      WHERE cn.company_id=p_company_id AND cn.status='issued'
        AND j.journal_date <= p_end_date AND j.status IN ('posted','reversed')
      GROUP BY cn.company_id,cn.customer_party_id,cn.currency_code
    ) c ON c.company_id=k.company_id AND c.customer_party_id=k.customer_party_id
      AND c.currency_code=k.currency_code
  ),
  report_keys AS (
    SELECT company_id, customer_party_id, currency_code FROM invoice_activity
    UNION
    SELECT company_id, customer_party_id, currency_code FROM receipt_activity
    UNION
    SELECT company_id, customer_party_id, currency_code FROM credit_activity
    UNION
    SELECT company_id, customer_party_id, currency_code FROM outstanding
  )
  SELECT
    k.company_id,
    k.customer_party_id,
    bp.legal_name,
    k.currency_code,
    coalesce(i.amount,0)::numeric(20,4),
    coalesce(r.amount,0)::numeric(20,4),
    coalesce(c.amount,0)::numeric(20,4),
    coalesce(o.amount,0)::numeric(20,4)
  FROM report_keys k
  JOIN public.business_parties bp
    ON bp.company_id = k.company_id AND bp.id = k.customer_party_id
  LEFT JOIN invoice_activity i
    ON i.company_id=k.company_id AND i.customer_party_id=k.customer_party_id
    AND i.currency_code=k.currency_code
  LEFT JOIN receipt_activity r
    ON r.company_id=k.company_id AND r.customer_party_id=k.customer_party_id
    AND r.currency_code=k.currency_code
  LEFT JOIN credit_activity c
    ON c.company_id=k.company_id AND c.customer_party_id=k.customer_party_id
    AND c.currency_code=k.currency_code
  LEFT JOIN outstanding o
    ON o.company_id=k.company_id AND o.customer_party_id=k.customer_party_id
    AND o.currency_code=k.currency_code
  ORDER BY bp.legal_name, k.currency_code;
END;
$function$;

REVOKE ALL ON FUNCTION public.sales_customer_activity_report(uuid,date,date)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sales_customer_activity_report(uuid,date,date)
  TO authenticated;

COMMENT ON FUNCTION public.sales_customer_activity_report(uuid,date,date) IS
  'Returns customer-level billed sales, posted receipts, issued credit notes for a reporting period and outstanding receivables as at the period end. Amounts remain separated by currency; drafts are excluded. Read-only and permission checked.';
