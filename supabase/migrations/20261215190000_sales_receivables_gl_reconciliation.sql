-- Phase 8.7 Step 3: accounts receivable subledger-to-general-ledger reconciliation.
-- Read-only, historical cut-off report. It does not post or modify accounting records.

CREATE OR REPLACE FUNCTION public.sales_receivables_gl_reconciliation(
  p_company_id uuid,
  p_as_of_date date DEFAULT CURRENT_DATE
)
RETURNS TABLE (
  company_id uuid,
  as_of_date date,
  currency_code char(3),
  control_account_id uuid,
  control_account_code text,
  control_account_name text,
  subledger_balance numeric(20,4),
  gl_balance numeric(20,4),
  difference numeric(20,4),
  is_reconciled boolean
)
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  v_currency char(3);
  v_control_account public.chart_of_accounts%ROWTYPE;
  v_invoice_total numeric(20,4);
  v_receipt_total numeric(20,4);
  v_credit_total numeric(20,4);
  v_subledger_balance numeric(20,4);
  v_gl_balance numeric(20,4);
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication is required' USING errcode = '28000';
  END IF;

  IF p_company_id IS NULL OR p_as_of_date IS NULL THEN
    RAISE EXCEPTION 'Company and reporting date are required' USING errcode = '22023';
  END IF;

  IF NOT private.has_company_permission(p_company_id, 'accounting.read')
     OR NOT private.has_company_permission(p_company_id, 'sales_invoices.read')
     OR NOT private.has_company_permission(p_company_id, 'sales_receipts.read')
     OR NOT private.has_company_permission(p_company_id, 'sales_credit_notes.read') THEN
    RAISE EXCEPTION 'You do not have permission to view complete receivables reconciliation for this company'
      USING errcode = '42501';
  END IF;

  SELECT c.base_currency
  INTO v_currency
  FROM public.companies c
  WHERE c.id = p_company_id;

  IF v_currency IS NULL THEN
    RAISE EXCEPTION 'Company not found' USING errcode = 'P0002';
  END IF;

  -- The sales posting workflows use account 1140 as the single Trade
  -- Receivables control account. Keep the historical account readable even
  -- if it has since been deactivated.
  SELECT a.*
  INTO v_control_account
  FROM public.chart_of_accounts a
  WHERE a.company_id = p_company_id
    AND a.account_code = '1140'
    AND a.account_type = 'asset'
    AND a.account_subtype = 'trade_receivables';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Trade Receivables control account (1140) is not configured'
      USING errcode = 'P0002';
  END IF;

  -- Reconstruct the customer subledger as at the selected date from the
  -- dates of the source journals, not from today's document status. This
  -- preserves historical balances when an invoice is cancelled later.
  SELECT coalesce(sum(x.invoice_total), 0)::numeric(20,4)
  INTO v_invoice_total
  FROM (
    SELECT
      (coalesce(sum(li.line_total), 0) - i.discount_amount + i.tax_amount)::numeric(20,4)
        AS invoice_total
    FROM public.sales_invoices i
    JOIN public.journal_entries issue_journal
      ON issue_journal.company_id = i.company_id
     AND issue_journal.id = i.issued_journal_entry_id
    LEFT JOIN public.journal_entries cancellation_journal
      ON cancellation_journal.company_id = i.company_id
     AND cancellation_journal.id = i.cancellation_journal_entry_id
    LEFT JOIN public.sales_invoice_items li
      ON li.company_id = i.company_id
     AND li.invoice_id = i.id
    WHERE i.company_id = p_company_id
      AND issue_journal.journal_date <= p_as_of_date
      AND issue_journal.status IN ('posted', 'reversed')
      AND (cancellation_journal.id IS NULL
        OR cancellation_journal.journal_date > p_as_of_date)
    GROUP BY i.company_id, i.id
  ) x;

  SELECT coalesce(sum(r.amount), 0)::numeric(20,4)
  INTO v_receipt_total
  FROM public.sales_receipts r
  JOIN public.journal_entries receipt_journal
    ON receipt_journal.company_id = r.company_id
   AND receipt_journal.id = r.posted_journal_entry_id
  WHERE r.company_id = p_company_id
    AND r.status = 'posted'
    AND receipt_journal.journal_date <= p_as_of_date
    AND receipt_journal.status IN ('posted', 'reversed');

  SELECT coalesce(sum(cn.total_amount), 0)::numeric(20,4)
  INTO v_credit_total
  FROM public.sales_credit_note_totals cn
  JOIN public.sales_credit_notes credit_note
    ON credit_note.company_id = cn.company_id
   AND credit_note.id = cn.credit_note_id
  JOIN public.journal_entries credit_journal
    ON credit_journal.company_id = credit_note.company_id
   AND credit_journal.id = credit_note.issued_journal_entry_id
  WHERE cn.company_id = p_company_id
    AND credit_note.status = 'issued'
    AND credit_journal.journal_date <= p_as_of_date
    AND credit_journal.status IN ('posted', 'reversed');

  v_subledger_balance := (v_invoice_total - v_receipt_total - v_credit_total)::numeric(20,4);

  -- Include posted and reversed journal headers. A reversal is a separate
  -- posted journal, so both sides are needed to reproduce any historical cut-off.
  SELECT coalesce(sum(jl.debit - jl.credit), 0)::numeric(20,4)
  INTO v_gl_balance
  FROM public.journal_lines jl
  JOIN public.journal_entries je
    ON je.company_id = jl.company_id
   AND je.id = jl.journal_entry_id
  WHERE jl.company_id = p_company_id
    AND jl.account_id = v_control_account.id
    AND je.journal_date <= p_as_of_date
    AND je.status IN ('posted', 'reversed');

  RETURN QUERY
  SELECT
    p_company_id,
    p_as_of_date,
    v_currency,
    v_control_account.id,
    v_control_account.account_code,
    v_control_account.account_name,
    v_subledger_balance,
    v_gl_balance,
    (v_subledger_balance - v_gl_balance)::numeric(20,4),
    v_subledger_balance = v_gl_balance;
END;
$$;

REVOKE ALL ON FUNCTION public.sales_receivables_gl_reconciliation(uuid, date)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sales_receivables_gl_reconciliation(uuid, date)
  TO authenticated;

COMMENT ON FUNCTION public.sales_receivables_gl_reconciliation(uuid, date) IS
  'Compares the customer receivables subledger with Trade Receivables account 1140 as at a supplied date. Reconstructs invoice, receipt and credit-note balances from their posted journal dates; read-only and permission checked.';
